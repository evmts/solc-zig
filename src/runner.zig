//! Runs a trusted solc binary once in standard-JSON mode.
//!
//! The caller validates the request, checks the compiler version, and reports
//! failures. Linux only: the request is passed through an anonymous memfd, so
//! no shell and no on-disk file is involved.

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;

pub const max_stdout_bytes = 32 * 1024 * 1024;
pub const max_stderr_bytes = 256 * 1024;
const read_reserve_bytes = 64 * 1024;
pub const max_read_seconds = 60;
const time_limit: Io.Timeout = .{ .duration = .{
    .raw = .fromSeconds(max_read_seconds),
    .clock = .awake,
} };

/// Returns solc's stdout unaltered; the caller owns the memory.
/// `executable` must be an absolute path to a trusted official solc build.
pub fn run(
    gpa: std.mem.Allocator,
    io: Io,
    executable: []const u8,
    input: []const u8,
) ![]u8 {
    // One absolute deadline covers all reads. Passing the duration to each
    // fill would restart the clock whenever the child produced output.
    const deadline = time_limit.toDeadline(io);

    const stdin_file = try createInputFile(io, input);
    defer stdin_file.close(io);

    var child = try std.process.spawn(io, .{
        .argv = &.{ executable, "--no-import-callback", "--standard-json" },
        .stdin = .{ .file = stdin_file },
        .stdout = .pipe,
        .stderr = .pipe,
    });
    // Reaps the child and closes its pipes on early return. No-op after wait.
    defer child.kill(io);

    // Both pipes are drained together so that neither can fill and block solc.
    // Deferred after kill, so pending reads end before the pipes close.
    var streams_buffer: Io.File.MultiReader.Buffer(2) = undefined;
    var streams: Io.File.MultiReader = undefined;
    streams.init(gpa, io, streams_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer streams.deinit();

    const stdout = streams.reader(0);
    const stderr = streams.reader(1);

    while (true) {
        const finished = if (streams.fill(read_reserve_bytes, deadline)) |_|
            false
        else |err| switch (err) {
            error.EndOfStream => true,
            else => |e| return e,
        };
        // Checked on the final pass too, so the last bytes cannot evade a cap.
        if (stdout.buffered().len > max_stdout_bytes) return error.SolcStdoutTooLong;
        if (stderr.buffered().len > max_stderr_bytes) return error.SolcStderrTooLong;
        try streams.checkAnyError();
        if (finished) break;
    }

    // The deadline does not bound this wait. It relies on the trusted binary
    // keeping its output pipes open until it exits.
    const term = try child.wait(io);
    if (!term.success()) return error.SolcFailed;
    if (stderr.buffered().len != 0) return error.SolcWroteStderr;

    return streams.toOwnedSlice(0);
}

/// Returns an anonymous file holding `bytes`, with its cursor at offset zero.
/// The caller closes it.
///
/// The child inherits this open file description, cursor included, and reads
/// from wherever the cursor is. Positional writes leave it at zero, so no
/// rewind is needed.
fn createInputFile(io: Io, bytes: []const u8) !Io.File {
    // CLOEXEC keeps this descriptor out of concurrently spawned processes.
    // The child's stdin is a duplicate that does not carry the flag.
    const rc = linux.memfd_create("solc-input", linux.MFD.CLOEXEC);
    // Raw Linux syscalls report failure as a negated errno value.
    if (@as(isize, @bitCast(rc)) < 0) return error.InputFileCreateFailed;

    const file: Io.File = .{
        .handle = @intCast(rc),
        .flags = .{ .nonblocking = false },
    };
    errdefer file.close(io);

    try file.writePositionalAll(io, bytes, 0);
    return file;
}

/// Reads from the file's cursor, as the child does, and expects exactly
/// `expected` followed by end of file.
fn expectInputFile(expected: []const u8) !void {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const file = try createInputFile(io, expected);
    defer file.close(io);

    // The spare byte exposes any trailing data.
    const buffer = try gpa.alloc(u8, expected.len + 1);
    defer gpa.free(buffer);

    const rc = linux.read(file.handle, buffer.ptr, buffer.len);
    try std.testing.expectEqual(expected.len, rc);
    try std.testing.expectEqualSlices(u8, expected, buffer[0..rc]);
}

test "input file reads back exact bytes from offset zero" {
    try expectInputFile("{\"language\":\"Solidity\"}\n\x00\xff");
}

test "input file may be empty" {
    try expectInputFile("");
}

test "input file preserves multi-page input" {
    const gpa = std.testing.allocator;
    const bytes = try gpa.alloc(u8, 256 * 1024 + 7);
    defer gpa.free(bytes);
    for (bytes, 0..) |*byte, i| byte.* = @truncate(i *% 31 +% (i >> 8));

    try expectInputFile(bytes);
}

test "a failed partial write closes the anonymous input file" {
    const Fault = struct {
        opened: ?Io.File = null,
        retry_offset: ?u64 = null,
        closed: bool = false,

        fn write(ctx: ?*anyopaque, file: Io.File, _: []const u8, data: []const []const u8, _: usize, offset: u64) Io.File.WritePositionalError!usize {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.opened == null) {
                self.opened = file;
                // Commit a real prefix, then fail when the caller retries the rest.
                return file.writePositional(std.testing.io, &.{data[0][0..1]}, offset);
            }
            self.retry_offset = offset;
            return error.NoSpaceLeft;
        }

        fn close(ctx: ?*anyopaque, files: []const Io.File) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            for (files) |file| {
                if (file.handle == self.opened.?.handle) self.closed = true;
                file.close(std.testing.io);
            }
        }
    };
    var fault: Fault = .{};
    var vtable = std.testing.io.vtable.*;
    vtable.fileWritePositional = Fault.write;
    vtable.fileClose = Fault.close;
    const io: Io = .{ .vtable = &vtable, .userdata = &fault };
    try std.testing.expectError(error.NoSpaceLeft, createInputFile(io, "{}"));
    try std.testing.expectEqual(@as(?u64, 1), fault.retry_offset);
    try std.testing.expect(fault.closed);
}
