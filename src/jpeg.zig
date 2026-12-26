//! A baseline JPEG encoder with the quantization tables and the chroma layout of the emulated
//! camera, neither of which ImageIO lets an app choose.

const std = @import("std");
const assert = std.debug.assert;

const lanes = 8;
const V = @Vector(lanes, f32);
pub const Block = [lanes]V;

/// Quantization steps in reading order; the file stores them in zigzag order.
pub const Tables = struct { luma: [64]u8, chroma: [64]u8 };

/// How many pixels share a chroma sample: two across (4:2:2), or two across and two down (4:2:0).
pub const Subsampling = enum { half_width, quarter };

pub const Image = struct { rgba: []const u8, width: u32, height: u32 };

const luma_standard = [64]u8{
    16, 11, 10, 16, 24,  40,  51,  61,  12, 12, 14, 19, 26,  58,  60,  55,
    14, 13, 16, 24, 40,  57,  69,  56,  14, 17, 22, 29, 51,  87,  80,  62,
    18, 22, 37, 56, 68,  109, 103, 77,  24, 35, 55, 64, 81,  104, 113, 92,
    49, 64, 78, 87, 103, 121, 120, 101, 72, 92, 95, 98, 112, 100, 103, 99,
};
const chroma_standard = [64]u8{
    17, 18, 24, 47, 99, 99, 99, 99, 18, 21, 26, 66, 99, 99, 99, 99,
    24, 26, 56, 99, 99, 99, 99, 99, 47, 66, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
    99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99, 99,
};

/// The same step for every detail, as in H.263 and MPEG-4, and a fine one for the mean.
pub fn flat_tables(step: u8) Tables {
    assert(step >= 8);
    var steps: [64]u8 = @splat(step);
    steps[0] = 8;
    return .{ .luma = steps, .chroma = steps };
}

/// The example tables of the JPEG standard, scaled as most cameras do. `.nearest` with
/// `200 - 2 * quality` per cent is what the IJG library calls a quality above 50.
pub fn scaled_tables(percent: f32, rounding: enum { nearest, down }) Tables {
    assert(percent > 0);
    assert(percent <= 200);
    const offset: f32 = if (rounding == .nearest) 0.5 else 0;
    var tables: Tables = undefined;
    for ([2]*[64]u8{ &tables.luma, &tables.chroma }, [2]*const [64]u8{
        &luma_standard,
        &chroma_standard,
    }) |table, standard| {
        for (table, standard) |*step, base| {
            const scaled = @as(f32, @floatFromInt(base)) * percent / 100;
            step.* = @intFromFloat(@max(1, @floor(scaled + offset)));
        }
    }
    return tables;
}

/// Canon's own tables for its "Fine" and "SuperFine" settings.
pub const canon_fine: Tables = .{
    .luma = .{
        1, 1,  1,  2,  3,  6,  8,  10, 1,  1,  2,  3,  4,  8,  9,  8,
        2, 2,  2,  3,  6,  8,  10, 8,  2,  2,  3,  4,  7,  12, 11, 9,
        3, 3,  8,  11, 10, 16, 15, 11, 3,  5,  8,  10, 12, 15, 16, 13,
        7, 10, 11, 12, 15, 17, 17, 14, 14, 13, 13, 15, 15, 14, 14, 14,
    },
    .chroma = .{
        4,  4,  5,  9,  15, 26, 26, 26, 4,  4,  5,  10, 19, 26, 26, 26,
        5,  5,  8,  9,  26, 26, 26, 26, 9,  10, 9,  13, 26, 26, 26, 26,
        15, 19, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26,
        26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26, 26,
    },
};
pub const canon_superfine: Tables = .{
    .luma = .{
        1, 1, 1, 1, 1, 2, 3, 3, 1, 1, 1, 1, 1, 3, 3, 3,
        1, 1, 1, 1, 2, 3, 3, 3, 1, 1, 1, 1, 2, 4, 4, 3,
        1, 1, 3, 4, 4, 6, 6, 4, 1, 2, 3, 3, 4, 5, 6, 5,
        2, 3, 4, 4, 5, 6, 6, 5, 5, 5, 5, 5, 5, 5, 5, 5,
    },
    .chroma = .{
        1,  1,  2,  4,  6,  11, 11, 11, 1,  1,  2,  4,  8,  11, 11, 11,
        2,  2,  3,  4,  11, 11, 11, 11, 4,  4,  4,  5,  11, 11, 11, 11,
        6,  8,  11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
        11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11, 11,
    },
};

/// Reading-order position of each coefficient in zigzag order.
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

/// A Huffman table as the file stores it: how many codes have each length from 1 to 16, then the
/// symbols in code order.
const HuffmanSpec = struct { counts: [16]u8, symbols: []const u8 };

const dc_luma: HuffmanSpec = .{
    .counts = .{ 0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0 },
    .symbols = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
};
const dc_chroma: HuffmanSpec = .{
    .counts = .{ 0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0 },
    .symbols = &.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11 },
};
const ac_luma: HuffmanSpec = .{
    .counts = .{ 0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d },
    .symbols = "\x01\x02\x03\x00\x04\x11\x05\x12\x21\x31\x41\x06\x13\x51\x61\x07\x22\x71" ++
        "\x14\x32\x81\x91\xa1\x08\x23\x42\xb1\xc1\x15\x52\xd1\xf0\x24\x33\x62\x72" ++
        "\x82\x09\x0a\x16\x17\x18\x19\x1a\x25\x26\x27\x28\x29\x2a\x34\x35\x36\x37" ++
        "\x38\x39\x3a\x43\x44\x45\x46\x47\x48\x49\x4a\x53\x54\x55\x56\x57\x58\x59" ++
        "\x5a\x63\x64\x65\x66\x67\x68\x69\x6a\x73\x74\x75\x76\x77\x78\x79\x7a\x83" ++
        "\x84\x85\x86\x87\x88\x89\x8a\x92\x93\x94\x95\x96\x97\x98\x99\x9a\xa2\xa3" ++
        "\xa4\xa5\xa6\xa7\xa8\xa9\xaa\xb2\xb3\xb4\xb5\xb6\xb7\xb8\xb9\xba\xc2\xc3" ++
        "\xc4\xc5\xc6\xc7\xc8\xc9\xca\xd2\xd3\xd4\xd5\xd6\xd7\xd8\xd9\xda\xe1\xe2" ++
        "\xe3\xe4\xe5\xe6\xe7\xe8\xe9\xea\xf1\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9\xfa",
};
const ac_chroma: HuffmanSpec = .{
    .counts = .{ 0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77 },
    .symbols = "\x00\x01\x02\x03\x11\x04\x05\x21\x31\x06\x12\x41\x51\x07\x61\x71\x13\x22" ++
        "\x32\x81\x08\x14\x42\x91\xa1\xb1\xc1\x09\x23\x33\x52\xf0\x15\x62\x72\xd1" ++
        "\x0a\x16\x24\x34\xe1\x25\xf1\x17\x18\x19\x1a\x26\x27\x28\x29\x2a\x35\x36" ++
        "\x37\x38\x39\x3a\x43\x44\x45\x46\x47\x48\x49\x4a\x53\x54\x55\x56\x57\x58" ++
        "\x59\x5a\x63\x64\x65\x66\x67\x68\x69\x6a\x73\x74\x75\x76\x77\x78\x79\x7a" ++
        "\x82\x83\x84\x85\x86\x87\x88\x89\x8a\x92\x93\x94\x95\x96\x97\x98\x99\x9a" ++
        "\xa2\xa3\xa4\xa5\xa6\xa7\xa8\xa9\xaa\xb2\xb3\xb4\xb5\xb6\xb7\xb8\xb9\xba" ++
        "\xc2\xc3\xc4\xc5\xc6\xc7\xc8\xc9\xca\xd2\xd3\xd4\xd5\xd6\xd7\xd8\xd9\xda" ++
        "\xe2\xe3\xe4\xe5\xe6\xe7\xe8\xe9\xea\xf2\xf3\xf4\xf5\xf6\xf7\xf8\xf9\xfa",
};

const Code = struct { bits: u16 = 0, len: u5 = 0 };
const CodeTable = [256]Code;

/// Huffman codes by symbol: codes of one length count up, and each longer length starts at twice
/// the next free code.
fn code_table(comptime spec: HuffmanSpec) CodeTable {
    @setEvalBranchQuota(4000);
    var table: CodeTable = @splat(.{});
    var code: u16 = 0;
    var index: usize = 0;
    for (spec.counts, 1..) |count, len| {
        for (0..count) |_| {
            table[spec.symbols[index]] = .{ .bits = code, .len = len };
            code += 1;
            index += 1;
        }
        code <<= 1;
    }
    assert(index == spec.symbols.len);
    return table;
}

const Codes = struct { dc: CodeTable, ac: CodeTable };
const codes_luma: Codes = .{ .dc = code_table(dc_luma), .ac = code_table(ac_luma) };
const codes_chroma: Codes = .{ .dc = code_table(dc_chroma), .ac = code_table(ac_chroma) };

/// More than one MCU can take: 6 blocks of 64 coefficients, 27 bits each, every byte stuffed.
const mcu_bytes_max: u32 = 6 * 64 * 27 / 8 * 2;

const Output = struct {
    bytes: []u8,
    len: usize = 0,
    /// Bits not written yet, in the low `pending` bits.
    bits: u64 = 0,
    pending: u6 = 0,

    fn append(output: *Output, bytes: []const u8) error{NoSpaceLeft}!void {
        if (output.bytes.len - output.len < bytes.len) return error.NoSpaceLeft;
        @memcpy(output.bytes[output.len..][0..bytes.len], bytes);
        output.len += bytes.len;
    }

    fn marker(output: *Output, code: u8, payload_len: usize) error{NoSpaceLeft}!void {
        assert(code >= 0xc0);
        assert(payload_len <= std.math.maxInt(u16) - 2);
        const len: u16 = @intCast(payload_len + 2);
        try output.append(&.{ 0xff, code, @truncate(len >> 8), @truncate(len) });
    }

    /// The caller made sure that the whole MCU fits.
    fn put_bits(output: *Output, value: u32, len: u5) void {
        assert(len <= 16);
        assert(value >> len == 0);
        output.bits = output.bits << len | value;
        output.pending += len;
        while (output.pending >= 8) {
            output.pending -= 8;
            const byte: u8 = @truncate(output.bits >> output.pending);
            output.bytes[output.len] = byte;
            output.len += 1;
            if (byte == 0xff) {
                output.bytes[output.len] = 0;
                output.len += 1;
            }
        }
    }

    /// A coefficient's magnitude bits: negative values count down from all ones.
    fn put_value(output: *Output, value: i32, size: u5) void {
        assert(size <= 11);
        assert(@abs(value) < @as(u32, 1) << size);
        const mask = (@as(u32, 1) << size) - 1;
        const raw = if (value < 0) value - 1 else value;
        output.put_bits(@as(u32, @bitCast(raw)) & mask, size);
    }
};

/// Encodes the image. `exif` is the payload of the APP1 segment. Returns the part of `bytes` in
/// use.
pub fn encode(
    image: *const Image,
    tables: *const Tables,
    subsampling: Subsampling,
    exif: []const u8,
    bytes: []u8,
) error{NoSpaceLeft}![]u8 {
    assert(image.width > 0 and image.width <= std.math.maxInt(u16));
    assert(image.height > 0 and image.height <= std.math.maxInt(u16));
    assert(image.rgba.len == @as(usize, image.width) * image.height * 4);
    var output: Output = .{ .bytes = bytes };
    try write_header(&output, image, tables, subsampling, exif);
    const steps_luma = reciprocals(&tables.luma);
    const steps_chroma = reciprocals(&tables.chroma);
    const mcu_height: u32 = if (subsampling == .quarter) 16 else 8;
    var previous: [3]i32 = @splat(0);
    var y: u32 = 0;
    while (y < image.height) : (y += mcu_height) {
        var x: u32 = 0;
        while (x < image.width) : (x += 16) {
            if (output.bytes.len - output.len < mcu_bytes_max) return error.NoSpaceLeft;
            const mcu = load_mcu(image, x, y, subsampling);
            for (mcu.luma[0 .. mcu_height / 4]) |*block| {
                write_block(&output, block, &steps_luma, &codes_luma, &previous[0]);
            }
            write_block(&output, &mcu.cb, &steps_chroma, &codes_chroma, &previous[1]);
            write_block(&output, &mcu.cr, &steps_chroma, &codes_chroma, &previous[2]);
        }
    }
    // Fill the last byte with ones.
    if (output.pending > 0) output.put_bits(0x7f, 7);
    try output.append(&.{ 0xff, 0xd9 });
    return output.bytes[0..output.len];
}

fn write_header(
    output: *Output,
    image: *const Image,
    tables: *const Tables,
    subsampling: Subsampling,
    exif: []const u8,
) error{NoSpaceLeft}!void {
    try output.append(&.{ 0xff, 0xd8 });
    if (exif.len > 0) {
        try output.marker(0xe1, exif.len);
        try output.append(exif);
    }
    try output.marker(0xdb, 2 * 65);
    for ([2]*const [64]u8{ &tables.luma, &tables.chroma }, 0..) |table, index| {
        try output.append(&.{@intCast(index)});
        for (zigzag) |position| try output.append(&.{table[position]});
    }
    const luma_factors: u8 = switch (subsampling) {
        .half_width => 0x21,
        .quarter => 0x22,
    };
    try output.marker(0xc0, 15);
    try output.append(&.{
        8,                           @truncate(image.height >> 8), @truncate(image.height),
        @truncate(image.width >> 8), @truncate(image.width),       3,
        1,                           luma_factors,                 0,
        2,                           0x11,                         1,
        3,                           0x11,                         1,
    });
    const specs = [_]HuffmanSpec{ dc_luma, ac_luma, dc_chroma, ac_chroma };
    var payload_len: usize = 0;
    for (specs) |spec| payload_len += 17 + spec.symbols.len;
    try output.marker(0xc4, payload_len);
    for (specs, [_]u8{ 0x00, 0x10, 0x01, 0x11 }) |spec, id| {
        try output.append(&.{id});
        try output.append(&spec.counts);
        try output.append(spec.symbols);
    }
    try output.marker(0xda, 10);
    try output.append(&.{ 3, 1, 0x00, 2, 0x11, 3, 0x11, 0, 63, 0 });
}

const Mcu = struct { luma: [4]Block, cb: Block, cr: Block };

/// One MCU as centred YCbCr blocks. Pixels past the right and bottom edges repeat the last ones.
fn load_mcu(image: *const Image, x: u32, y: u32, subsampling: Subsampling) Mcu {
    assert(x < image.width);
    assert(y < image.height);
    var mcu: Mcu = undefined;
    const rows: u32 = if (subsampling == .quarter) 16 else 8;
    const weight: V = @splat(if (subsampling == .quarter) 0.25 else 0.5);
    mcu.cb = @splat(@splat(0));
    mcu.cr = @splat(@splat(0));
    for (0..rows) |row| {
        const line: usize = @min(y + row, image.height - 1) * image.width;
        const columns: u32 = @min(16, image.width - x);
        var pixels: [16][4]u8 = undefined;
        @memcpy(
            std.mem.sliceAsBytes(pixels[0..columns]),
            image.rgba[(line + x) * 4 ..][0 .. columns * 4],
        );
        for (pixels[columns..]) |*pixel| pixel.* = pixels[columns - 1];
        var cb: [2]V = undefined;
        var cr: [2]V = undefined;
        for (0..2) |half| {
            var rgb: [3][lanes]f32 = undefined;
            for (pixels[half * lanes ..][0..lanes], 0..) |pixel, lane| {
                for (&rgb, pixel[0..3]) |*channel, byte| channel[lane] = @floatFromInt(byte);
            }
            const r: V = rgb[0];
            const g: V = rgb[1];
            const b: V = rgb[2];
            mcu.luma[row / 8 * 2 + half][row % 8] = splat(0.299) * r + splat(0.587) * g +
                splat(0.114) * b - splat(128);
            cb[half] = splat(-0.168736) * r - splat(0.331264) * g + splat(0.5) * b;
            cr[half] = splat(0.5) * r - splat(0.418688) * g - splat(0.081312) * b;
        }
        const target = if (subsampling == .quarter) row / 2 else row;
        mcu.cb[target] += pair_sums(cb) * weight;
        mcu.cr[target] += pair_sums(cr) * weight;
    }
    return mcu;
}

fn splat(value: f32) V {
    return @splat(value);
}

/// Adds horizontal neighbours: 16 samples become 8.
fn pair_sums(halves: [2]V) V {
    const even = @Vector(lanes, i32){ 0, 2, 4, 6, -1, -3, -5, -7 };
    const odd = @Vector(lanes, i32){ 1, 3, 5, 7, -2, -4, -6, -8 };
    return @shuffle(f32, halves[0], halves[1], even) + @shuffle(f32, halves[0], halves[1], odd);
}

const Matrix = [lanes][lanes]f32;

/// The orthonormal DCT-II matrix, one basis function per row.
pub const dct_matrix: Matrix = matrix: {
    var matrix: Matrix = undefined;
    for (&matrix, 0..) |*row, k| {
        for (row, 0..) |*value, n| {
            const half_waves: f32 = @floatFromInt((2 * n + 1) * k);
            const angle = std.math.pi * half_waves / 16;
            value.* = @cos(angle) * (if (k == 0) @sqrt(0.125) else 0.5);
        }
    }
    break :matrix matrix;
};

/// Undoes `dct_matrix`.
pub const dct_inverse_matrix: Matrix = matrix: {
    var matrix: Matrix = undefined;
    for (&matrix, 0..) |*row, n| {
        for (row, dct_matrix) |*value, basis| value.* = basis[n];
    }
    break :matrix matrix;
};

/// Transforms the columns and transposes, so that two calls make a two-dimensional transform.
pub fn transform_transpose(block: *const Block, matrix: *const Matrix) Block {
    var columns: Matrix = undefined;
    for (&columns, matrix) |*out, basis| {
        var sum = splat(0);
        for (block, basis) |row, factor| sum += row * splat(factor);
        out.* = sum;
    }
    var transposed: Block = undefined;
    for (&transposed, 0..) |*row, k| {
        var values: [lanes]f32 = undefined;
        for (&values, columns) |*value, column| value.* = column[k];
        row.* = values;
    }
    return transposed;
}

fn reciprocals(table: *const [64]u8) Block {
    var block: Block = undefined;
    for (&block, 0..) |*row, line| {
        var values: [lanes]f32 = undefined;
        for (&values, table[line * lanes ..][0..lanes]) |*value, step| {
            assert(step > 0);
            value.* = 1 / @as(f32, @floatFromInt(step));
        }
        row.* = values;
    }
    return block;
}

fn write_block(
    output: *Output,
    block: *const Block,
    steps: *const Block,
    codes: *const Codes,
    previous: *i32,
) void {
    const spectrum = transform_transpose(
        &transform_transpose(block, &dct_matrix),
        &dct_matrix,
    );
    var levels: [64]i32 = undefined;
    for (spectrum, steps, 0..) |row, step, line| {
        levels[line * lanes ..][0..lanes].* = @as(
            @Vector(lanes, i32),
            @intFromFloat(@round(row * step)),
        );
    }
    const difference = levels[0] - previous.*;
    previous.* = levels[0];
    const dc_size = magnitude_bits(difference);
    const dc_code = codes.dc[dc_size];
    output.put_bits(dc_code.bits, dc_code.len);
    output.put_value(difference, dc_size);
    var zeros: u8 = 0;
    for (zigzag[1..]) |position| {
        const level = levels[position];
        if (level == 0) {
            zeros += 1;
            continue;
        }
        while (zeros >= 16) : (zeros -= 16) {
            output.put_bits(codes.ac[0xf0].bits, codes.ac[0xf0].len);
        }
        const size = magnitude_bits(level);
        const code = codes.ac[zeros << 4 | size];
        assert(code.len > 0);
        output.put_bits(code.bits, code.len);
        output.put_value(level, size);
        zeros = 0;
    }
    if (zeros > 0) output.put_bits(codes.ac[0].bits, codes.ac[0].len);
}

fn magnitude_bits(value: i32) u5 {
    const size: u5 = @intCast(32 - @clz(@abs(value)));
    assert(size <= 11);
    return size;
}
