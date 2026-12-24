const std = @import("std");

pub const Sample = struct {
    total: u32,
};

pub fn addNumbers(a: u32, b: u32) u32 {
    return a + b;
}

pub fn makeCopy(allocator: std.mem.Allocator, input: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, input.len);
    errdefer allocator.free(buf);
    @memcpy(buf, input);
    return buf;
}

pub fn formatSummary(io: std.Io, dst: []u8, value: u64) ![]const u8 {
    _ = io;
    const narrowed = std.math.cast(u32, value) orelse return error.Overflow;
    const sample = Sample{ .total = narrowed };
    var writer = std.Io.Writer.fixed(dst);
    try writer.print("total={d}", .{sample.total});
    try writer.flush();
    return writer.buffered();
}

test "addNumbers sums two integers" {
    try std.testing.expectEqual(@as(u32, 5), addNumbers(2, 3));
}

test "makeCopy duplicates bytes with cleanup" {
    const copy = try makeCopy(std.testing.allocator, "ok");
    defer std.testing.allocator.free(copy);
    try std.testing.expectEqualStrings("ok", copy);
}

test "formatSummary formats narrowed value" {
    var out: [32]u8 = undefined;
    const text = try formatSummary(std.testing.io, &out, 42);
    try std.testing.expectEqualStrings("total=42", text);
}
