//! Horizontal inspection of the focused picker item. Keep only a cell offset,
//! never a borrowed path, rendered label, or second selection.
const std = @import("std");
const chasen = @import("chasen");
const metadata = @import("../metadata.zig");
const Horizontal = @import("direction.zig").Horizontal;

pub fn keyDirection(key: chasen.Key) ?Horizontal {
    if (key.matches(chasen.Key.left, .{ .shift = true })) return .left;
    if (key.matches(chasen.Key.right, .{ .shift = true })) return .right;
    return null;
}

pub fn modalWidth(content_width: u16, dialog_width: u16) u16 {
    const rect = chasen.ui.Modal.contentRectFor(.{
        .col = 0,
        .row = 0,
        .width = @min(content_width, dialog_width),
        .height = 0,
    }, .all(1));
    return rect.width;
}

pub const Scroll = struct {
    /// Null preserves the initial label. Zero explicitly inspects the start,
    /// including when a short path entirely fits the selected row.
    offset: ?usize = null,

    pub fn move(
        self: *Scroll,
        raw: []const u8,
        width: u16,
        direction: Horizontal,
        initial: enum { head, tail, label },
    ) void {
        if (width == 0) return;
        if (self.offset == null and initial == .label) {
            self.offset = 0;
            return;
        }

        const total = metadata.escapedDisplayWidth(raw);
        if (self.offset == null and initial == .tail) {
            // First reveal the cells hidden by the leading …/ marker.
            self.offset = total -| width;
            if (direction == .right) return;
        }

        const viewport = self.range(total, width);
        const step = stride(width);
        const current = viewport.clampedOffset();
        // The initial tail or a resize can leave us between steps.
        const aligned = current - current % step;
        self.offset = switch (direction) {
            .left => if (current == aligned) current -| step else aligned,
            .right => @min(viewport.maxOffset(), aligned +| step),
        };
    }

    pub fn clip(self: Scroll, raw: []const u8, width: u16) metadata.Clip {
        std.debug.assert(self.offset != null);
        const skip = self.range(metadata.escapedDisplayWidth(raw), width).clampedOffset();
        return metadata.Clip.inspected(raw, skip, width);
    }

    // Even with a trailing ellipsis, overlapping windows must cover a
    // complete escape, including the longest one (a two-byte C1).
    fn stride(width: u16) usize {
        return std.math.clamp(width -| metadata.max_escape_cells, 1, 16);
    }

    fn range(self: Scroll, total: usize, width: u16) chasen.ui.Viewport {
        // Keep the last step full-sized. Clamping both tails flush right
        // can make two runs of repeated letters look identical at every step.
        const step = stride(width);
        const remainder = (total -| width) % step;
        const padding = if (remainder == 0) 0 else step - remainder;
        return .init(.{
            .total = total +| padding,
            .height = width,
            .offset = self.offset orelse 0,
        });
    }
};

test "identifier scroll reaches complete escaped units in both directions" {
    const allocator = std.testing.allocator;
    const raw = "abc\u{85}" ++ "abcdefghijklmnopq" ++ "\\x1B/\xff終";
    for ([_]u16{ 8, 9, 16, 32 }) |width| {
        var scroll: Scroll = .{};
        scroll.move(raw, width, .right, .tail);

        for ([_]Horizontal{ .left, .right }) |dir| {
            var saw_control = false;
            var saw_literal = false;
            for (0..64) |_| {
                const previous = scroll.offset;
                const clip = scroll.clip(raw, width);
                const text = try clip.alloc(allocator);
                defer allocator.free(text);
                try std.testing.expect(clip.width() <= width);
                saw_control = saw_control or std.mem.indexOf(u8, text, "\\xC2\\x85") != null;
                saw_literal = saw_literal or std.mem.indexOf(u8, text, "\\\\x1B") != null;
                scroll.move(raw, width, dir, .head);
                if (scroll.offset == previous) break;
            }
            try std.testing.expect(saw_control and saw_literal);
            if (dir == .left) try std.testing.expectEqual(0, scroll.offset.?);
        }

        const suffix = try scroll.clip(raw, width).alloc(allocator);
        defer allocator.free(suffix);
        try std.testing.expect(std.mem.endsWith(u8, suffix, "\\xFF終"));
        const resized = try scroll.clip(raw, 80).alloc(allocator);
        defer allocator.free(resized);
        try std.testing.expect(std.mem.startsWith(u8, resized, "abc\\xC2\\x85"));
        try std.testing.expect(std.mem.endsWith(u8, resized, "\\xFF終"));
    }
}

test "identifier scroll distinguishes runs that differ by a single cell" {
    const run: [89]u8 = @splat('a');
    const prefix = "feature/" ++ run;
    const names = [_][]const u8{ prefix ++ "-end", prefix ++ "a-end" };
    var widths: [2]u16 = undefined;
    for (names, &widths) |name, *width| {
        var scroll: Scroll = .{};
        for (0..3) |_| scroll.move(name, 73, .right, .head);
        const end = scroll.clip(name, 73);
        try std.testing.expect(!end.visible.clipped);
        width.* = end.width();
    }
    try std.testing.expectEqual(widths[0] + 1, widths[1]);
}

test "identifier scroll first reveals the cells hidden by the tail marker" {
    const run: [80]u8 = @splat('a');
    const path = "fXY" ++ run;
    var scroll: Scroll = .{};
    scroll.move(path, 82, .right, .tail);
    const text = try scroll.clip(path, 82).alloc(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(path[1..], text);
}

test "identifier inspection fits a dense branch name even with no horizontal overflow" {
    const allocator = std.testing.allocator;
    const emoji = "👩‍🚀";
    const group: [14][emoji.len]u8 = @splat(emoji.*);
    const part = std.mem.asBytes(&group);
    for ([_][]const u8{ part ++ "/" ++ part ++ "A", part ++ "/" ++ part ++ "B" }) |name| {
        try std.testing.expectEqual(58, metadata.escapedDisplayWidth(name));
        try std.testing.expect(metadata.Clip.head(name, 0, 73).visible.clipped);
        var scroll: Scroll = .{};
        scroll.move(name, 73, .right, .head);
        try std.testing.expectEqual(0, scroll.offset.?);
        const full = try scroll.clip(name, 73).alloc(allocator);
        defer allocator.free(full);
        try std.testing.expectEqualStrings(name, full);
    }
}
