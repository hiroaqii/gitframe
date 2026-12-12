//! Display-only repository context for the shell page bar.
//!
//! Page owners admit accepted snapshots into these borrowed values. The shell
//! may format and draw them, but no operation target or repository authority
//! crosses this boundary.

const std = @import("std");
const chasen = @import("chasen");
const meta_text = @import("../metadata.zig");

pub const Freshness = enum {
    fresh,
    refreshing,
    stale,
};

pub const Upstream = union(enum) {
    ahead: u32,
    no_upstream,
};

/// All name fields in Presentation borrow raw bytes. Only the formatter escapes them.
pub const BranchHeadContext = struct {
    display_name: []const u8,
    upstream: Upstream,
    freshness: Freshness,
};

/// Only a named branch can carry upstream state. Detached and unknown HEADs
/// therefore cannot be combined with an ahead count or no-upstream label.
pub const HeadContext = union(enum) {
    branch: BranchHeadContext,
    detached: Freshness,
    unknown: Freshness,
};

pub const ComparisonContext = struct {
    base_display_name: []const u8,
    head_display_name: []const u8,
    freshness: Freshness,
};

pub const Terminal = struct {
    kind: Kind,
    state: State,

    pub const Kind = enum { head, comparison };
    pub const State = enum { loading, unavailable };
};

pub const Presentation = union(enum) {
    head: HeadContext,
    comparison: ComparisonContext,
    terminal: Terminal,

    pub fn tone(self: Presentation) Tone {
        return switch (self) {
            .head, .comparison => .fact,
            .terminal => .terminal,
        };
    }
};

pub const Tone = enum { fact, terminal };

/// Format one already-admitted presentation into at most `available_width`
/// cells. `null` means the complete semantic unit cannot be shown safely.
pub fn formatAlloc(
    allocator: std.mem.Allocator,
    presentation: Presentation,
    available_width: u16,
) std.mem.Allocator.Error!?[]u8 {
    return switch (presentation) {
        .head => |head| formatHead(allocator, head, available_width),
        .comparison => |comparison| formatComparison(allocator, comparison, available_width),
        .terminal => |terminal| formatTerminal(allocator, terminal, available_width),
    };
}

fn formatHead(
    allocator: std.mem.Allocator,
    head: HeadContext,
    available_width: u16,
) std.mem.Allocator.Error!?[]u8 {
    const prefix = "HEAD ";
    const prefix_width = chasen.text.displayWidth(prefix);
    if (available_width < prefix_width) return null;

    return switch (head) {
        .branch => |branch| blk: {
            const name = meta_text.measure(branch.display_name);
            const name_width = name.columns;
            if (name_width == 0) break :blk null;

            var owned_upstream: ?[]u8 = null;
            defer if (owned_upstream) |text| allocator.free(text);
            const upstream: []const u8 = switch (branch.upstream) {
                .ahead => |ahead| value: {
                    owned_upstream = try std.fmt.allocPrint(allocator, " ↑{d}", .{ahead});
                    break :value owned_upstream.?;
                },
                .no_upstream => " no upstream",
            };
            const freshness = freshnessSuffix(branch.freshness);
            const suffix_width = @as(u32, chasen.text.displayWidth(upstream)) +
                chasen.text.displayWidth(freshness);
            const fixed_width = @as(u32, prefix_width) + suffix_width;
            if (fixed_width > available_width) break :blk null;

            const name_available: u16 = @intCast(@as(u32, available_width) - fixed_width);
            const required_name_width: u16 = @intCast(@min(name_width, 5));
            if (name_available < required_name_width) break :blk null;
            const display_name = try branchNameAlloc(
                allocator,
                branch.display_name,
                name,
                name_available,
            ) orelse break :blk null;
            defer allocator.free(display_name);
            break :blk try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}", .{
                prefix,
                display_name,
                upstream,
                freshness,
            });
        },
        .detached => |freshness| formatHeadLiteral(
            allocator,
            prefix,
            "detached",
            freshness,
            available_width,
        ),
        .unknown => |freshness| formatHeadLiteral(
            allocator,
            prefix,
            "unknown branch",
            freshness,
            available_width,
        ),
    };
}

fn formatHeadLiteral(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    value: []const u8,
    freshness: Freshness,
    available_width: u16,
) std.mem.Allocator.Error!?[]u8 {
    const suffix = freshnessSuffix(freshness);
    const required = @as(u32, chasen.text.displayWidth(prefix)) +
        chasen.text.displayWidth(value) +
        chasen.text.displayWidth(suffix);
    if (required > available_width) return null;
    return try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, value, suffix });
}

fn formatComparison(
    allocator: std.mem.Allocator,
    comparison: ComparisonContext,
    available_width: u16,
) std.mem.Allocator.Error!?[]u8 {
    const prefix = "BASE ";
    const separator = "  …  HEAD ";
    const freshness = freshnessSuffix(comparison.freshness);
    const base_name = meta_text.measure(comparison.base_display_name);
    const head_name = meta_text.measure(comparison.head_display_name);
    const base_width = base_name.columns;
    const head_width = head_name.columns;
    if (base_width == 0 or head_width == 0) return null;

    const fixed_width = @as(u32, chasen.text.displayWidth(prefix)) +
        chasen.text.displayWidth(separator) +
        chasen.text.displayWidth(freshness);
    if (fixed_width > available_width) return null;
    const names_available: u16 = @intCast(@as(u32, available_width) - fixed_width);

    const base_min = endpointMinimumWidth(base_name);
    const head_min = endpointMinimumWidth(head_name);
    if (@as(u32, base_min) + head_min > names_available) return null;

    var base_budget = base_min;
    var head_budget = head_min;
    var extra = names_available - base_min - head_min;
    while (extra > 0) : (extra -= 1) {
        const base_remaining = base_width -| base_budget;
        const head_remaining = head_width -| head_budget;
        if (base_remaining == 0 and head_remaining == 0) break;
        if (base_remaining >= head_remaining and base_remaining > 0) {
            base_budget += 1;
        } else {
            head_budget += 1;
        }
    }

    const base = try middleElideAlloc(
        allocator,
        comparison.base_display_name,
        base_name,
        base_budget,
    ) orelse return null;
    defer allocator.free(base);
    const head = try middleElideAlloc(
        allocator,
        comparison.head_display_name,
        head_name,
        head_budget,
    ) orelse return null;
    defer allocator.free(head);
    return try std.fmt.allocPrint(allocator, "{s}{s}{s}{s}{s}", .{
        prefix,
        base,
        separator,
        head,
        freshness,
    });
}

fn formatTerminal(
    allocator: std.mem.Allocator,
    terminal: Terminal,
    available_width: u16,
) std.mem.Allocator.Error!?[]u8 {
    const text: []const u8 = switch (terminal.kind) {
        .head => switch (terminal.state) {
            .loading => "HEAD loading",
            .unavailable => "HEAD unavailable",
        },
        .comparison => switch (terminal.state) {
            .loading => "Comparison loading",
            .unavailable => "Comparison unavailable",
        },
    };
    if (chasen.text.displayWidth(text) > available_width) return null;
    return try allocator.dupe(u8, text);
}

fn freshnessSuffix(freshness: Freshness) []const u8 {
    return switch (freshness) {
        .fresh => "",
        .refreshing => " loading",
        .stale => " stale",
    };
}

fn endpointMinimumWidth(name: meta_text.Measure) u16 {
    const edges = name.first +| 1 +| name.last;
    return @intCast(@min(name.columns, @max(3, edges)));
}

fn branchNameAlloc(
    allocator: std.mem.Allocator,
    name: []const u8,
    size: meta_text.Measure,
    available_width: u16,
) std.mem.Allocator.Error!?[]u8 {
    if (size.columns > available_width) {
        if (std.mem.indexOfScalar(u8, name, '/')) |slash| {
            const prefix = meta_text.escapedDisplayWidth(name[0 .. slash + 1]);
            if (size.last > 0 and prefix +| 1 +| size.last <= available_width) {
                return elideAlloc(allocator, name, size, @intCast(prefix), available_width);
            }
        }
    }
    return middleElideAlloc(allocator, name, size, available_width);
}

fn middleElideAlloc(
    allocator: std.mem.Allocator,
    raw: []const u8,
    size: meta_text.Measure,
    available_width: u16,
) std.mem.Allocator.Error!?[]u8 {
    if (size.columns <= available_width) {
        return (try meta_text.escapedAlloc(allocator, raw)) orelse try allocator.dupe(u8, raw);
    }
    if (size.first == 0 or size.last == 0) return null;
    if (@as(u32, size.first) + 1 + size.last > available_width) return null;

    const left = std.math.clamp(available_width / 2, size.first, available_width - 1 - size.last);
    return elideAlloc(allocator, raw, size, left, available_width);
}

fn elideAlloc(
    allocator: std.mem.Allocator,
    raw: []const u8,
    size: meta_text.Measure,
    left: u16,
    available_width: u16,
) std.mem.Allocator.Error!?[]u8 {
    const right = available_width - 1 - left;
    const prefix = try meta_text.Clip.window(raw, 0, left).alloc(allocator);
    defer allocator.free(prefix);
    const suffix = try meta_text.Clip.window(raw, size.columns - right, right).alloc(allocator);
    defer allocator.free(suffix);
    if (prefix.len == 0 or suffix.len == 0) return null;
    return try std.fmt.allocPrint(allocator, "{s}…{s}", .{ prefix, suffix });
}

test "page header elides raw endpoint names at escape boundaries" {
    const input: Presentation = .{ .comparison = .{
        .base_display_name = "\xfflonglongA",
        .head_display_name = "b12345678\u{85}",
        .freshness = .fresh,
    } };
    const expected = "BASE \\xFF…A  …  HEAD b…\\xC2\\x85";
    const width = chasen.text.displayWidth(expected);
    const result = (try formatAlloc(std.testing.allocator, input, width)).?;
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings(expected, result);
    try std.testing.expect(try formatAlloc(std.testing.allocator, input, width - 1) == null);
}

test "page header formats HEAD branch variants and whole suffixes" {
    const ahead = (try formatAlloc(std.testing.allocator, .{ .head = .{ .branch = .{
        .display_name = "feature/review-surface",
        .upstream = .{ .ahead = 2 },
        .freshness = .fresh,
    } } }, 80)).?;
    defer std.testing.allocator.free(ahead);
    try std.testing.expectEqualStrings("HEAD feature/review-surface ↑2", ahead);

    const no_upstream = (try formatAlloc(std.testing.allocator, .{ .head = .{ .branch = .{
        .display_name = "main",
        .upstream = .no_upstream,
        .freshness = .stale,
    } } }, 80)).?;
    defer std.testing.allocator.free(no_upstream);
    try std.testing.expectEqualStrings("HEAD main no upstream stale", no_upstream);
}

test "page header branch uses exact five-cell clipped minimum" {
    const presentation: Presentation = .{ .head = .{ .branch = .{
        .display_name = "abcdefghij",
        .upstream = .{ .ahead = 0 },
        .freshness = .refreshing,
    } } };
    const suffix_width = chasen.text.displayWidth("HEAD  ↑0 loading");
    try std.testing.expect((try formatAlloc(std.testing.allocator, presentation, suffix_width + 4)) == null);
    const text = (try formatAlloc(std.testing.allocator, presentation, suffix_width + 5)).?;
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("HEAD ab…ij ↑0 loading", text);

    const short: Presentation = .{ .head = .{ .branch = .{
        .display_name = "main",
        .upstream = .no_upstream,
        .freshness = .fresh,
    } } };
    try std.testing.expect((try formatAlloc(std.testing.allocator, short, 20)) == null);
    const short_text = (try formatAlloc(std.testing.allocator, short, 21)).?;
    defer std.testing.allocator.free(short_text);
    try std.testing.expectEqualStrings("HEAD main no upstream", short_text);
}

test "page header preserves slash tail and Unicode grapheme boundaries" {
    const presentation: Presentation = .{ .head = .{ .branch = .{
        .display_name = "feature/日本e\u{301}ticket",
        .upstream = .{ .ahead = 3 },
        .freshness = .fresh,
    } } };
    const text = (try formatAlloc(std.testing.allocator, presentation, 21)).?;
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.unicode.utf8ValidateSlice(text));
    try std.testing.expect(std.mem.startsWith(u8, text, "HEAD feature/…"));
    try std.testing.expect(std.mem.endsWith(u8, text, " ↑3"));

    const wide_edges: Presentation = .{ .head = .{ .branch = .{
        .display_name = "日abcdef本",
        .upstream = .{ .ahead = 0 },
        .freshness = .fresh,
    } } };
    const exact = (try formatAlloc(std.testing.allocator, wide_edges, 13)).?;
    defer std.testing.allocator.free(exact);
    try std.testing.expectEqualStrings("HEAD 日…本 ↑0", exact);

    const combining_edges: Presentation = .{ .head = .{ .branch = .{
        .display_name = "e\u{301}abcdefx\u{301}",
        .upstream = .{ .ahead = 0 },
        .freshness = .fresh,
    } } };
    const combining = (try formatAlloc(std.testing.allocator, combining_edges, 13)).?;
    defer std.testing.allocator.free(combining);
    try std.testing.expectEqualStrings("HEAD e\u{301}a…fx\u{301} ↑0", combining);
}

test "page header admits detached and unknown only at whole literal boundaries" {
    const detached: Presentation = .{ .head = .{ .detached = .fresh } };
    try std.testing.expect((try formatAlloc(std.testing.allocator, detached, 12)) == null);
    const detached_text = (try formatAlloc(std.testing.allocator, detached, 13)).?;
    defer std.testing.allocator.free(detached_text);
    try std.testing.expectEqualStrings("HEAD detached", detached_text);

    const unknown: Presentation = .{ .head = .{ .unknown = .fresh } };
    try std.testing.expect((try formatAlloc(std.testing.allocator, unknown, 18)) == null);
    const unknown_text = (try formatAlloc(std.testing.allocator, unknown, 19)).?;
    defer std.testing.allocator.free(unknown_text);
    try std.testing.expectEqualStrings("HEAD unknown branch", unknown_text);
}

test "page header terminals require their complete wording" {
    const Case = struct {
        terminal: Terminal,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .terminal = .{ .kind = .head, .state = .loading }, .expected = "HEAD loading" },
        .{ .terminal = .{ .kind = .head, .state = .unavailable }, .expected = "HEAD unavailable" },
        .{ .terminal = .{ .kind = .comparison, .state = .loading }, .expected = "Comparison loading" },
        .{ .terminal = .{ .kind = .comparison, .state = .unavailable }, .expected = "Comparison unavailable" },
    };
    for (cases) |case| {
        const presentation: Presentation = .{ .terminal = case.terminal };
        const width = chasen.text.displayWidth(case.expected);
        try std.testing.expect((try formatAlloc(std.testing.allocator, presentation, width - 1)) == null);
        const text = (try formatAlloc(std.testing.allocator, presentation, width)).?;
        defer std.testing.allocator.free(text);
        try std.testing.expectEqualStrings(case.expected, text);
    }
}

test "page header comparison keeps both endpoints or omits the whole pair" {
    const presentation: Presentation = .{ .comparison = .{
        .base_display_name = "origin/very-long-main",
        .head_display_name = "feature/very-long-topic",
        .freshness = .fresh,
    } };
    try std.testing.expect((try formatAlloc(std.testing.allocator, presentation, 20)) == null);
    const minimum = (try formatAlloc(std.testing.allocator, presentation, 21)).?;
    defer std.testing.allocator.free(minimum);
    try std.testing.expect(std.mem.indexOf(u8, minimum, "  …  HEAD ") != null);
    const text = (try formatAlloc(std.testing.allocator, presentation, 28)).?;
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.startsWith(u8, text, "BASE "));
    try std.testing.expect(std.mem.indexOf(u8, text, "  …  HEAD ") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "…") != null);
    try std.testing.expect(chasen.text.displayWidth(text) <= 28);

    const short_wide: Presentation = .{ .comparison = .{
        .base_display_name = "日本",
        .head_display_name = "日本",
        .freshness = .fresh,
    } };
    try std.testing.expect((try formatAlloc(std.testing.allocator, short_wide, 22)) == null);
    const short_wide_exact = (try formatAlloc(std.testing.allocator, short_wide, 23)).?;
    defer std.testing.allocator.free(short_wide_exact);
    try std.testing.expectEqualStrings("BASE 日本  …  HEAD 日本", short_wide_exact);
}

test "page header comparison treats display names as opaque and has no upstream suffix" {
    const presentation: Presentation = .{ .comparison = .{
        .base_display_name = "tag:v1.2.3",
        .head_display_name = "HEAD@0123456",
        .freshness = .refreshing,
    } };
    const text = (try formatAlloc(std.testing.allocator, presentation, 80)).?;
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("BASE tag:v1.2.3  …  HEAD HEAD@0123456 loading", text);
    try std.testing.expect(std.mem.indexOf(u8, text, "↑") == null);
}

test "page header formatter releases partial allocations on failure" {
    const presentation: Presentation = .{ .head = .{ .branch = .{
        .display_name = "feature/very-long-topic",
        .upstream = .{ .ahead = 123 },
        .freshness = .stale,
    } } };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn format(allocator: std.mem.Allocator, value: Presentation) !void {
            const result = try formatAlloc(allocator, value, 24);
            if (result) |text| allocator.free(text);
        }
    }.format, .{presentation});
}
