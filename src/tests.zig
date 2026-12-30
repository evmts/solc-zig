const std = @import("std");
const solc = @import("root.zig");
const diagnostics = @import("diagnostics.zig");
const t = std.testing;
const Text = []const u8;

const request =
    \\{"language":"Solidity","sources":{"file.sol":{"content":"contract A{}"}}}
;

test "accept inline sources including empty files and optional hashes" {
    try solc.validate(t.allocator, request);
    try solc.validate(t.allocator,
        \\{"language":"Solidity","sources":{"a":{"content":""},"b":{"content":"// 🦎","keccak256":"invalid"}}}
    );
}

test "reject malformed requests and a second JSON value" {
    for ([_]Text{ "", "{", request ++ "{}" }) |bad|
        try t.expectError(error.InvalidJson, solc.validate(t.allocator, bad));
    for ([_]Text{ "[]", "true", "null" }) |bad|
        try t.expectError(error.ExpectedObject, solc.validate(t.allocator, bad));
    try t.expectError(error.ExpectedSolidity, solc.validate(t.allocator, "{}"));
}

test "check language and nonempty source map before executing anything" {
    try t.expectError(error.ExpectedSolidity, solc.validate(t.allocator, "{\"language\":\"Yul\"}"));
    try t.expectError(error.ExpectedSolidity, solc.validate(t.allocator, "{\"language\":4}"));
    for ([_]Text{ "{\"language\":\"Solidity\"}", "{\"language\":\"Solidity\",\"sources\":[]}", "{\"language\":\"Solidity\",\"sources\":{}}" }) |bad|
        try t.expectError(error.ExpectedSources, solc.validate(t.allocator, bad));
}

test "require string content and reject URL sources even with inline text" {
    inline for (.{ "0", "null", "{}", "{\"content\":false}", "{\"urls\":[]}", "{\"urls\":[],\"content\":\"\"}" }) |item|
        try t.expectError(error.ExpectedContent, solc.validate(t.allocator, "{\"language\":\"Solidity\",\"sources\":{\"a\":" ++ item ++ "}}"));
}

test "oversized requests fail before parsing" {
    const large = try t.allocator.alloc(u8, solc.max_input + 1);
    defer t.allocator.free(large);
    try t.expectError(error.RequestTooLarge, solc.validate(t.allocator, large));
}

test "never search PATH and reject a NUL in the compiler name" {
    for ([_]Text{ "", "solc", "./solc", "/tmp/solc\x00old" }) |path|
        try t.expectError(error.InvalidCompilerPath, solc.checkVersion(t.allocator, t.io, path));
}

const missing =
    \\{"errors":[{"errorCode":"6275","message":"Source \"x\" not found: No import callback.","formattedMessage":"ParserError: Source \"x\" not found: No import callback.\n | // No import callback.\n"}],"sources":{}}
;
const fixed =
    \\{"errors":[{"errorCode":"6275","message":"Source \"x\" not found: File import callback not supported","formattedMessage":"ParserError: Source \"x\" not found: File import callback not supported\n | // No import callback.\n"}],"sources":{}}
;

fn exercise(a: std.mem.Allocator) !void {
    try solc.validate(a, request);
    const actual = (try diagnostics.rewrite(a, missing)) orelse return error.ExpectedRewrite;
    defer a.free(actual);
    try t.expectEqualStrings(fixed, actual);
}

test "only edit the diagnostic even if the offending line contains identical text" {
    try exercise(t.allocator);
}

test "allocation failures leave no partial result" {
    try t.checkAllAllocationFailures(t.allocator, exercise, .{});
}

test "skip unrelated messages, payload fields and already adjusted output" {
    for ([_]Text{
        fixed,
        \\{"errors":[{"errorCode":"6275","message":"Other No import callback."}]}
        ,
        \\{"errors":[{"errorCode":"1234","message":"Source \"x\" not found: No import callback."}]}
        ,
        \\{"contracts":{"a.sol":{"errors":[{"message":"No import callback."}]}}}
        ,
    }) |input| try t.expect(try diagnostics.rewrite(t.allocator, input) == null);
}

test "reject malformed compiler envelopes" {
    for ([_]Text{ "[]", "{}{}", "{\"errors\":{}}", "{\"errors\":[9]}", "{\"errors\":[{\"errorCode\":1}]}" }) |input|
        try t.expectError(error.InvalidCompilerOutput, diagnostics.rewrite(t.allocator, input));
}

fn exerciseBuilder(a: std.mem.Allocator) !void {
    const input = try solc.tevmInput(a, &.{
        .{ .name = "src/B.sol", .content = "import \"./A.sol\";\n" },
        .{ .name = "src/A.sol", .content = "// 🦎\ncontract A {}" },
    }, false);
    defer a.free(input);
    try t.expectEqualStrings(
        \\{"language":"Solidity","sources":{"src/B.sol":{"content":"import \"./A.sol\";\n"},"src/A.sol":{"content":"// 🦎\ncontract A {}"}},"settings":{"optimizer":{"enabled":false,"runs":200},"outputSelection":{"*":{"*":["abi","evm.bytecode","evm.deployedBytecode"]}}}}
    , input);
    try solc.validate(a, input);
}

test "Tevm input preserves source order, UTF-8 and settings through allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, exerciseBuilder, .{});
}

test "Tevm builder rejects duplicates, invalid text and oversized serialized input" {
    const sample = solc.Source{ .name = "file.sol", .content = "" };
    try t.expectError(error.ExpectedSources, solc.tevmInput(t.allocator, &.{}, false));
    try t.expectError(error.DuplicateSource, solc.tevmInput(t.allocator, &.{ sample, sample }, true));
    try t.expectError(error.InvalidUtf8, solc.tevmInput(t.allocator, &.{.{ .name = "a", .content = "\xff" }}, true));
    const large = try t.allocator.alloc(u8, solc.max_input);
    defer t.allocator.free(large);
    @memset(large, 'a');
    try t.expectError(error.RequestTooLarge, solc.tevmInput(t.allocator, &.{.{ .name = "a", .content = large }}, true));
    try t.expectError(error.RequestTooLarge, solc.tevmInput(t.allocator, &.{.{ .name = "a", .content = large[1..] }}, true));
}

test "the npm profile updates two build labels but leaves quoted source intact" {
    const original =
        \\{"errors":[{"formattedMessage":"ParserError: Source file requires different compiler version (current compiler is 0.8.39+commit.ce47f2c8.Linux.g++)\n | // Linux.g++","errorCode":"5333","message":"Source file requires different compiler version (current compiler is 0.8.39+commit.ce47f2c8.Linux.g++)"}]}
    ;
    const bytes = (try diagnostics.rewrite(t.allocator, original)).?;
    defer t.allocator.free(bytes);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "Emscripten.clang"));
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, bytes, "Linux.g++"));
}

test "reject duplicate input keys and solver requests" {
    for ([_]Text{
        \\{"language":"Solidity","language":"Yul","sources":{"a":{"content":""}}}
        ,
        \\{"language":"Solidity","sources":{},"sources":{"a":{"content":""}}}
        ,
        \\{"language":"Solidity","sources":{"a":{"content":"","content":"other"}}}
        ,
    }) |bad| try t.expectError(error.InvalidJson, solc.validate(t.allocator, bad));
    try t.expectError(error.UnsupportedModelChecker, solc.validate(t.allocator,
        \\{"language":"Solidity","settings":{"modelChecker":{"engine":"chc"}},"sources":{"a":{"content":""}}}
    ));
}

test "inconsistent versions of the same message fail as a unit" {
    const invalid =
        \\{"errors":[{"errorCode":"6275","message":"Source \"x\" not found: No import callback.","formattedMessage":"ParserError: another error"}]}
    ;
    try t.expectError(error.InvalidCompilerOutput, diagnostics.rewrite(t.allocator, invalid));
}

// The version check and the real request are separate process invocations.
// The probe verifies both the option order and the exact input bytes.
const probe =
    \\#!/bin/sh
    \\set -eu
    \\cd "$(dirname "$0")"
    \\if [ "$#" -eq 1 ] && [ "$1" = "--version" ]; then
    \\  echo 'solc, the solidity compiler commandline interface'
    \\  printf 'Version: %s\n' '0.8.39+commit.ce47f2c8.Linux.g++'
    \\  if [ -e warning ]; then echo warning >&2; fi
    \\  if [ -e failure ]; then exit 1; fi
    \\  exit 0
    \\fi
    \\test "$#" = 2
    \\test "$1" = '--no-import-callback'
    \\test "$2" = '--standard-json'
    \\cmp request -
    \\cat response
    \\
;

fn installProbe(dir: std.Io.Dir) ![:0]u8 {
    try dir.writeFile(t.io, .{ .sub_path = "solc", .data = probe });
    const path = try dir.realPathFileAlloc(t.io, "solc", t.allocator);
    errdefer t.allocator.free(path);
    const mode = try std.process.run(t.allocator, t.io, .{ .argv = &.{ "/bin/chmod", "700", path } });
    defer t.allocator.free(mode.stdout);
    defer t.allocator.free(mode.stderr);
    try t.expect(mode.term.success());
    return path;
}

test "a correct banner cannot hide a failed version probe or unexpected stderr" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try installProbe(tmp.dir);
    defer t.allocator.free(path);
    for ([_]Text{ "warning", "failure" }) |flag| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = flag, .data = "" });
        try t.expectError(error.WrongCompiler, solc.checkVersion(t.allocator, t.io, path));
        try tmp.dir.deleteFile(t.io, flag);
        try solc.checkVersion(t.allocator, t.io, path);
    }
}

test "after a valid version probe, reject invalid compiler output and recover" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try installProbe(tmp.dir);
    defer t.allocator.free(path);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "request", .data = request });
    for ([_]solc.Messages{ .native, .solc_js }) |mode| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "response", .data = "truncated" });
        try t.expectError(error.InvalidCompilerOutput, solc.compile(t.allocator, t.io, path, request, mode));
        try tmp.dir.writeFile(t.io, .{ .sub_path = "response", .data = "{\"sources\":{}}\r\n" });
        const output = try solc.compile(t.allocator, t.io, path, request, mode);
        defer t.allocator.free(output);
        try t.expectEqualStrings("{\"sources\":{}}", output);
    }
}
