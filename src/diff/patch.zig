const std = @import("std");
const diff_file = @import("file.zig");
const diff_parser = @import("parser.zig");

pub const HunkPatchError = error{
    NoPath,
    BinaryFile,
    InvalidHunk,
    UnsupportedFileState,
    OutOfMemory,
};

pub const Direction = enum { stage, unstage };

pub fn formatSingleHunkPatch(
    allocator: std.mem.Allocator,
    file: diff_parser.FileDiff,
    hunk_index: usize,
    direction: Direction,
) HunkPatchError![]u8 {
    try validateSupportedFile(file);
    if (hunk_index >= file.hunks.len) return error.InvalidHunk;
    if (!hunkIsComplete(file.hunks[hunk_index])) return error.InvalidHunk;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (file.header.len > 0) try appendLine(&out, allocator, file.header);
    for (file.metadata) |line| try appendLine(&out, allocator, line);
    try appendHunkHeader(&out, allocator, file.hunks[hunk_index], direction);
    for (file.hunks[hunk_index].lines) |line| try appendHunkLine(&out, allocator, line);

    return out.toOwnedSlice(allocator);
}

fn hunkIsComplete(hunk: diff_parser.Hunk) bool {
    var old_seen: u32 = 0;
    var new_seen: u32 = 0;
    for (hunk.lines) |line| {
        switch (line.kind) {
            .context => {
                old_seen += 1;
                new_seen += 1;
            },
            .removed => old_seen += 1,
            .added => new_seen += 1,
            .metadata => {},
        }
    }
    return old_seen == hunk.old_count and new_seen == hunk.new_count;
}

fn validateSupportedFile(file: diff_parser.FileDiff) HunkPatchError!void {
    if (diff_file.canonicalPathKey(file) == null) return error.NoPath;
    if (file.is_binary) return error.BinaryFile;
    if (diff_file.status(file) != .modified) return error.UnsupportedFileState;
    if (diff_file.hasModeChange(file)) return error.UnsupportedFileState;
    if (hasCopyMetadata(file)) return error.UnsupportedFileState;
}

fn hasCopyMetadata(file: diff_parser.FileDiff) bool {
    for (file.metadata) |line| {
        if (std.mem.startsWith(u8, line, "copy from ") or
            std.mem.startsWith(u8, line, "copy to "))
        {
            return true;
        }
    }
    return false;
}

fn appendHunkHeader(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    hunk: diff_parser.Hunk,
    direction: Direction,
) HunkPatchError!void {
    // Git starts its search at the result position. An isolated hunk has none
    // of the preceding edits, so anchor both ranges to the index. Empty ranges
    // name the preceding line, while nonempty ranges name their first line.
    const old_offset: u32 = @intFromBool(hunk.old_count != 0);
    const new_offset: u32 = @intFromBool(hunk.new_count != 0);
    const preceding = switch (direction) {
        .stage => std.math.sub(u32, hunk.old_start, old_offset),
        .unstage => std.math.sub(u32, hunk.new_start, new_offset),
    } catch return error.InvalidHunk;
    const old_start = std.math.add(u32, preceding, old_offset) catch return error.InvalidHunk;
    const new_start = std.math.add(u32, preceding, new_offset) catch return error.InvalidHunk;
    try out.print(allocator, "@@ -{d},{d} +{d},{d} @@", .{
        old_start, hunk.old_count, new_start, hunk.new_count,
    });
    if (hunk.section.len > 0) try out.append(allocator, ' ');
    try appendLine(out, allocator, hunk.section);
}

fn appendHunkLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, line: diff_parser.DiffLine) HunkPatchError!void {
    const prefix: ?u8 = switch (line.kind) {
        .context => ' ',
        .added => '+',
        .removed => '-',
        .metadata => null,
    };
    if (prefix) |byte| try out.append(allocator, byte);
    try appendLine(out, allocator, line.text);
}

fn appendLine(out: *std.ArrayList(u8), allocator: std.mem.Allocator, line: []const u8) HunkPatchError!void {
    try out.appendSlice(allocator, line);
    try out.append(allocator, '\n');
}

test "formatSingleHunkPatch reconstructs a modified hunk with newline terminators" {
    const text =
        \\diff --git a/src/app.zig b/src/app.zig
        \\index 1111111..2222222 100644
        \\--- a/src/app.zig
        \\+++ b/src/app.zig
        \\@@ -1,3 +1,3 @@ fn main
        \\ context
        \\-old
        \\+new
        \\@@ -10,1 +10,1 @@ second
        \\-later old
        \\+later new
        \\
    ;

    const document = try diff_parser.parse(std.testing.allocator, text);
    defer document.deinit(std.testing.allocator);

    const patch = try formatSingleHunkPatch(std.testing.allocator, document.files[0], 1, .stage);
    defer std.testing.allocator.free(patch);

    try std.testing.expectEqualStrings(
        "diff --git a/src/app.zig b/src/app.zig\n" ++
            "index 1111111..2222222 100644\n" ++
            "--- a/src/app.zig\n" ++
            "+++ b/src/app.zig\n" ++
            "@@ -10,1 +10,1 @@ second\n" ++
            "-later old\n" ++
            "+later new\n",
        patch,
    );
}

test "formatSingleHunkPatch preserves hunk metadata lines" {
    const text =
        \\diff --git a/src/app.zig b/src/app.zig
        \\index 1111111..2222222 100644
        \\--- a/src/app.zig
        \\+++ b/src/app.zig
        \\@@ -1,1 +1,1 @@
        \\-old
        \\\ No newline at end of file
        \\+new
        \\\ No newline at end of file
        \\
    ;

    const document = try diff_parser.parse(std.testing.allocator, text);
    defer document.deinit(std.testing.allocator);

    const patch = try formatSingleHunkPatch(std.testing.allocator, document.files[0], 0, .stage);
    defer std.testing.allocator.free(patch);

    try std.testing.expect(std.mem.endsWith(u8, patch, "\\ No newline at end of file\n"));
    try std.testing.expect(std.mem.indexOf(u8, patch, "-old\n\\ No newline at end of file\n+new\n") != null);
}

test "raw hunk bytes survive CRLF structure and marker-looking body" {
    // External transport CRLF is deliberately not guessed: body CR is content.
    const text = "diff --git a/a b/a\r\n--- a/a\r\n+++ b/a\r\n@@ -1,2 +1,2 @@\r\n" ++
        " keep\r\n--- old\r\r\n\\ No newline at end of file\r\n" ++
        "+++ new\r\r\n\\ No newline at end of file\r\n" ++
        "--- a/b\r\n+++ b/b\r\n@@ -1 +1 @@\r\n-old\n+new\n";
    const document = try diff_parser.parse(std.testing.allocator, text);
    defer document.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), document.files.len);
    try std.testing.expectEqualStrings("b", document.files[1].new_path.?);
    const patch = try formatSingleHunkPatch(std.testing.allocator, document.files[0], 0, .stage);
    defer std.testing.allocator.free(patch);
    try std.testing.expectEqualStrings(
        "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1,2 +1,2 @@\n" ++
            " keep\r\n--- old\r\r\n\\ No newline at end of file\n" ++
            "+++ new\r\r\n\\ No newline at end of file\n",
        patch,
    );
}

test "formatSingleHunkPatch rejects incomplete hunks accepted by parser" {
    const text =
        \\diff --git a/src/app.zig b/src/app.zig
        \\index 1111111..2222222 100644
        \\--- a/src/app.zig
        \\+++ b/src/app.zig
        \\@@ -1,2 +1,2 @@
        \\ line one
        \\-old
        \\
    ;

    const document = try diff_parser.parse(std.testing.allocator, text);
    defer document.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 1), document.files[0].hunks.len);
    try std.testing.expectError(
        error.InvalidHunk,
        formatSingleHunkPatch(std.testing.allocator, document.files[0], 0, .stage),
    );
}

test "formatSingleHunkPatch rejects unsupported files" {
    const modified = diff_parser.FileDiff{
        .header = "diff --git a/src/app.zig b/src/app.zig",
        .old_path = "src/app.zig",
        .new_path = "src/app.zig",
        .metadata = &.{ "old mode 100644", "new mode 100755" },
        .hunks = &.{},
    };
    try std.testing.expectError(
        error.UnsupportedFileState,
        formatSingleHunkPatch(std.testing.allocator, modified, 0, .stage),
    );

    const added = diff_parser.FileDiff{
        .header = "diff --git a/new.zig b/new.zig",
        .old_path = null,
        .new_path = "new.zig",
        .metadata = &.{ "new file mode 100644", "--- /dev/null", "+++ b/new.zig" },
        .hunks = &.{},
    };
    try std.testing.expectError(
        error.UnsupportedFileState,
        formatSingleHunkPatch(std.testing.allocator, added, 0, .stage),
    );

    const binary = diff_parser.FileDiff{
        .header = "diff --git a/img.png b/img.png",
        .old_path = "img.png",
        .new_path = "img.png",
        .metadata = &.{},
        .hunks = &.{},
        .is_binary = true,
    };
    try std.testing.expectError(
        error.BinaryFile,
        formatSingleHunkPatch(std.testing.allocator, binary, 0, .stage),
    );

    const copied = diff_parser.FileDiff{
        .header = "diff --git a/src/old.zig b/src/new.zig",
        .old_path = "src/old.zig",
        .new_path = "src/new.zig",
        .metadata = &.{ "similarity index 95%", "copy from src/old.zig", "copy to src/new.zig" },
        .hunks = &.{},
    };
    try std.testing.expectError(
        error.UnsupportedFileState,
        formatSingleHunkPatch(std.testing.allocator, copied, 0, .stage),
    );
}
