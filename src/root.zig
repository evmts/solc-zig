//! A Linux client for the Standard JSON interface of Solidity 0.8.39.
//! Use a trusted compiler binary and trusted, self-contained source trees.
const std = @import("std");
const diagnostics = @import("diagnostics.zig");
const runner = @import("runner.zig");
const Allocator = std.mem.Allocator;
const Text = []const u8;

pub const Source = @import("request.zig").Source;
pub const tevmInput = @import("request.zig").tevmInput;
/// Select the original messages or opt in to the npm diagnostic spelling.
pub const Messages = enum { native, solc_js };
pub const version = "0.8.39+commit.ce47f2c8.Linux.g++";
pub const max_output = runner.max_stdout_bytes;
pub const max_stderr = runner.max_stderr_bytes;
pub const max_read_seconds = runner.max_read_seconds;
pub const max_input = 8 * 1024 * 1024;

/// Require a single Solidity request with the content of every file in
/// memory. Solc diagnoses missing imports and invalid Solidity or settings.
pub fn validate(a: Allocator, input: Text) !void {
    if (input.len > max_input) return error.RequestTooLarge;
    const parsed = std.json.parseFromSlice(std.json.Value, a, input, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidJson,
    };
    defer parsed.deinit();
    const obj = parsed.value;
    if (obj != .object) return error.ExpectedObject;
    const lang = obj.object.get("language") orelse return error.ExpectedSolidity;
    if (lang != .string or !std.mem.eql(u8, lang.string, "Solidity")) return error.ExpectedSolidity;
    // The model checker may invoke external solvers. This interface
    // only covers compilation from a self-contained request.
    if (obj.object.get("settings")) |settings| {
        if (settings == .object and settings.object.contains("modelChecker"))
            return error.UnsupportedModelChecker;
    }
    const sources = obj.object.get("sources") orelse return error.ExpectedSources;
    if (sources != .object or sources.object.count() == 0) return error.ExpectedSources;
    for (sources.object.values()) |src| {
        if (src != .object or src.object.contains("urls")) return error.ExpectedContent;
        const content = src.object.get("content") orelse return error.ExpectedContent;
        if (content != .string) return error.ExpectedContent;
    }
}

fn matchVersion(text: Text) !void {
    const expected = "solc, the solidity compiler commandline interface\nVersion: " ++ version;
    if (!std.mem.eql(u8, std.mem.trimEnd(u8, text, "\r\n"), expected)) return error.WrongCompiler;
}

/// The path comes from the host. The version check detects accidental
/// upgrades. It cannot establish the identity of an untrusted executable.
pub fn checkVersion(a: Allocator, io: std.Io, executable: Text) !void {
    if (!std.mem.startsWith(u8, executable, "/") or std.mem.findScalar(u8, executable, 0) != null)
        return error.InvalidCompilerPath;
    const result = try std.process.run(a, io, .{
        .argv = &.{ executable, "--version" },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    if (!result.term.success() or result.stderr.len != 0) return error.WrongCompiler;
    try matchVersion(result.stdout);
}

/// Return compact Standard JSON without the command's trailing newline.
/// The caller owns the result and must free it with the same allocator.
/// Inspect errors[].severity even when this call succeeds.
/// Requests beyond max_input return RequestTooLarge. Collecting output
/// beyond max_output or max_stderr yields SolcStdoutTooLong or
/// SolcStderrTooLong. Timeout bounds reads, including compiler startup
/// after spawn, to max_read_seconds. The solver is outside this contract.
pub fn compile(a: Allocator, io: std.Io, executable: Text, input: Text, messages: Messages) ![]u8 {
    try validate(a, input);
    try checkVersion(a, io, executable);
    return finish(a, try runner.run(a, io, executable, input), messages);
}

// Take ownership of raw, even on failure.
fn finish(a: Allocator, raw: []u8, messages: Messages) ![]u8 {
    errdefer a.free(raw);
    const text = std.mem.trimEnd(u8, raw, "\r\n");
    if (messages == .solc_js) {
        if (try diagnostics.rewrite(a, text)) |fixed| {
            a.free(raw);
            return fixed;
        }
    } else if (!try std.json.validate(a, text) or !std.mem.startsWith(u8, text, "{")) {
        return error.InvalidCompilerOutput;
    }
    return a.realloc(raw, text.len);
}

test {
    _ = @import("tests.zig");
    _ = runner;
}

test "compiler must report the exact Linux release" {
    const prefix = "solc, the solidity compiler commandline interface\nVersion: ";
    try matchVersion(prefix ++ version ++ "\n");
    try std.testing.expectError(error.WrongCompiler, matchVersion(prefix ++ version ++ ".other"));
    try std.testing.expectError(error.WrongCompiler, matchVersion(prefix ++ "0.8.39+commit.ce47f2c8.Emscripten.clang"));
}

fn exerciseFinish(a: Allocator) !void {
    const data =
        \\{"errors":[{"errorCode":"6275","message":"Source \"a\" not found: No import callback.","formattedMessage":"ParserError: Source \"a\" not found: No import callback."}]}
    ;
    for ([_]Messages{ .native, .solc_js }) |style| {
        const result = try finish(a, try a.dupe(u8, data ++ "\n"), style);
        defer a.free(result);
        if (style == .native) {
            try std.testing.expectEqualStrings(data, result);
        } else {
            try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, result, "File import callback not supported"));
        }
    }
}

test "return owned buffers after trimming and after expanding a diagnostic" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseFinish, .{});
}
