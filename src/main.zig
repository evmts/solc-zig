const std = @import("std");
const solc = @import("solc");

const usage = "usage: solc-json [--solc-js] /absolute/path/to/solc < request.json\n";

fn run(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 2 and std.mem.eql(u8, args[1], "--help")) {
        try std.Io.File.stdout().writeStreamingAll(init.io, usage);
        return;
    }
    const js = args.len == 3 and std.mem.eql(u8, args[1], "--solc-js");
    if (!js and (args.len != 2 or std.mem.eql(u8, args[1], "--solc-js"))) return error.Usage;
    const path = args[args.len - 1];
    if (!std.mem.startsWith(u8, path, "/")) return error.InvalidCompilerPath;
    var buffer: [8192]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(init.io, &buffer);
    const input = reader.interface.allocRemaining(init.gpa, .limited(solc.max_input)) catch |err| switch (err) {
        error.StreamTooLong => return error.RequestTooLarge,
        else => return err,
    };
    defer init.gpa.free(input);
    const output = try solc.compile(init.gpa, init.io, path, input, if (js) .solc_js else .native);
    defer init.gpa.free(output);
    try std.Io.File.stdout().writeStreamingAll(init.io, output);
}

pub fn main(init: std.process.Init) u8 {
    run(init) catch |err| {
        if (err == error.Usage) {
            std.debug.print(usage, .{});
        } else {
            std.debug.print("solc-json: {s}\n", .{@errorName(err)});
        }
        return 2;
    };
    return 0;
}
