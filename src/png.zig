/// The pieces of a PNG file, from the zlib-compressed rows writeIdatZlib makes.
pub const Iterator = struct {
    state: u8 = 0,
    idat_zlib: []const u8,
    ihdr: [13]u8,
    buf: [4]u8 = undefined,

    pub fn init(size: u16, idat_zlib: []const u8) Iterator {
        var ihdr: [13]u8 = undefined;
        std.mem.writeInt(u32, ihdr[0..4], size, .big);
        std.mem.writeInt(u32, ihdr[4..8], size, .big);
        ihdr[8] = 8; // bit depth
        ihdr[9] = 6; // color type: RGBA
        ihdr[10] = 0; // compression
        ihdr[11] = 0; // filter
        ihdr[12] = 0; // interlace
        return .{ .idat_zlib = idat_zlib, .ihdr = ihdr };
    }

    /// The size of the whole PNG file.
    pub fn fileSize(self: *const Iterator) u32 {
        const chunk_overhead = 12; // length, type and CRC
        return @intCast(8 + 3 * chunk_overhead + self.ihdr.len + self.idat_zlib.len);
    }

    pub fn next(self: *Iterator) ?[]const u8 {
        defer self.state += 1;
        return switch (self.state) {
            0 => &.{ 137, 80, 78, 71, 13, 10, 26, 10 }, // PNG signature
            1 => self.int(u32, 13), // IHDR length
            2 => "IHDR",
            3 => &self.ihdr,
            4 => self.crc("IHDR", &self.ihdr),
            5 => self.int(u32, @intCast(self.idat_zlib.len)), // IDAT length
            6 => "IDAT",
            7 => self.idat_zlib,
            8 => self.crc("IDAT", self.idat_zlib),
            9 => self.int(u32, 0), // IEND length
            10 => "IEND",
            11 => self.crc("IEND", &.{}),
            else => null,
        };
    }

    fn int(self: *Iterator, comptime T: type, value: T) []const u8 {
        std.mem.writeInt(T, &self.buf, value, .big);
        return &self.buf;
    }

    fn crc(self: *Iterator, chunk_type: *const [4]u8, data: []const u8) []const u8 {
        var h = std.hash.Crc32.init();
        h.update(chunk_type);
        h.update(data);
        std.mem.writeInt(u32, &self.buf, h.final(), .big);
        return &self.buf;
    }
};

test "Iterator output decodes to the original pixels" {
    const icon_gen = @import("icon_gen.zig");
    const allocator = std.testing.allocator;
    const size = 5;
    var pixels: [size * size][4]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = .{ @intCast(i * 10), @intCast(255 - i), @intCast(i * 3), @intCast(i * 7) };

    var zlib: std.Io.Writer.Allocating = try .initCapacity(allocator, 4096);
    defer zlib.deinit();
    try icon_gen.writeIdatZlib(&zlib.writer, .{ .width = size, .height = size, .pixels = &pixels }, size);

    var file: std.ArrayList(u8) = .empty;
    defer file.deinit(allocator);
    var iter: Iterator = .init(size, zlib.written());
    while (iter.next()) |chunk| try file.appendSlice(allocator, chunk);
    try std.testing.expectEqual(file.items.len, iter.fileSize());

    // decodePng checks the signature, the chunk CRCs and IHDR
    const decoded = try icon_gen.decodePng(allocator, file.items);
    defer allocator.free(decoded.pixels);
    try std.testing.expectEqual(size, decoded.width);
    try std.testing.expectEqual(size, decoded.height);
    try std.testing.expectEqualSlices([4]u8, &pixels, decoded.pixels);
}

const std = @import("std");
