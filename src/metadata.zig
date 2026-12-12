//! Git identities stay byte-exact in the model. Only these display projections
//! may be measured or passed to a text renderer. No projection is an operand.
const std = @import("std");
const chasen = @import("chasen");

/// For a bounded, single-line field. Borrow plain input for the frame and
/// materialize escapes only when needed. Use a window for long or scrolled rows.
pub fn field(arena: std.mem.Allocator, raw: []const u8) std.mem.Allocator.Error![]const u8 {
    return (try escapedAlloc(arena, raw)) orelse raw;
}

/// Null means the bytes can be displayed unchanged.
pub fn escapedAlloc(
    allocator: std.mem.Allocator,
    raw: []const u8,
) std.mem.Allocator.Error!?[]u8 {
    if (printablePrefixLen(raw) == raw.len) return null;
    const storage = try allocator.alloc(u8, measure(raw).output_len);
    fillEscaped(raw, storage);
    return storage;
}

/// The caller supplies a growing writer for the entire escaped field.
pub fn writeField(writer: *std.Io.Writer, raw: []const u8) !void {
    if (printablePrefixLen(raw) == raw.len) return writer.writeAll(raw);
    const storage = try writer.writableSlice(measure(raw).output_len);
    fillEscaped(raw, storage);
}

fn fillEscaped(raw: []const u8, storage: []u8) void {
    const scan = scanDisplayWindow(raw, 0, std.math.maxInt(usize), storage.len, storage);
    std.debug.assert(scan.output_len == storage.len);
}

/// A C1 control is shown as two four-cell byte escapes.
pub const max_escape_cells = 8;

const Projection = enum { raw, patch, inspected };

/// A measurement owns no text. Keep the original clipping budget even when
/// a wide grapheme or byte escape leaves a gap at the viewport boundary.
pub const Clip = struct {
    raw: []const u8,
    skip: usize,
    budget: u16,
    visible: Measure,
    projection: Projection,
    before: []const u8 = "",
    after: []const u8 = "",

    pub fn window(raw: []const u8, skip: usize, budget: u16) Clip {
        return init(raw, skip, budget, .raw);
    }

    fn init(raw: []const u8, skip: usize, budget: u16, projection: Projection) Clip {
        const capacity = if (projection == .inspected)
            std.math.maxInt(usize)
        else
            @as(usize, budget) * 4 + max_escape_cells;
        return .{
            .raw = raw,
            .skip = skip,
            .budget = budget,
            .projection = projection,
            .visible = scanWindow(raw, skip, budget, capacity, null, projection),
        };
    }

    pub fn head(raw: []const u8, skip: usize, available: u16) Clip {
        return leading(raw, skip, available, .raw);
    }

    /// Budget the inspected identifier by cells alone. A row of joined
    /// emoji can fit in the window yet exceed the normal byte allowance.
    pub fn inspected(raw: []const u8, skip: usize, available: u16) Clip {
        return leading(raw, skip, available, .inspected);
    }

    /// Git may already have quoted some paths in a formatted patch line.
    pub fn patch(line: []const u8, available: u16) Clip {
        return leading(line, 0, available, .patch);
    }

    fn leading(raw: []const u8, skip: usize, available: u16, projection: Projection) Clip {
        const whole = init(raw, skip, available, projection);
        if (!whole.visible.clipped) return whole;
        if (projection == .inspected and available <= max_escape_cells) return whole;
        const result_width = available -| 1;
        var result = init(raw, skip, result_width, projection);
        result.after = "…";
        return result;
    }

    pub fn tail(raw: []const u8, available: u16) Clip {
        const full = escapedDisplayWidth(raw);
        if (available == 0 or full <= available) return window(raw, 0, available);
        const budget = available -| 2;
        var result = window(raw, full - budget, budget);
        // Only a raw slash can supply the separator. A backslash begins an escape.
        result.before = if (available == 1 or result.visible.starts_with_slash) "…" else "…/";
        return result;
    }

    pub fn width(self: Clip) u16 {
        const markers = chasen.text.displayWidth(self.before) +
            chasen.text.displayWidth(self.after);
        return @intCast(self.visible.columns + markers);
    }

    pub fn alloc(self: Clip, allocator: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        const len = self.before.len + self.visible.output_len + self.after.len;
        const result = try allocator.alloc(u8, len);
        @memcpy(result[0..self.before.len], self.before);
        const body = result[self.before.len..][0..self.visible.output_len];
        const scan = scanWindow(self.raw, self.skip, self.budget, body.len, body, self.projection);
        std.debug.assert(scan.output_len == body.len and scan.columns == self.visible.columns);
        @memcpy(result[len - self.after.len ..], self.after);
        return result;
    }

    pub fn draw(
        self: Clip,
        surface: *chasen.Surface,
        at: chasen.Position,
        style: chasen.TextStyle,
    ) !void {
        if (self.width() == 0) return;
        _ = surface.borrowTextAt(at, try self.alloc(surface.frameAllocator()), style);
    }
};

pub const DisplayWindow = struct {
    storage: []u8,
    len: usize,

    pub fn text(self: DisplayWindow) []const u8 {
        return self.storage[0..self.len];
    }

    pub fn deinit(self: *DisplayWindow, allocator: std.mem.Allocator) void {
        allocator.free(self.storage);
        self.* = undefined;
    }
};

const EscapedDisplayToken = struct {
    bytes: [max_escape_cells]u8 = undefined,
    len: usize,
    columns: u16,
    consumed: usize,
};

pub const Measure = struct {
    columns: usize = 0,
    first: u16 = 0,
    last: u16 = 0,
    starts_with_slash: bool = false,
    clipped: bool = false,
    output_len: usize = 0,
};

/// Produces only the requested terminal-cell window of a raw path identity.
/// The allocation is bounded by `4 * width + 8`, independent of raw path
/// length, control-byte expansion, horizontal skip, or combining characters.
/// Printable valid UTF-8 is measured, skipped, and copied as complete extended
/// grapheme clusters, matching `chasen.text`. A single adversarial grapheme
/// that cannot fit the bounded storage is omitted whole rather than fragmented.
pub fn displayWindowAlloc(
    allocator: std.mem.Allocator,
    raw: []const u8,
    skip_columns: usize,
    width: usize,
) !DisplayWindow {
    const capacity = try std.math.add(usize, try std.math.mul(usize, width, 4), 8);
    const storage = try allocator.alloc(u8, capacity);
    errdefer allocator.free(storage);

    const scan = scanDisplayWindow(raw, skip_columns, width, capacity, storage);
    return .{ .storage = storage, .len = scan.output_len };
}

/// Measures the complete injective display projection of a raw path without
/// allocating its escaped text. It deliberately uses the same scanner as
/// `displayWindowAlloc`, so controls, invalid UTF-8, backslashes, grapheme
/// clusters, and terminal-cell width cannot acquire a second interpretation.
pub fn escapedDisplayWidth(raw: []const u8) usize {
    return measure(raw).columns;
}

pub fn measure(raw: []const u8) Measure {
    return scanDisplayWindow(
        raw,
        0,
        std.math.maxInt(usize),
        std.math.maxInt(usize),
        null,
    );
}

/// Measures the cells that `displayWindowAlloc` would actually emit for one
/// bounded viewport, including its complete-grapheme and bounded-storage
/// rules. Header hit testing uses this rather than allocating display text or
/// treating raw byte length as terminal width.
pub fn displayWindowWidth(raw: []const u8, skip_columns: usize, width: usize) usize {
    const scaled = std.math.mul(usize, width, 4) catch std.math.maxInt(usize);
    const capacity = std.math.add(usize, scaled, 8) catch std.math.maxInt(usize);
    return scanDisplayWindow(raw, skip_columns, width, capacity, null).columns;
}

fn scanDisplayWindow(
    raw: []const u8,
    skip_columns: usize,
    width: usize,
    output_capacity: usize,
    output: ?[]u8,
) Measure {
    return scanWindow(raw, skip_columns, width, output_capacity, output, .raw);
}

fn scanWindow(
    raw: []const u8,
    skip_columns: usize,
    width: usize,
    output_capacity: usize,
    output: ?[]u8,
    projection: Projection,
) Measure {
    var scan = Scanner{
        .skip = skip_columns,
        .width = width,
        .capacity = output_capacity,
        .output = output,
    };
    if (width == 0) return scan.result;

    var quoted = false;
    var remaining = raw;
    while (remaining.len != 0) {
        const len = printablePrefixLen(remaining);
        if (len > 0) {
            const printable = remaining[0..len];
            if (projection == .patch and std.mem.countScalar(u8, printable, '"') % 2 != 0) {
                quoted = !quoted;
            }
            var iter = chasen.text.graphemeIterator(printable);
            while (iter.next()) |grapheme| {
                const bytes = grapheme.bytes(printable);
                if (!scan.append(bytes, chasen.text.displayWidth(bytes))) return scan.result;
            }
            remaining = remaining[len..];
        } else {
            if (quoted and remaining[0] == '\\' and remaining.len >= 2) {
                // Keep Git's C escapes. Consume an escaped quote with its
                // backslash so it cannot end the quoted path.
                const n = gitEscapeLen(remaining);
                if (n > 0) {
                    if (!scan.append(remaining[0..n], n)) break;
                    remaining = remaining[n..];
                    continue;
                }
            }
            const token = escapedDisplayToken(remaining);
            if (!scan.append(token.bytes[0..token.len], token.columns)) break;
            remaining = remaining[token.consumed..];
        }
    }
    return scan.result;
}

const Scanner = struct {
    skip: usize,
    width: usize,
    capacity: usize,
    output: ?[]u8,
    result: Measure = .{},

    /// Stop at a complete unit. Starting inside a wide unit skips all of it.
    fn append(self: *Scanner, bytes: []const u8, cells: u16) bool {
        if (self.skip > 0) {
            self.skip -|= cells;
            return true;
        }
        const m = &self.result;
        if (cells > self.width - m.columns or bytes.len > self.capacity - m.output_len) {
            m.clipped = true;
            return false;
        }
        if (m.output_len == 0) {
            m.first = cells;
            m.starts_with_slash = std.mem.eql(u8, bytes, "/");
        }
        if (self.output) |storage| {
            @memcpy(storage[m.output_len..][0..bytes.len], bytes);
        }
        m.output_len += bytes.len;
        m.columns += cells;
        m.last = cells;
        return true;
    }
};

fn gitEscapeLen(bytes: []const u8) u16 {
    std.debug.assert(bytes.len >= 2 and bytes[0] == '\\');
    return switch (bytes[1]) {
        'a', 'b', 't', 'n', 'v', 'f', 'r', '"', '\\' => 2,
        '0'...'3' => if (bytes.len >= 4 and
            bytes[2] -% '0' < 8 and bytes[3] -% '0' < 8) 4 else 0,
        else => 0,
    };
}

/// A single CR immediately before LF is part of the line separator.
pub fn beforeLf(line: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
}

/// Returns the longest prefix that can be passed to Chasen's grapheme
/// iterator without exposing raw controls, invalid UTF-8, or the display escape
/// introducer. Scanning maximal runs keeps the full operation linear.
fn printablePrefixLen(raw: []const u8) usize {
    var index: usize = 0;
    while (index < raw.len) {
        const byte = raw[index];
        if (byte == '\\' or byte < 0x20 or byte == 0x7f) break;
        if (byte <= 0x7e) {
            index += 1;
            continue;
        }

        const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch break;
        const end = index + @as(usize, sequence_len);
        if (end > raw.len or !std.unicode.utf8ValidateSlice(raw[index..end])) break;
        const scalar = std.unicode.utf8Decode(raw[index..end]) catch break;
        if (scalar >= 0x80 and scalar <= 0x9f) break;
        index = end;
    }
    return index;
}

fn escapedDisplayToken(raw: []const u8) EscapedDisplayToken {
    const byte = raw[0];
    if (byte == '\\') {
        var token = EscapedDisplayToken{ .len = 2, .columns = 2, .consumed = 1 };
        token.bytes[0..2].* = "\\\\".*;
        return token;
    }
    if (byte >= 0x80) {
        const sequence_len = std.unicode.utf8ByteSequenceLength(byte) catch
            return escapedByteToken(byte);
        const end: usize = sequence_len;
        if (end <= raw.len and std.unicode.utf8ValidateSlice(raw[0..end])) {
            const scalar = std.unicode.utf8Decode(raw[0..end]) catch return escapedByteToken(byte);
            if (scalar >= 0x80 and scalar <= 0x9f) {
                var token = EscapedDisplayToken{
                    .len = end * 4,
                    .columns = @intCast(end * 4),
                    .consumed = end,
                };
                for (raw[0..end], 0..) |sequence_byte, index| {
                    writeEscapedByte(token.bytes[index * 4 ..][0..4], sequence_byte);
                }
                return token;
            }
        }
    }
    return escapedByteToken(byte);
}

fn escapedByteToken(byte: u8) EscapedDisplayToken {
    var token = EscapedDisplayToken{ .len = 4, .columns = 4, .consumed = 1 };
    writeEscapedByte(token.bytes[0..4], byte);
    return token;
}

fn writeEscapedByte(output: []u8, byte: u8) void {
    std.debug.assert(output.len == 4);
    _ = std.fmt.bufPrint(output, "\\x{X:0>2}", .{byte}) catch unreachable;
}

test "metadata display preserves complete units when clipping from either side" {
    var ts: chasen.testing.TestSurface = undefined;
    try ts.init(10, 6);
    defer ts.deinit();
    const clips = [_]Clip{
        Clip.tail("prefix\x1b.txt", 10),
        Clip.tail("prefix\\ab.txt", 10),
        Clip.tail("prefix/\u{85}", 10),
        Clip.tail("prefix/abc.txt", 10),
        Clip.head("ab\u{85}x", 0, 10),
        Clip.head("日\x7f本\xff", 0, 10),
    };
    for (clips, 0..) |clip, row| {
        try clip.draw(&ts.surface, .{ .col = 0, .row = @intCast(row) }, .{});
    }
    const snapshot = try ts.snapshot(std.testing.allocator);
    defer std.testing.allocator.free(snapshot);
    try std.testing.expect(std.mem.startsWith(
        u8,
        snapshot,
        "…/\\x1B.txt\n…/\\\\ab.txt\n…/\\xC2\\x85\n…/abc.txt \nab…       \n",
    ));
    try ts.expectCellText(.{ .col = 2, .row = 5 }, "\\");
    try ts.expectCellText(.{ .col = 6, .row = 5 }, "本");
    try ts.expectCellText(.{ .col = 8, .row = 5 }, "…");
    try ts.expectCellText(.{ .col = 9, .row = 5 }, " ");
}

test "repository manifest display escaping is injective for escape syntax" {
    var literal = try displayWindowAlloc(std.testing.allocator, "\\x1B", 0, 32);
    defer literal.deinit(std.testing.allocator);
    var control = try displayWindowAlloc(std.testing.allocator, "\x1b", 0, 32);
    defer control.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("\\\\x1B", literal.text());
    try std.testing.expectEqualStrings("\\x1B", control.text());
    try std.testing.expect(!std.mem.eql(u8, literal.text(), control.text()));
}

test "repository manifest display escaping preserves valid UTF-8 and escapes invalid bytes" {
    var escaped = try displayWindowAlloc(std.testing.allocator, "日本語\xff", 0, 32);
    defer escaped.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("日本語\\xFF", escaped.text());
}

test "repository manifest display escaping rejects encoded C1 controls" {
    var escaped = try displayWindowAlloc(
        std.testing.allocator,
        "前\x7f\u{0080}中\u{0085}後\u{009f}",
        0,
        80,
    );
    defer escaped.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("前\\x7F\\xC2\\x80中\\xC2\\x85後\\xC2\\x9F", escaped.text());
}

test "repository manifest display window preserves combining grapheme at boundary" {
    var window = try displayWindowAlloc(std.testing.allocator, "e\u{301}x", 0, 1);
    defer window.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("e\u{301}", window.text());
}

test "repository manifest display window skips complete combining grapheme" {
    var window = try displayWindowAlloc(std.testing.allocator, "e\u{301}x", 1, 1);
    defer window.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("x", window.text());
}

test "repository manifest display window preserves ZWJ grapheme only when it fits" {
    var exact = try displayWindowAlloc(std.testing.allocator, "👩‍🚀x", 0, 2);
    defer exact.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("👩‍🚀", exact.text());

    var insufficient = try displayWindowAlloc(std.testing.allocator, "👩‍🚀x", 0, 1);
    defer insufficient.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("", insufficient.text());
}

test "repository manifest display window omits overlong grapheme without fragment" {
    const combining = "\u{301}";
    const combining_count = 32;
    var raw: [1 + combining.len * combining_count + 1]u8 = undefined;
    raw[0] = 'e';
    for (0..combining_count) |index| {
        const start = 1 + index * combining.len;
        @memcpy(raw[start .. start + combining.len], combining);
    }
    raw[raw.len - 1] = 'x';

    var window = try displayWindowAlloc(std.testing.allocator, &raw, 0, 1);
    defer window.deinit(std.testing.allocator);
    try std.testing.expect(window.storage.len <= 1 * 4 + 8);
    try std.testing.expectEqualStrings("", window.text());
}

test "repository manifest display window stays viewport bounded for maximum path" {
    const raw = try std.testing.allocator.alloc(u8, @import("repository/path.zig").max_bytes);
    defer std.testing.allocator.free(raw);
    @memset(raw, 0x01);
    var window = try displayWindowAlloc(std.testing.allocator, raw, 100, 20);
    defer window.deinit(std.testing.allocator);
    try std.testing.expect(window.storage.len <= 20 * 4 + 8);
    try std.testing.expect(window.text().len <= 20 * 4);
    try std.testing.expect(chasen.text.displayWidth(window.text()) <= 20);
}

test "repository manifest escaped width shares display escaping semantics" {
    const cases = [_][]const u8{
        "src/main.zig",
        "literal\\path",
        "日本語\xff",
        "e\u{301}x",
        "👩‍🚀x",
        "前\x7f\u{0080}後",
    };
    for (cases) |raw| {
        var window = try displayWindowAlloc(std.testing.allocator, raw, 0, 128);
        defer window.deinit(std.testing.allocator);
        try std.testing.expectEqual(
            chasen.text.displayWidth(window.text()),
            escapedDisplayWidth(raw),
        );
        try std.testing.expectEqual(
            chasen.text.displayWidth(window.text()),
            displayWindowWidth(raw, 0, 128),
        );
    }
}

test "repository manifest display window width follows atomic viewport units" {
    try std.testing.expectEqual(@as(usize, 0), displayWindowWidth("👩‍🚀x", 0, 1));
    try std.testing.expectEqual(@as(usize, 2), displayWindowWidth("👩‍🚀x", 0, 2));
    try std.testing.expectEqual(@as(usize, 1), displayWindowWidth("e\u{301}x", 0, 1));
    try std.testing.expectEqual(@as(usize, 1), displayWindowWidth("e\u{301}x", 1, 1));

    const combining = "\u{301}";
    const combining_count = 32;
    var overlong: [1 + combining.len * combining_count]u8 = undefined;
    overlong[0] = 'e';
    for (0..combining_count) |index| {
        const start = 1 + index * combining.len;
        @memcpy(overlong[start .. start + combining.len], combining);
    }
    try std.testing.expectEqual(@as(usize, 1), escapedDisplayWidth(&overlong));
    try std.testing.expectEqual(@as(usize, 0), displayWindowWidth(&overlong, 0, 1));
}
