//! The output selection used by @tevm/cli compile.
const std = @import("std");
const solc = @import("root.zig");
const Text = []const u8;

pub const Source = struct { name: Text, content: Text };

/// Build the CLI request in caller order. Neither names nor contents are
/// interpreted as local paths. The returned JSON belongs to the caller.
pub fn tevmInput(a: std.mem.Allocator, sources: []const Source, optimize: bool) ![]u8 {
    if (sources.len == 0) return error.ExpectedSources;

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const scratch = arena.allocator();
    var inputs = std.json.ObjectMap.empty;
    var remaining: usize = solc.max_input;
    for (sources) |src| {
        for ([_]Text{ src.name, src.content }) |field| {
            if (field.len > remaining) return error.RequestTooLarge;
            remaining -= field.len;
            if (!std.unicode.utf8ValidateSlice(field)) return error.InvalidUtf8;
        }
        if (inputs.contains(src.name)) return error.DuplicateSource;
        var file = std.json.ObjectMap.empty;
        try file.put(scratch, "content", .{ .string = src.content });
        try inputs.put(scratch, src.name, .{ .object = file });
    }
    const data = .{
        .language = "Solidity",
        .sources = std.json.Value{ .object = inputs },
        .settings = .{
            .optimizer = .{ .enabled = optimize, .runs = 200 },
            .outputSelection = .{
                .@"*" = .{ .@"*" = .{ "abi", "evm.bytecode", "evm.deployedBytecode" } },
            },
        },
    };
    const result = try std.json.Stringify.valueAlloc(a, data, .{});
    errdefer a.free(result);
    if (result.len > solc.max_input) return error.RequestTooLarge;
    return result;
}
