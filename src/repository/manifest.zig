const std = @import("std");
const content_fingerprint = @import("../content_fingerprint.zig");
const repository_path = @import("path.zig");

pub const max_bytes: usize = 16 * 1024 * 1024;
pub const max_paths: usize = 200_000;
pub const max_path_bytes: usize = repository_path.max_bytes;

pub const ParseError = error{
    OutOfMemory,
    ManifestTooLarge,
    TooManyPaths,
    PathTooLong,
    MissingTerminator,
    EmptyPath,
    DuplicatePath,
    AbsolutePath,
    InvalidComponent,
};

/// Owns the exact NUL-delimited output of `git ls-files` and a sorted table of
/// slices into it. Path identity stays byte-exact; display escaping is a
/// separate, injective projection and must never be used to open a file.
pub const Document = struct {
    bytes: []u8,
    paths: []const []const u8,
    fingerprint: content_fingerprint.Fingerprint,

    pub fn deinit(self: *Document, allocator: std.mem.Allocator) void {
        allocator.free(self.paths);
        allocator.free(self.bytes);
        self.* = undefined;
    }
};

/// Parses an owned backend buffer. On failure this function consumes and
/// releases `bytes`, making task-result cleanup single-owner on every path.
pub fn parseOwned(allocator: std.mem.Allocator, bytes: []u8) ParseError!Document {
    errdefer allocator.free(bytes);
    if (bytes.len > max_bytes) return error.ManifestTooLarge;
    if (bytes.len > 0 and bytes[bytes.len - 1] != 0) return error.MissingTerminator;

    var path_count: usize = 0;
    var start: usize = 0;
    while (start < bytes.len) {
        const end = std.mem.indexOfScalarPos(u8, bytes, start, 0) orelse return error.MissingTerminator;
        try repository_path.validate(bytes[start..end]);
        path_count += 1;
        if (path_count > max_paths) return error.TooManyPaths;
        start = end + 1;
    }

    const paths = try allocator.alloc([]const u8, path_count);
    errdefer allocator.free(paths);
    start = 0;
    var index: usize = 0;
    while (start < bytes.len) : (index += 1) {
        const end = std.mem.indexOfScalarPos(u8, bytes, start, 0).?;
        paths[index] = bytes[start..end];
        start = end + 1;
    }
    std.mem.sort([]const u8, paths, {}, repositoryPathLessThan);
    if (paths.len > 1) {
        for (paths[1..], paths[0 .. paths.len - 1]) |current, previous| {
            if (std.mem.eql(u8, current, previous)) return error.DuplicatePath;
        }
    }

    return .{
        .bytes = bytes,
        .paths = paths,
        .fingerprint = content_fingerprint.Fingerprint.init(bytes),
    };
}

/// Orders each directory level as directories first, then files, with bytewise
/// ordering inside each group. This is not plain full-path byte ordering:
/// `src/a` intentionally precedes a root file named `README`.
fn repositoryPathLessThan(_: void, left: []const u8, right: []const u8) bool {
    var left_start: usize = 0;
    var right_start: usize = 0;
    while (true) {
        const left_end = std.mem.indexOfScalarPos(u8, left, left_start, '/') orelse left.len;
        const right_end = std.mem.indexOfScalarPos(u8, right, right_start, '/') orelse right.len;
        const left_is_directory = left_end < left.len;
        const right_is_directory = right_end < right.len;
        if (left_is_directory != right_is_directory) return left_is_directory;

        switch (std.mem.order(u8, left[left_start..left_end], right[right_start..right_end])) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        if (!left_is_directory) return false;
        left_start = left_end + 1;
        right_start = right_end + 1;
    }
}

test "repository manifest parses and sorts NUL paths" {
    const bytes = try std.testing.allocator.dupe(u8, "src/main.zig\x00README.md\x00");
    var document = try parseOwned(std.testing.allocator, bytes);
    defer document.deinit(std.testing.allocator);

    try std.testing.expectEqual(@as(usize, 2), document.paths.len);
    try std.testing.expectEqualStrings("src/main.zig", document.paths[0]);
    try std.testing.expectEqualStrings("README.md", document.paths[1]);
}

test "repository manifest rejects malformed and unsafe paths" {
    const cases = [_]struct { bytes: []const u8, expected: ParseError }{
        .{ .bytes = "missing", .expected = error.MissingTerminator },
        .{ .bytes = "\x00", .expected = error.EmptyPath },
        .{ .bytes = "/absolute\x00", .expected = error.AbsolutePath },
        .{ .bytes = "a/../b\x00", .expected = error.InvalidComponent },
        .{ .bytes = ".git/config\x00", .expected = error.InvalidComponent },
        .{ .bytes = "same\x00same\x00", .expected = error.DuplicatePath },
    };
    for (cases) |case| {
        const owned = try std.testing.allocator.dupe(u8, case.bytes);
        try std.testing.expectError(case.expected, parseOwned(std.testing.allocator, owned));
    }
}

test "repository manifest empty output is valid" {
    const bytes = try std.testing.allocator.alloc(u8, 0);
    var document = try parseOwned(std.testing.allocator, bytes);
    defer document.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), document.paths.len);
}

test "repository manifest enforces byte path and record limits before materialization" {
    const oversized = try std.testing.allocator.alloc(u8, max_bytes + 1);
    try std.testing.expectError(error.ManifestTooLarge, parseOwned(std.testing.allocator, oversized));

    const long_path = try std.testing.allocator.alloc(u8, max_path_bytes + 2);
    @memset(long_path, 'a');
    long_path[long_path.len - 1] = 0;
    try std.testing.expectError(error.PathTooLong, parseOwned(std.testing.allocator, long_path));

    const too_many = try std.testing.allocator.alloc(u8, (max_paths + 1) * 2);
    for (0..max_paths + 1) |index| {
        too_many[index * 2] = 'a';
        too_many[index * 2 + 1] = 0;
    }
    try std.testing.expectError(error.TooManyPaths, parseOwned(std.testing.allocator, too_many));
}
