//! Mechanical execution boundary for local Git commands.
//!
//! Repository domains decide what to run and how to interpret the result.
//! This leaf only binds a borrowed directory descriptor to an owned,
//! repository-selector-free environment and translates runner failures.

const std = @import("std");
const process_runner = @import("../process/runner.zig");

/// Commands whose path operands are repository identities, not pathspec queries.
/// Keep `--` before the operands as well: it terminates command options.
pub const literal_pathspec_prefix = [_][]const u8{ "git", "--literal-pathspecs" };

pub const StopError = error{
    CanceledBeforeUpdate,
    CanceledDuringUpdate,
    TerminationUnconfirmed,
};

pub const Error = StopError || error{
    StreamTooLong,
    OutOfMemory,
    SpawnFailed,
};

/// Owned replacement environment for one logical local Git request.
///
/// Construction always copies an explicit snapshot. Removing the complete
/// `GIT_*` family prevents inherited selectors from competing with the
/// caller's directory descriptor.
pub const LocalGitEnvironment = struct {
    map: std.process.Environ.Map,

    pub fn initFromParent(
        allocator: std.mem.Allocator,
        parent: ?*const std.process.Environ.Map,
    ) Error!LocalGitEnvironment {
        var map = if (parent) |snapshot|
            snapshot.clone(allocator) catch return error.OutOfMemory
        else
            std.process.Environ.Map.init(allocator);
        errdefer map.deinit();
        removeGitSelectors(&map);
        return .{ .map = map };
    }

    pub fn borrow(self: *const LocalGitEnvironment) *const std.process.Environ.Map {
        return &self.map;
    }

    pub fn deinit(self: *LocalGitEnvironment) void {
        self.map.deinit();
        self.* = undefined;
    }
};

/// Borrowed authority for one synchronous repository command. Preflight reads
/// can be canceled without implying that the subsequent update was launched.
pub const DirectoryContext = struct {
    cwd: std.Io.Dir,
    environment: *const LocalGitEnvironment,
    cancellation: ?process_runner.CancellationView = null,
    updating: bool = false,

    pub fn forUpdate(self: DirectoryContext) DirectoryContext {
        std.debug.assert(!self.updating);
        var update = self;
        update.updating = true;
        return update;
    }
};

pub const CapturedOptions = struct {
    argv: []const []const u8,
    stdout_limit: std.Io.Limit,
    stderr_limit: std.Io.Limit,

    fn withoutInput(self: CapturedOptions) StdinOptions {
        return .{
            .argv = self.argv,
            .stdin = &.{},
            .stdout_limit = self.stdout_limit,
            .stderr_limit = self.stderr_limit,
        };
    }
};

pub const BoundedCaptureResult = process_runner.BoundedCaptureResult;

pub const StdinOptions = struct {
    argv: []const []const u8,
    stdin: []const u8,
    stdout_limit: std.Io.Limit,
    stderr_limit: std.Io.Limit,
};

pub fn runCaptured(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: DirectoryContext,
    options: CapturedOptions,
) Error!process_runner.Result {
    return runWithStdin(allocator, io, context, options.withoutInput());
}

pub fn runCapturedBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: DirectoryContext,
    options: CapturedOptions,
) std.mem.Allocator.Error!BoundedCaptureResult {
    return runWithStdinBounded(allocator, io, context, options.withoutInput());
}

pub fn runWithStdin(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: DirectoryContext,
    options: StdinOptions,
) Error!process_runner.Result {
    var result = try runWithStdinDetailed(allocator, io, context, options);
    return switch (result) {
        .ok => |value| value,
        .failed => |*failure| {
            defer failure.deinit(allocator);
            return fromRunnerError(failure.toError());
        },
    };
}

pub fn runWithStdinDetailed(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: DirectoryContext,
    options: StdinOptions,
) Error!process_runner.DetailedResult {
    const result = try execute(allocator, io, context, options);
    return switch (result) {
        .completed => |value| .{ .ok = value },
        .failed => |failure| .{ .failed = failure },
        .stdout_limit_exceeded, .stderr_limit_exceeded => error.StreamTooLong,
    };
}

/// Strict object readers own distinct overflow results and use the existing
/// runner failure path for non-overflow errors. They never launch updates.
pub fn runWithStdinBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: DirectoryContext,
    options: StdinOptions,
) std.mem.Allocator.Error!BoundedCaptureResult {
    std.debug.assert(!context.updating);
    return execute(allocator, io, context, options) catch |err| switch (err) {
        error.CanceledBeforeUpdate => .{ .failed = .{ .capture = error.Canceled } },
        error.CanceledDuringUpdate => unreachable,
        error.TerminationUnconfirmed => .{ .failed = .{ .wait = error.Unexpected } },
    };
}

fn execute(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: DirectoryContext,
    options: StdinOptions,
) StopError!BoundedCaptureResult {
    const result = process_runner.runLocal(allocator, io, .{
        .argv = options.argv,
        .cwd = .{ .dir = context.cwd },
        .environ_map = context.environment.borrow(),
        .stdin = options.stdin,
        .stdout_limit = options.stdout_limit,
        .stderr_limit = options.stderr_limit,
    }, context.cancellation);
    return switch (result) {
        .completed => |value| .{ .completed = value.ordinary },
        .stdin_failed => |failure| .{ .failed = .{ .stdin = .{
            .err = failure.err,
            .result = failure.result.ordinary,
        } } },
        .timed_out => unreachable, // Local Git has no deadline.
        .canceled => |phase| if (context.updating and phase == .started)
            error.CanceledDuringUpdate
        else
            error.CanceledBeforeUpdate,
        .failed => |failure| switch (failure) {
            .empty_argv => .{ .failed = .empty_argv },
            .spawn => |err| .{ .failed = .{ .spawn = err } },
            .stdin_start, .control_start => |err| .{ .failed = .{ .stdin_start = err } },
            .unsupported_process_control => .{ .failed = .{ .spawn = error.Unexpected } },
            .terminate, .wait => error.TerminationUnconfirmed,
            .capture => |err| switch (err) {
                error.StdoutLimitExceeded => .stdout_limit_exceeded,
                error.StderrLimitExceeded => .stderr_limit_exceeded,
                else => .{ .failed = .{ .capture = err } },
            },
        },
    };
}

/// Translate runner mechanics without importing domain result vocabulary.
pub fn fromRunnerError(err: process_runner.Error) Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.StreamTooLong,
        else => error.SpawnFailed,
    };
}

fn removeGitSelectors(map: *std.process.Environ.Map) void {
    var index: usize = 0;
    while (index < map.keys().len) {
        const key = map.keys()[index];
        if (key.len >= "GIT_".len and std.ascii.eqlIgnoreCase(key[0.."GIT_".len], "GIT_")) {
            _ = map.swapRemove(key);
        } else {
            index += 1;
        }
    }
}

test "controlled Git environment removes inherited repository authority" {
    var parent = std.process.Environ.Map.init(std.testing.allocator);
    defer parent.deinit();
    try parent.put("HOME", "/home/test");
    try parent.put("gIt_Custom_Selector", "redirect");

    const git_keys = [_][]const u8{
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_INDEX_FILE",
        "GIT_NAMESPACE",
        "GIT_BARE",
        "GIT_SHALLOW_FILE",
        "GIT_REPLACE_REF_BASE",
        "GIT_NO_REPLACE_OBJECTS",
        "GIT_CONFIG_COUNT",
        "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_SYSTEM",
        "GIT_CEILING_DIRECTORIES",
        "GIT_DISCOVERY_ACROSS_FILESYSTEM",
    };
    for (git_keys) |key| try parent.put(key, "redirect");

    var environment = try LocalGitEnvironment.initFromParent(std.testing.allocator, &parent);
    defer environment.deinit();

    try std.testing.expectEqualStrings("/home/test", environment.borrow().get("HOME").?);
    try std.testing.expect(environment.borrow().get("gIt_Custom_Selector") == null);
    for (git_keys) |key| try std.testing.expect(environment.borrow().get(key) == null);
    try std.testing.expectEqualStrings("redirect", parent.get("GIT_DIR").?);
}

test "bounded Git adapter preserves stdout and stderr overflow terminals" {
    // Darwin's Zig 0.17 spawn path needs an opened directory, not Dir.cwd()'s
    // AT_FDCWD pseudo-descriptor.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environment = try LocalGitEnvironment.initFromParent(std.testing.allocator, null);
    defer environment.deinit();
    const context: DirectoryContext = .{ .cwd = tmp.dir, .environment = &environment };
    const stdout_argv = [_][]const u8{ "sh", "-c", "printf abcdef" };
    var stdout = try runCapturedBounded(std.testing.allocator, std.testing.io, context, .{
        .argv = &stdout_argv,
        .stdout_limit = .limited(3),
        .stderr_limit = .limited(64),
    });
    defer stdout.deinit(std.testing.allocator);
    try std.testing.expect(stdout == .stdout_limit_exceeded);

    const stderr_argv = [_][]const u8{ "sh", "-c", "printf abcdef >&2" };
    var stderr = try runCapturedBounded(std.testing.allocator, std.testing.io, context, .{
        .argv = &stderr_argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(3),
    });
    defer stderr.deinit(std.testing.allocator);
    try std.testing.expect(stderr == .stderr_limit_exceeded);
}

test "bounded Git cancellation keeps its failure channel and a pending update stays unstarted" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environment = try LocalGitEnvironment.initFromParent(allocator, null);
    defer environment.deinit();
    const stopped = std.atomic.Value(u64).init(11);
    const context: DirectoryContext = .{
        .cwd = tmp.dir,
        .environment = &environment,
        .cancellation = .{ .generation = 11, .canceled_generation = &stopped },
    };
    const options: StdinOptions = .{
        .argv = &.{ "git", "--version" },
        .stdin = "pending input",
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    };
    var read = try runWithStdinBounded(allocator, std.testing.io, context, options);
    defer read.deinit(allocator);
    try std.testing.expect(read == .failed);
    try std.testing.expectEqual(error.Canceled, read.failed.toError());
    try std.testing.expectError(
        error.CanceledBeforeUpdate,
        runWithStdinDetailed(allocator, std.testing.io, context.forUpdate(), options),
    );
}
