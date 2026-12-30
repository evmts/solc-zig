//! Preserve the original JSON bytes except for the two descriptions of
//! a missing import or incompatible compiler version. In particular, never edit excerpts of Solidity source.
const std = @import("std");
const Scanner = std.json.Scanner;
const Text = []const u8;
const native = "No import callback.";
const js = "File import callback not supported";
const build = @import("root.zig").version;
const npm_build = "0.8.39+commit.ce47f2c8.Emscripten.clang";
const version_prefix = "Source file requires different compiler version (current compiler is ";
const Edit = struct { offset: usize, old: Text, new: Text };

/// The compiler emits literal ASCII field names. Only their values can
/// contain escapes. Read those values as slices of the original JSON.
fn rawString(s: *Scanner) !Text {
    const start = s.cursor;
    if (try s.peekNextTokenType() != .string) return error.InvalidCompilerOutput;
    try s.skipValue();
    const raw = s.input[start..s.cursor];
    const quote = std.mem.findScalar(u8, raw, '"') orelse return error.InvalidCompilerOutput;
    if (raw.len < quote + 2 or raw[raw.len - 1] != '"') return error.InvalidCompilerOutput;
    return raw[quote + 1 .. raw.len - 1];
}

const Edits = struct {
    original: Text,
    from: usize = 0,
    result: std.ArrayList(u8) = .empty,

    fn replace(self: *Edits, a: std.mem.Allocator, at: usize, edit: Edit) !void {
        if (at < self.from or at > self.original.len or !std.mem.startsWith(u8, self.original[at..], edit.old))
            return error.InvalidCompilerOutput;
        try self.result.appendSlice(a, self.original[self.from..at]);
        try self.result.appendSlice(a, edit.new);
        self.from = at + edit.old.len;
    }
};

fn diagnostic(s: *Scanner, a: std.mem.Allocator, edits: *Edits) !void {
    if (try s.next() != .object_begin) return error.InvalidCompilerOutput;
    var code: Text = "";
    var plain: Text = "";
    var formatted: Text = "";
    while (try s.peekNextTokenType() != .object_end) {
        const k = try rawString(s);
        if (std.mem.eql(u8, k, "errorCode")) {
            code = try rawString(s);
        } else if (std.mem.eql(u8, k, "message")) {
            plain = try rawString(s);
        } else if (std.mem.eql(u8, k, "formattedMessage")) {
            formatted = try rawString(s);
        } else try s.skipValue();
    }
    _ = try s.next();
    const edit: Edit = if (std.mem.eql(u8, code, "6275") and
        std.mem.startsWith(u8, plain, "Source \\\"") and
        std.mem.endsWith(u8, plain, "\\\" not found: " ++ native))
        .{ .offset = plain.len - native.len, .old = native, .new = js }
    else if (std.mem.eql(u8, code, "5333") and
        std.mem.startsWith(u8, plain, version_prefix ++ build ++ ")"))
        .{ .offset = version_prefix.len, .old = build, .new = npm_build }
    else
        return;
    const prefix = "ParserError: ";
    if (!std.mem.startsWith(u8, formatted, prefix) or
        !std.mem.startsWith(u8, formatted[prefix.len..], plain)) return error.InvalidCompilerOutput;

    // Match the complete message first. The path and the quoted source
    // can both contain the same words as the diagnostic.
    const offset = edit.offset;
    const x = @intFromPtr(plain.ptr) - @intFromPtr(s.input.ptr) + offset;
    const y = @intFromPtr(formatted.ptr) - @intFromPtr(s.input.ptr) + prefix.len + offset;
    try edits.replace(a, @min(x, y), edit);
    try edits.replace(a, @max(x, y), edit);
}

/// Null means the caller may reuse the original buffer.
pub fn rewrite(a: std.mem.Allocator, input: Text) !?[]u8 {
    return scan(a, input) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidCompilerOutput,
    };
}

fn scan(a: std.mem.Allocator, input: Text) !?[]u8 {
    var s: Scanner = .initCompleteInput(a, input);
    defer s.deinit();
    var edits: Edits = .{ .original = input };
    defer edits.result.deinit(a);
    if (try s.next() != .object_begin) return error.InvalidCompilerOutput;
    while (try s.peekNextTokenType() != .object_end) {
        if (!std.mem.eql(u8, try rawString(&s), "errors")) {
            try s.skipValue();
            continue;
        }
        if (try s.next() != .array_begin) return error.InvalidCompilerOutput;
        while (try s.peekNextTokenType() != .array_end) try diagnostic(&s, a, &edits);
        _ = try s.next();
    }
    _ = try s.next();
    if (try s.next() != .end_of_document) return error.InvalidCompilerOutput;
    if (edits.from == 0) return null;
    try edits.result.appendSlice(a, input[edits.from..]);
    return try edits.result.toOwnedSlice(a);
}

test "reject overlapping or mismatched edits without advancing the cursor" {
    const t = std.testing;
    var edits = Edits{ .original = "ab ab" };
    defer edits.result.deinit(t.allocator);
    const edit = Edit{ .old = "ab", .new = "x", .offset = 0 };
    try edits.replace(t.allocator, 0, edit);
    for ([_]usize{ 0, 2, 4, 5, 6 }) |at|
        try t.expectError(error.InvalidCompilerOutput, edits.replace(t.allocator, at, edit));
    try t.expectEqual(2, edits.from);
    try t.expectEqualStrings("x", edits.result.items);
    try edits.replace(t.allocator, 3, edit);
    try t.expectEqualStrings("x x", edits.result.items);
}
