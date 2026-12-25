//! Noise and sharpness of a finished photo, to hold the emulated cameras to real ones.

const std = @import("std");
const assert = std.debug.assert;

pub const Detail = struct {
    /// Standard deviations in 8-bit levels in the flattest twentieth of the picture.
    noise_luma: f32,
    noise_chroma: f32,
    /// How alike the noise of neighbouring pixels is: 0 for per-pixel noise, near 1 for blotches.
    grain: f32,
    /// Pixels that the sharper edges take to go from 10% to 90% of their height.
    edge_px: f32,
};

pub const Image = struct { rgba: []const u8, width: u32, height: u32 };

const block_px: u32 = 32;
const block_pixels: u32 = block_px * block_px;

const Block = struct {
    noise_luma: f32,
    noise_chroma: f32,
    grain: f32,

    fn flatter(_: void, a: Block, b: Block) bool {
        return a.noise_luma < b.noise_luma;
    }
};

pub fn detail(gpa: std.mem.Allocator, image: *const Image) !Detail {
    assert(image.rgba.len == @as(usize, image.width) * image.height * 4);
    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(gpa);
    var y: u32 = 0;
    while (y + block_px <= image.height) : (y += block_px) {
        var x: u32 = 0;
        while (x + block_px <= image.width) : (x += block_px) {
            if (measure_block(image, x, y)) |block| try blocks.append(gpa, block);
        }
    }
    const nan = std.math.nan(f32);
    const edge_px = try edge_width(gpa, image);
    if (blocks.items.len == 0) {
        return .{ .noise_luma = nan, .noise_chroma = nan, .grain = nan, .edge_px = edge_px };
    }
    std.mem.sort(Block, blocks.items, {}, Block.flatter);
    // The median of the flattest twentieth.
    const block = blocks.items[blocks.items.len / 40];
    return .{
        .noise_luma = block.noise_luma,
        .noise_chroma = block.noise_chroma,
        .grain = block.grain,
        .edge_px = edge_px,
    };
}

/// Null for a block that is too dark, too bright or perfectly smooth to show noise.
fn measure_block(image: *const Image, x: u32, y: u32) ?Block {
    assert(x + block_px <= image.width);
    assert(y + block_px <= image.height);
    var planes: [3][block_pixels]f32 = undefined;
    for (0..block_px) |row| {
        const line = (@as(usize, y + row) * image.width + x) * 4;
        for (0..block_px) |column| {
            const pixel = image.rgba[line + column * 4 ..][0..3];
            const ycc = luma_and_colour(pixel);
            for (&planes, ycc) |*plane, value| plane[row * block_px + column] = value;
        }
    }
    const mean = remove_plane(&planes[0]);
    if (mean < 25 or mean > 200) return null;
    _ = remove_plane(&planes[1]);
    _ = remove_plane(&planes[2]);
    const variance = mean_square(&planes[0]);
    if (variance < 0.01) return null;
    var differences: f32 = 0;
    for (0..block_px) |row| {
        const line = planes[0][row * block_px ..][0..block_px];
        for (line[1..], line[0 .. block_px - 1]) |next, value| {
            differences += (next - value) * (next - value);
        }
    }
    differences /= block_px * (block_px - 1);
    return .{
        .noise_luma = @sqrt(variance),
        .noise_chroma = @sqrt((mean_square(&planes[1]) + mean_square(&planes[2])) / 2),
        .grain = 1 - differences / (2 * variance),
    };
}

fn luma_and_colour(pixel: *const [3]u8) [3]f32 {
    const r: f32 = @floatFromInt(pixel[0]);
    const g: f32 = @floatFromInt(pixel[1]);
    const b: f32 = @floatFromInt(pixel[2]);
    const luma = 0.299 * r + 0.587 * g + 0.114 * b;
    return .{ luma, (b - luma) * 0.564, (r - luma) * 0.713 };
}

/// Subtracts the best-fitting plane, which is lighting rather than noise, and returns the mean.
fn remove_plane(values: *[block_pixels]f32) f32 {
    const middle = @as(f32, @floatFromInt(block_px - 1)) / 2;
    var mean: f32 = 0;
    var slope_x: f32 = 0;
    var slope_y: f32 = 0;
    var squares: f32 = 0;
    for (values, 0..) |value, index| {
        const x = @as(f32, @floatFromInt(index % block_px)) - middle;
        const y = @as(f32, @floatFromInt(index / block_px)) - middle;
        mean += value;
        slope_x += value * x;
        slope_y += value * y;
        squares += x * x;
    }
    assert(squares > 0);
    mean /= block_pixels;
    for (values, 0..) |*value, index| {
        const x = @as(f32, @floatFromInt(index % block_px)) - middle;
        const y = @as(f32, @floatFromInt(index / block_px)) - middle;
        value.* -= mean + (slope_x * x + slope_y * y) / squares;
    }
    assert(std.math.isFinite(mean));
    return mean;
}

fn mean_square(values: *const [block_pixels]f32) f32 {
    var sum: f32 = 0;
    for (values) |value| sum += value * value;
    assert(sum >= 0);
    return sum / block_pixels;
}

const edge_length_max: u32 = 24;
const edge_height_min: f32 = 64;

/// The first quartile of the widths of high edges along every fourth row. NaN without edges.
fn edge_width(gpa: std.mem.Allocator, image: *const Image) !f32 {
    assert(image.width > 1);
    var widths: std.ArrayList(f32) = .empty;
    defer widths.deinit(gpa);
    const luma = try gpa.alloc(f32, image.width);
    defer gpa.free(luma);
    var y: u32 = 0;
    while (y < image.height) : (y += 4) {
        const row = image.rgba[@as(usize, y) * image.width * 4 ..][0 .. image.width * 4];
        for (luma, 0..) |*value, x| value.* = luma_and_colour(row[x * 4 ..][0..3])[0];
        var begin: usize = 0;
        for (1..luma.len) |x| {
            const last = x + 1 == luma.len;
            const rises = luma[x] > luma[x - 1];
            const turns = last or luma[x] == luma[x + 1] or (luma[x + 1] > luma[x]) != rises;
            if (!turns) continue;
            const run = luma[begin .. x + 1];
            begin = x;
            if (run.len > edge_length_max) continue;
            if (@abs(run[run.len - 1] - run[0]) < edge_height_min) continue;
            try widths.append(gpa, crossing(run, 0.9) - crossing(run, 0.1));
        }
    }
    if (widths.items.len == 0) return std.math.nan(f32);
    std.mem.sort(f32, widths.items, {}, std.sort.asc(f32));
    return widths.items[widths.items.len / 4];
}

/// Where a monotonic run reaches this fraction of its height.
fn crossing(run: []const f32, fraction: f32) f32 {
    assert(run.len >= 2);
    const height = run[run.len - 1] - run[0];
    assert(height != 0);
    for (run[1..], 1..) |value, index| {
        const reached = (value - run[0]) / height;
        if (reached < fraction) continue;
        const before = (run[index - 1] - run[0]) / height;
        const way = (fraction - before) / (reached - before);
        return @as(f32, @floatFromInt(index - 1)) + way;
    }
    return @floatFromInt(run.len - 1);
}

test "detail: finds the noise and the edge width it is given" {
    // Goal: the numbers mean what they say. Method: noise of 3 levels on grey, with a ramp of 10
    // pixels whose 10% to 90% take 8.
    const gpa = std.testing.allocator;
    const width = 512;
    const height = 256;
    const pixels = try gpa.alloc(u8, width * height * 4);
    defer gpa.free(pixels);
    var random: std.Random.DefaultPrng = .init(1);
    for (0..width * height) |index| {
        const x: f32 = @floatFromInt(index % width);
        const ramp = std.math.clamp((x - 400) / 10, 0, 1) * 100;
        const noise = if (x < 390) random.random().floatNorm(f32) * 3 else 0;
        const value: u8 = @intFromFloat(@round(100 + ramp + noise));
        pixels[index * 4 ..][0..4].* = .{ value, value, value, 255 };
    }
    const measured = try detail(gpa, &.{ .rgba = pixels, .width = width, .height = height });
    try std.testing.expectApproxEqAbs(@as(f32, 2.9), measured.noise_luma, 0.3);
    try std.testing.expectApproxEqAbs(@as(f32, 0), measured.grain, 0.1);
    try std.testing.expectApproxEqAbs(@as(f32, 8), measured.edge_px, 0.1);
}
