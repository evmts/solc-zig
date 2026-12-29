//! Read trusted local files in command-line order and print a Tevm request.
const std = @import("std");
const solc = @import("solc");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.ExpectedModeAndFiles;
    const optimize = if (std.mem.eql(u8, args[1], "on"))
        true
    else if (std.mem.eql(u8, args[1], "off"))
        false
    else
        return error.ExpectedOnOrOff;
    const sources = try a.alloc(solc.Source, args.len - 2);
    var remaining: usize = solc.max_input;
    for (args[2..], sources) |name, *source| {
        const content = try std.Io.Dir.cwd().readFileAlloc(init.io, name, a, .limited(remaining + 1));
        remaining -= content.len;
        source.* = .{ .name = name, .content = content };
    }
    const data = try solc.tevmInput(a, sources, optimize);
    try std.Io.File.stdout().writeStreamingAll(init.io, data);
}
