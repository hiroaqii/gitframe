//! Shared shell and page rendering primitives.

const std = @import("std");
const chasen = @import("chasen");
const metadata = @import("../metadata.zig");

/// Measure indentation and fold chrome separately from the raw name.
/// All temporary strings belong to the frame.
pub fn treeItemTextAlloc(
    arena: std.mem.Allocator,
    logical_indent: usize,
    marker: []const u8,
    name: []const u8,
    horizontal_scroll: usize,
    width: u16,
    overflow: enum { clip, ellipsis },
) ![]const u8 {
    if (width == 0) return "";
    const available: usize = width;
    const marker_width = chasen.text.displayWidth(marker);
    var skip = horizontal_scroll;
    var indent_columns: usize = 0;
    var visible_marker: []const u8 = marker;
    if (skip < logical_indent) {
        indent_columns = @min(logical_indent - skip, available);
        skip = 0;
    } else {
        skip -= logical_indent;
        if (skip >= marker_width) {
            skip -= marker_width;
            visible_marker = "";
        } else if (skip > 0) {
            // Do not expose a partial disclosure glyph.
            skip = 0;
            visible_marker = "";
        }
    }
    const remaining = available - indent_columns;
    const marker_width_left = chasen.text.displayWidth(visible_marker);
    const prefix_hides_name = marker_width_left > remaining or
        (marker_width_left == remaining and name.len > 0);
    const visible_name: []const u8 = if (overflow == .ellipsis and prefix_hides_name) label: {
        // Reserve the ellipsis first. A disclosure glyph takes priority
        // over its trailing space when exactly two columns remain.
        indent_columns = @min(indent_columns, available - 1);
        const fold = std.mem.trimEnd(u8, visible_marker, " ");
        visible_marker = if (chasen.text.displayWidth(fold) < remaining) fold else "";
        break :label "…";
    } else body: {
        if (marker_width_left > remaining) visible_marker = "";
        const prefix = indent_columns + chasen.text.displayWidth(visible_marker);
        std.debug.assert(prefix <= available);
        const name_width: u16 = @intCast(available - prefix);
        const clip = switch (overflow) {
            .clip => metadata.Clip.window(name, skip, name_width),
            .ellipsis => metadata.Clip.head(name, skip, name_width),
        };
        break :body try clip.alloc(arena);
    };
    if (indent_columns == 0 and visible_marker.len == 0) return visible_name;
    const indent = try arena.alloc(u8, indent_columns);
    @memset(indent, ' ');
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ indent, visible_marker, visible_name });
}

test "metadata display marks only genuinely clipped tree items" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const inside = try treeItemTextAlloc(allocator, 0, "", "\u{85}abcdefghijklm", 4, 14, .ellipsis);
    try std.testing.expectEqualStrings("abcdefghijklm", inside);
    const deep = try treeItemTextAlloc(allocator, 14, "", "a", 0, 14, .ellipsis);
    try std.testing.expectEqualStrings("             …", deep);
    const folder = try treeItemTextAlloc(allocator, 12, "▾ ", "a", 0, 14, .ellipsis);
    try std.testing.expectEqualStrings("            ▾…", folder);
}

pub fn fileSearchHint(width: u16) []const u8 {
    const short = "Enter: open  Esc: cancel";
    const full = short ++ "  Shift+Left/Right: scroll";
    return if (width >= full.len) full else short;
}

pub fn scrollCells(scroll: usize) u16 {
    return @intCast(@min(scroll, std.math.maxInt(u16)));
}

pub fn inputVisibleStart(text: []const u8, cursor: usize, width: u16) usize {
    const clamped_cursor = @min(cursor, text.len);
    if (width == 0 or text.len == 0) return clamped_cursor;
    const prefix = text[0..clamped_cursor];
    const max_width_before_cursor = width - 1;
    // Count each grapheme once, then drop the prefix in a second forward pass.
    // Keep the total wider than surface coordinates; displayWidth saturates u16.
    var remaining_width: usize = 0;
    var iter = chasen.text.graphemeIterator(prefix);
    while (iter.next()) |grapheme| remaining_width += chasen.text.displayWidth(grapheme.bytes(prefix));
    if (remaining_width <= max_width_before_cursor) return 0;
    iter = chasen.text.graphemeIterator(prefix);
    while (iter.next()) |grapheme| {
        remaining_width -= chasen.text.displayWidth(grapheme.bytes(prefix));
        if (remaining_width <= max_width_before_cursor) return grapheme.start + grapheme.len;
    }
    return clamped_cursor;
}

pub fn showInputCursor(surface: *chasen.Surface, col: u16, row: u16, text: []const u8, cursor: usize) void {
    const size = surface.size();
    if (col >= size.width or row >= size.height) return;
    const width = size.width - col;
    const clamped_cursor = @min(cursor, text.len);
    const visible_start = inputVisibleStart(text, clamped_cursor, width);
    const text_width = chasen.text.displayWidth(text[visible_start..clamped_cursor]);
    surface.showCursor(.{ .col = @min(size.width - 1, col +| text_width), .row = row });
}

test "input visibility keeps the cursor inside the viewport" {
    try std.testing.expectEqual(@as(usize, 2), inputVisibleStart("abcdef", 6, 5));
    try std.testing.expectEqual(@as(usize, 0), inputVisibleStart("abc", 2, 5));
    try std.testing.expectEqual(@as(usize, 3), inputVisibleStart("あいう", 9, 5));
    try std.testing.expectEqual(@as(usize, 3), inputVisibleStart("e\u{301}xy", 5, 3));
    try std.testing.expectEqual(@as(usize, 11), inputVisibleStart("👩‍💻x", 12, 2));
    try std.testing.expectEqual(@as(usize, 3), inputVisibleStart("abc", 3, 0));
    try std.testing.expectEqual(@as(usize, 3), inputVisibleStart("abc", 99, 1));
    // Retain chasen's TAB/combining width policy at every codepoint cursor.
    const mixed = "a\tあe\u{301}z";
    var cursor: usize = 0;
    while (cursor <= mixed.len) : (cursor += 1) {
        if (cursor < mixed.len and (mixed[cursor] & 0xc0) == 0x80) continue;
        for (1..8) |width| {
            const visible = inputVisibleStart(mixed, cursor, @intCast(width));
            try std.testing.expect(chasen.text.displayWidth(mixed[visible..cursor]) < width);
            var boundaries = chasen.text.graphemeIterator(mixed[0..cursor]);
            while (boundaries.next()) |grapheme| {
                if (grapheme.start >= visible) break;
                try std.testing.expect(chasen.text.displayWidth(mixed[grapheme.start..cursor]) >= width);
            }
        }
    }
    const long = @as([64 * 1024]u8, @splat('x'));
    try std.testing.expectEqual(long.len - 79, inputVisibleStart(&long, long.len, 80));
    try std.testing.expectEqual(@as(usize, 2), inputVisibleStart(&long, long.len, std.math.maxInt(u16)));
}

test "scroll conversion saturates to terminal cell width" {
    try std.testing.expectEqual(std.math.maxInt(u16), scrollCells(std.math.maxInt(usize)));
}
