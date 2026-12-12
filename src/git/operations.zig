//! Local Git writes and their admission checks.
//!
//! Every request borrows one descriptor-bound context. Repository paths are
//! deliberately absent so admission reads and the eventual mutation cannot
//! be redirected after the caller accepts and queues the operation.

const std = @import("std");
const git_command = @import("command.zig");
const git_ref = @import("ref.zig");
const git_read = @import("read.zig");
const process_runner = @import("../process/runner.zig");

/// Whether a stopped operation reached its repository-changing command.
pub const Stop = enum {
    before_update,
    during_update,
    unconfirmed,

    pub fn fromError(err: anyerror) ?Stop {
        return switch (err) {
            error.CanceledBeforeUpdate => .before_update,
            error.CanceledDuringUpdate => .during_update,
            error.TerminationUnconfirmed => .unconfirmed,
            else => null,
        };
    }

    pub fn message(self: Stop) []const u8 {
        return switch (self) {
            .before_update => "canceled before update",
            .during_update => "canceled. Changes may remain. Check the repository",
            .unconfirmed => "could not confirm Git stopped. Check running processes and changes",
        };
    }
};

pub const OperationResult = union(enum) {
    ok,
    stopped: Stop,
    /// Allocated error message from Git. Caller owns and must call `deinit`.
    failed: []u8,
    /// Non-owned fallback error message, used when allocation itself fails.
    failed_static: []const u8,

    pub fn fromError(err: anyerror) OperationResult {
        if (Stop.fromError(err)) |stop| return .{ .stopped = stop };
        return .{ .failed_static = @errorName(err) };
    }

    pub fn deinit(self: OperationResult, allocator: std.mem.Allocator) void {
        switch (self) {
            .ok, .stopped, .failed_static => {},
            .failed => |message| allocator.free(message),
        }
    }
};

pub const OperationKind = union(enum) {
    stage_file: []const u8,
    unstage_paths: []const []const u8,
    stage_all,
    unstage_all,
    discard_file: []const u8,
    stage_patch: StagePatchRequest,
    unstage_patch: StagePatchRequest,
    commit: CommitRequest,
    amend: CommitRequest,
    switch_branch: SwitchBranchRequest,
};

pub const StagePatchRequest = struct {
    patch: []const u8,
};

pub const CommitRequest = struct {
    subject: []const u8,
    body: ?[]const u8 = null,
};

pub const SwitchBranchRequest = struct {
    expected_branch: []const u8,
    expected_oid: []const u8,
    target_branch: []const u8,
    target_oid: []const u8,
};

/// One synchronous local operation bound to a borrowed repository authority.
pub const OperationRequest = struct {
    context: git_command.DirectoryContext,
    kind: OperationKind,
};

pub fn runOperation(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: OperationRequest,
) git_command.Error!OperationResult {
    return switch (request.kind) {
        .stage_file => |path| runGitAdd(allocator, io, request.context, path),
        .unstage_paths => |paths| runGitUnstage(allocator, io, request.context, paths),
        .stage_all => runGitAddAll(allocator, io, request.context),
        .unstage_all => runGitUnstage(allocator, io, request.context, &.{"."}),
        .discard_file => |path| runGitDiscard(allocator, io, request.context, path),
        .stage_patch => |patch| applyHunk(allocator, io, request.context, patch.patch, .stage),
        .unstage_patch => |patch| applyHunk(allocator, io, request.context, patch.patch, .unstage),
        .commit => |commit| runGitCommit(allocator, io, request.context, commit),
        .amend => |commit| runGitAmend(allocator, io, request.context, commit),
        .switch_branch => |switch_branch| runGitSwitchBranch(allocator, io, request.context, switch_branch),
    };
}

fn operationResultFromGitCommand(
    allocator: std.mem.Allocator,
    result: process_runner.Result,
    fallback_label: []const u8,
) git_command.Error!OperationResult {
    allocator.free(result.stdout);
    switch (result.term) {
        .exited => |code| if (code == 0) {
            allocator.free(result.stderr);
            return .ok;
        },
        else => {},
    }

    if (result.stderr.len > 0) return .{ .failed = result.stderr };
    allocator.free(result.stderr);
    return .{ .failed = std.fmt.allocPrint(allocator, "{s} failed: {any}", .{ fallback_label, result.term }) catch return error.OutOfMemory };
}

fn operationResultFromGitStdinCommand(
    allocator: std.mem.Allocator,
    detailed: process_runner.DetailedResult,
    fallback_label: []const u8,
) git_command.Error!OperationResult {
    return switch (detailed) {
        .ok => |result| operationResultFromGitCommand(allocator, result, fallback_label),
        .failed => |failure_value| {
            var failure = failure_value;
            defer failure.deinit(allocator);

            const error_name = failure.errorName();
            return switch (failure) {
                .stdin => |*stdin_failure| {
                    const child_exited_zero = switch (stdin_failure.result.term) {
                        .exited => |code| code == 0,
                        else => false,
                    };
                    if (stdin_failure.result.stderr.len > 0 and !child_exited_zero) {
                        const result = stdin_failure.takeResult();
                        allocator.free(result.stdout);
                        return .{ .failed = result.stderr };
                    }

                    const message = if (stdin_failure.result.stderr.len > 0)
                        std.fmt.allocPrint(
                            allocator,
                            "{s} failed during stdin ({s}): {any}\n{s}",
                            .{ fallback_label, error_name, stdin_failure.result.term, stdin_failure.result.stderr },
                        ) catch return error.OutOfMemory
                    else
                        std.fmt.allocPrint(
                            allocator,
                            "{s} failed during stdin ({s}): {any}",
                            .{ fallback_label, error_name, stdin_failure.result.term },
                        ) catch return error.OutOfMemory;
                    const result = stdin_failure.takeResult();
                    result.deinit(allocator);
                    return .{ .failed = message };
                },
                else => git_command.fromRunnerError(failure.toError()),
            };
        },
    };
}

fn runBranchRead(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: git_command.DirectoryContext,
    argv: []const []const u8,
) git_command.Error!process_runner.Result {
    return git_command.runCaptured(allocator, io, context, .{
        .argv = argv,
        .stdout_limit = .limited(4 * 1024),
        .stderr_limit = .limited(16 * 1024),
    });
}

fn runUpdate(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: git_command.DirectoryContext,
    argv: []const []const u8,
    stdout_limit: std.Io.Limit,
) git_command.Error!process_runner.Result {
    return git_command.runCaptured(allocator, io, context.forUpdate(), .{
        .argv = argv,
        .stdout_limit = stdout_limit,
        .stderr_limit = .limited(256 * 1024),
    });
}

fn runUpdateWithStdin(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: git_command.DirectoryContext,
    argv: []const []const u8,
    stdin: []const u8,
) git_command.Error!process_runner.DetailedResult {
    return git_command.runWithStdinDetailed(allocator, io, context.forUpdate(), .{
        .argv = argv,
        .stdin = stdin,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(256 * 1024),
    });
}

fn runGitAdd(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, path: []const u8) git_command.Error!OperationResult {
    const argv = git_command.literal_pathspec_prefix ++ [_][]const u8{ "add", "--", path };
    const result = try runUpdate(allocator, io, context, &argv, .limited(64 * 1024));
    return operationResultFromGitCommand(allocator, result, "git add");
}

fn runGitUnstage(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, paths: []const []const u8) git_command.Error!OperationResult {
    if (paths.len == 0) return .{ .failed_static = "No staged paths selected" };
    var head = (try git_read.readHeadBasis(allocator, io, context)) orelse
        return .{ .failed = allocator.dupe(u8, "Cannot determine a valid HEAD; unstage was not started") catch return error.OutOfMemory };
    defer head.deinit(allocator);
    var pathspec: std.ArrayList(u8) = .empty;
    defer pathspec.deinit(allocator);
    for (paths) |path| {
        try pathspec.appendSlice(allocator, path);
        try pathspec.append(allocator, 0);
    }
    const detailed = switch (head) {
        .oid => |oid| blk: {
            const argv = git_command.literal_pathspec_prefix ++ [_][]const u8{
                "restore", "--staged", "--source", oid, "--pathspec-from-file=-", "--pathspec-file-nul", "--",
            };
            break :blk try runUpdateWithStdin(allocator, io, context, &argv, pathspec.items);
        },
        .unborn => blk: {
            const argv = git_command.literal_pathspec_prefix ++ [_][]const u8{
                "rm", "--cached", "-f", "-r", "--quiet", "--pathspec-from-file=-", "--pathspec-file-nul", "--",
            };
            break :blk try runUpdateWithStdin(allocator, io, context, &argv, pathspec.items);
        },
    };
    return operationResultFromGitStdinCommand(allocator, detailed, if (head == .unborn) "git rm --cached" else "git restore --staged");
}

fn runGitAddAll(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext) git_command.Error!OperationResult {
    const argv = git_command.literal_pathspec_prefix ++ [_][]const u8{ "add", "--all", "--", "." };
    const result = try runUpdate(allocator, io, context, &argv, .limited(64 * 1024));
    return operationResultFromGitCommand(allocator, result, "git add --all");
}

fn runGitDiscard(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, path: []const u8) git_command.Error!OperationResult {
    const argv = git_command.literal_pathspec_prefix ++ [_][]const u8{ "restore", "--", path };
    const result = try runUpdate(allocator, io, context, &argv, .limited(64 * 1024));
    return operationResultFromGitCommand(allocator, result, "git restore");
}

const HunkDirection = @import("../diff/patch.zig").Direction;

fn applyHunk(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: git_command.DirectoryContext,
    patch: []const u8,
    direction: HunkDirection,
) git_command.Error!OperationResult {
    const guarded = try guardedHunkPatch(allocator, patch, direction) orelse {
        return .{ .failed_static = "missing index identity; press r to reload" };
    };
    defer allocator.free(guarded);
    const result = try runGitApplyCached(allocator, io, context, guarded, direction);
    if (result != .failed) return result;
    defer result.deinit(allocator);
    return .{ .failed = try std.fmt.allocPrint(
        allocator,
        "press r to reload; {s}",
        .{result.failed},
    ) };
}

fn guardedHunkPatch(
    allocator: std.mem.Allocator,
    patch: []const u8,
    direction: HunkDirection,
) !?[]u8 {
    var lines = std.mem.splitScalar(u8, patch, '\n');
    const header = lines.first();
    const index = lines.next() orelse return null;
    const from = lines.next() orelse return null;
    const to = lines.next() orelse return null;
    if (!std.mem.startsWith(u8, header, "diff --git ") or
        !std.mem.startsWith(u8, index, "index ") or
        !std.mem.startsWith(u8, from, "--- ") or
        !std.mem.startsWith(u8, to, "+++ "))
    {
        return null;
    }
    var fields = std.mem.splitScalar(u8, index["index ".len..], ' ');
    var ids = std.mem.splitSequence(u8, fields.first(), "..");
    const old = ids.first();
    const new = ids.next() orelse return null;
    if (ids.next() != null or old.len != new.len or
        !git_read.validObjectId(old) or !git_read.validObjectId(new))
    {
        return null;
    }
    const oid = if (direction == .stage) old else new;
    if (std.mem.allEqual(u8, oid, '0')) return null;

    // A text patch's index line is advisory. Git verifies the full preimage
    // for a binary change, even when both IDs name the same existing blob.
    // Check that no-op and apply the selected hunk under one index lock.
    // --reverse also reverses the order of file patches.
    return try std.fmt.allocPrint(
        allocator,
        "{s}{s}\nindex {s}..{s}\nBinary files {s} and {s} differ\n{s}",
        .{
            if (direction == .unstage) patch else "",
            header,
            oid,
            oid,
            from[4..],
            to[4..],
            if (direction == .stage) patch else "",
        },
    );
}

fn runGitApplyCached(
    allocator: std.mem.Allocator,
    io: std.Io,
    context: git_command.DirectoryContext,
    patch: []const u8,
    direction: HunkDirection,
) git_command.Error!OperationResult {
    // diff.context may be zero. The full-blob check above makes an insertion
    // without context safe; do not let Git infer that it belongs at EOF.
    const common = [_][]const u8{
        "git",
        "--no-replace-objects",
        "apply",
        "--cached",
        "--unidiff-zero",
        "--no-ignore-whitespace",
        "--whitespace=nowarn",
    };
    const argv: []const []const u8 = switch (direction) {
        .stage => &(common ++ [_][]const u8{"-"}),
        .unstage => &(common ++ [_][]const u8{ "--reverse", "-" }),
    };
    const detailed = try runUpdateWithStdin(allocator, io, context, argv, patch);
    return operationResultFromGitStdinCommand(allocator, detailed, "git apply --cached");
}

fn runGitCommit(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, request: CommitRequest) git_command.Error!OperationResult {
    return runGitCommitLike(allocator, io, context, request, false);
}

fn runGitAmend(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, request: CommitRequest) git_command.Error!OperationResult {
    return runGitCommitLike(allocator, io, context, request, true);
}

fn runGitCommitLike(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, request: CommitRequest, amend: bool) git_command.Error!OperationResult {
    const argv_subject = [_][]const u8{ "git", "commit", "-m", request.subject };
    const argv_with_body = [_][]const u8{ "git", "commit", "-m", request.subject, "-m", request.body orelse "" };
    const amend_argv_subject = [_][]const u8{ "git", "commit", "--amend", "-m", request.subject };
    const amend_argv_with_body = [_][]const u8{ "git", "commit", "--amend", "-m", request.subject, "-m", request.body orelse "" };
    const argv = if (amend)
        if (request.body == null) amend_argv_subject[0..] else amend_argv_with_body[0..]
    else if (request.body == null) argv_subject[0..] else argv_with_body[0..];

    const result = try runUpdate(allocator, io, context, argv, .limited(256 * 1024));
    return operationResultFromGitCommand(allocator, result, "git commit");
}

fn runGitSwitchBranch(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, request: SwitchBranchRequest) git_command.Error!OperationResult {
    if (std.mem.startsWith(u8, request.target_branch, "-")) return .{ .failed_static = "unsupported branch name" };
    if (!try verifyCurrentBranchSnapshot(allocator, io, context, request.expected_branch, request.expected_oid)) {
        return .{ .failed_static = "Branch changed before switch; reload and try again" };
    }
    if (!try verifyBranchOid(allocator, io, context, request.target_branch, request.target_oid)) {
        return .{ .failed_static = "branch list changed; reopen branch switch and try again" };
    }
    const argv = [_][]const u8{ "git", "switch", "--no-guess", "--", request.target_branch };
    const result = try runUpdate(allocator, io, context, &argv, .limited(128 * 1024));
    return operationResultFromGitCommand(allocator, result, "git switch");
}

fn verifyCurrentBranchSnapshot(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, branch: ?[]const u8, oid: []const u8) git_command.Error!bool {
    const current = try readCurrentBranchOid(allocator, io, context, branch) orelse return false;
    defer allocator.free(current);
    return std.mem.eql(u8, current, oid);
}

/// Returns an owned live HEAD only while the requested branch is current.
pub fn readCurrentBranchOid(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, branch: ?[]const u8) git_command.Error!?[]u8 {
    const branch_argv = [_][]const u8{ "git", "symbolic-ref", "--quiet", "HEAD" };
    const branch_result = try runBranchRead(allocator, io, context, &branch_argv);
    defer branch_result.deinit(allocator);
    switch (branch_result.term) {
        .exited => |code| if (code != (if (branch != null) @as(u8, 0) else @as(u8, 1))) return null,
        else => return null,
    }
    if (branch) |name| {
        const actual = git_ref.localBranchName(trimLineEnd(branch_result.stdout)) orelse return null;
        if (!std.mem.eql(u8, actual, name)) return null;
    }

    const oid_argv = [_][]const u8{ "git", "rev-parse", "--verify", "HEAD" };
    const oid_result = try runBranchRead(allocator, io, context, &oid_argv);
    defer oid_result.deinit(allocator);
    switch (oid_result.term) {
        .exited => |code| if (code != 0) return null,
        else => return null,
    }
    return try allocator.dupe(u8, trimLineEnd(oid_result.stdout));
}

fn verifyBranchOid(allocator: std.mem.Allocator, io: std.Io, context: git_command.DirectoryContext, branch: []const u8, oid: []const u8) git_command.Error!bool {
    const ref = std.fmt.allocPrint(allocator, "refs/heads/{s}", .{branch}) catch return error.OutOfMemory;
    defer allocator.free(ref);
    const argv = [_][]const u8{ "git", "rev-parse", "--verify", ref };
    const result = try runBranchRead(allocator, io, context, &argv);
    defer result.deinit(allocator);
    switch (result.term) {
        .exited => |code| if (code != 0) return false,
        else => return false,
    }
    return std.mem.eql(u8, trimLineEnd(result.stdout), oid);
}

fn trimLineEnd(text: []const u8) []const u8 {
    return std.mem.trimEnd(u8, text, "\r\n");
}

test "OperationRequest represents supported operation inputs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var environment = try git_command.LocalGitEnvironment.initFromParent(std.testing.allocator, null);
    defer environment.deinit();
    const context: git_command.DirectoryContext = .{ .cwd = tmp.dir, .environment = &environment };

    const request: OperationRequest = .{ .context = context, .kind = .{ .unstage_paths = &.{"src/app.zig"} } };
    try std.testing.expectEqual(tmp.dir.handle, request.context.cwd.handle);
    try std.testing.expectEqualStrings("src/app.zig", request.kind.unstage_paths[0]);
    const commit_request: OperationRequest = .{ .context = context, .kind = .{ .commit = .{ .subject = "subject", .body = "body" } } };
    try std.testing.expectEqualStrings("subject", commit_request.kind.commit.subject);
    try std.testing.expectEqualStrings("body", commit_request.kind.commit.body.?);
    const patch_request: OperationRequest = .{ .context = context, .kind = .{ .stage_patch = .{ .patch = "diff --git a/a b/a\n" } } };
    try std.testing.expectEqualStrings("diff --git a/a b/a\n", patch_request.kind.stage_patch.patch);
    const amend_request: OperationRequest = .{ .context = context, .kind = .{ .amend = .{ .subject = "subject", .body = null } } };
    try std.testing.expectEqualStrings("subject", amend_request.kind.amend.subject);
}

test "concurrent stdin Git operation mapping keeps stderr on writer failure" {
    const stdout = try std.testing.allocator.dupe(u8, "ignored");
    const stderr = std.testing.allocator.dupe(u8, "error: corrupt patch at line 6\n") catch |err| {
        std.testing.allocator.free(stdout);
        return err;
    };
    const result = try operationResultFromGitStdinCommand(std.testing.allocator, .{ .failed = .{ .stdin = .{
        .err = error.WriteFailed,
        .result = .{ .term = .{ .exited = 128 }, .stdout = stdout, .stderr = stderr },
    } } }, "git apply --cached");
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .failed => |message| try std.testing.expectEqualStrings("error: corrupt patch at line 6\n", message),
        else => return error.ExpectedGitDiagnosticFailure,
    }
}

test "concurrent stdin Git mapping keeps writer failure when child exits zero" {
    const stdout = try std.testing.allocator.dupe(u8, "ignored");
    const stderr = std.testing.allocator.dupe(u8, "") catch |err| {
        std.testing.allocator.free(stdout);
        return err;
    };
    var result = try operationResultFromGitStdinCommand(std.testing.allocator, .{ .failed = .{ .stdin = .{
        .err = error.WriteFailed,
        .result = .{ .term = .{ .exited = 0 }, .stdout = stdout, .stderr = stderr },
    } } }, "git apply --cached");
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .failed => |message| {
            try std.testing.expect(std.mem.indexOf(u8, message, "failed during stdin") != null);
            try std.testing.expect(std.mem.indexOf(u8, message, "WriteFailed") != null);
            try std.testing.expect(std.mem.indexOf(u8, message, "exited = 0") != null);
        },
        else => return error.ExpectedGitStdinFailure,
    }
}

test "concurrent stdin Git mapping releases evidence when fallback allocation fails" {
    var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    const allocator = failing_allocator.allocator();
    const stdout = try allocator.dupe(u8, "ignored");
    try std.testing.expectError(error.OutOfMemory, operationResultFromGitStdinCommand(allocator, .{ .failed = .{ .stdin = .{
        .err = error.WriteFailed,
        .result = .{ .term = .{ .exited = 0 }, .stdout = stdout, .stderr = &.{} },
    } } }, "git apply --cached"));
}

test "concurrent stdin Git apply preserves malformed large patch diagnostic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try runTestGit(io, &.{ "git", "init", "--initial-branch=main" }, tmp.dir);
    var environment = try git_command.LocalGitEnvironment.initFromParent(std.testing.allocator, null);
    defer environment.deinit();
    const malformed_prefix =
        "diff --git a/file.txt b/file.txt\n" ++
        "new file mode 100644\n" ++
        "--- /dev/null\n" ++
        "+++ b/file.txt\n" ++
        "@@ -0,0 +1 @@\n" ++
        "missing-prefix\n";
    const patch = try std.testing.allocator.alloc(u8, 512 * 1024);
    defer std.testing.allocator.free(patch);
    @memcpy(patch[0..malformed_prefix.len], malformed_prefix);
    @memset(patch[malformed_prefix.len..], 'x');
    const result = try runGitApplyCached(
        std.testing.allocator,
        io,
        .{ .cwd = tmp.dir, .environment = &environment },
        patch,
        .stage,
    );
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .failed => |message| try std.testing.expect(std.mem.indexOf(u8, message, "corrupt patch") != null),
        else => return error.ExpectedGitDiagnosticFailure,
    }
}

test "stdin admission Git mapping fails closed on concurrency start failure" {
    try std.testing.expectError(error.SpawnFailed, operationResultFromGitStdinCommand(std.testing.allocator, .{
        .failed = .{ .stdin_start = error.ConcurrencyUnavailable },
    }, "git apply --cached"));
}

test "stdin admission Git mapping reaches writer failure with real early-discard child" {
    const stdin = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(stdin);
    @memset(stdin, 'i');
    const argv = [_][]const u8{ "/bin/sh", "-c", "exec 0<&-; printf stdin-prong-diagnostic >&2; exit 7" };
    var detailed = try process_runner.runWithStdinDetailed(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdin = stdin,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(1024),
    });
    var detailed_owned = true;
    defer if (detailed_owned) detailed.deinit(std.testing.allocator);
    switch (detailed) {
        .failed => |failure| switch (failure) {
            .stdin => |stdin_failure| {
                try std.testing.expectEqualStrings("stdin-prong-diagnostic", stdin_failure.result.stderr);
                try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, stdin_failure.result.term);
            },
            else => return error.ExpectedStdinFailure,
        },
        .ok => return error.ExpectedStdinFailure,
    }
    detailed_owned = false;
    const result = try operationResultFromGitStdinCommand(std.testing.allocator, detailed, "git apply --cached");
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .failed => |message| try std.testing.expectEqualStrings("stdin-prong-diagnostic", message),
        else => return error.ExpectedGitDiagnosticFailure,
    }
}

test "stdin admission Git mapping keeps writer error with zero-exit warning" {
    const stdout = try std.testing.allocator.dupe(u8, "ignored");
    const stderr = std.testing.allocator.dupe(u8, "warning: partial input") catch |err| {
        std.testing.allocator.free(stdout);
        return err;
    };
    var result = try operationResultFromGitStdinCommand(std.testing.allocator, .{ .failed = .{ .stdin = .{
        .err = error.WriteFailed,
        .result = .{ .term = .{ .exited = 0 }, .stdout = stdout, .stderr = stderr },
    } } }, "git apply --cached");
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .failed => |message| {
            try std.testing.expect(std.mem.indexOf(u8, message, "WriteFailed") != null);
            try std.testing.expect(std.mem.indexOf(u8, message, "exited = 0") != null);
            try std.testing.expect(std.mem.indexOf(u8, message, "warning: partial input") != null);
        },
        else => return error.ExpectedGitStdinFailure,
    }
}

const HunkCase = struct {
    index: []const u8,
    other: []const u8,
    expected: []const u8,
    hunk: usize = 0,
    concurrent_index: ?[]const u8 = null,
    replacement: ?[]const u8 = null,
    context_lines: ?[]const u8 = null,
};

fn stageTestFile(dir: std.Io.Dir, contents: []const u8) !void {
    const io = std.testing.io;
    try dir.writeFile(io, .{ .sub_path = "a", .data = contents });
    try runTestGit(io, &.{ "git", "add", "--", "a" }, dir);
}

fn expectHunkOperation(case: HunkCase, reverse: bool) !void {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try runTestGit(io, &.{ "git", "init", "--initial-branch=main" }, tmp.dir);
    try stageTestFile(tmp.dir, if (reverse) case.other else case.index);
    if (case.context_lines) |count| {
        try runTestGit(io, &.{ "git", "config", "diff.context", count }, tmp.dir);
    }
    try runTestGit(io, &.{
        "git",    "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
        "commit", "-m", "base",
    }, tmp.dir);
    if (reverse) try stageTestFile(tmp.dir, case.index);
    if (case.replacement) |bytes| {
        try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = bytes });
        const oid = try gitOutputAlloc(io, tmp.dir, &.{ "git", "hash-object", "-w", "a" });
        defer allocator.free(oid);
        try runTestGit(io, &.{ "git", "replace", ":a", trimLineEnd(oid) }, tmp.dir);
    }
    const worktree = if (reverse) case.index else case.other;
    try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = worktree });
    var environment = try git_command.LocalGitEnvironment.initFromParent(allocator, null);
    defer environment.deinit();
    const context: git_command.DirectoryContext = .{ .cwd = tmp.dir, .environment = &environment };
    const diff = try git_read.loadDiff(allocator, io, .{
        .context = context,
        .kind = .{ .file = .{ .path = "a", .base = if (reverse) .cached else .unstaged } },
    });
    defer diff.deinit(allocator);
    try std.testing.expect(diff == .ok);
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const document = try @import("../diff/parser.zig").parse(arena.allocator(), diff.ok);
    const patch = try @import("../diff/patch.zig").formatSingleHunkPatch(
        arena.allocator(),
        document.files[0],
        case.hunk,
        if (reverse) .unstage else .stage,
    );
    // Model another client between accepting the displayed patch and running Git.
    if (case.concurrent_index) |bytes| {
        try stageTestFile(tmp.dir, bytes);
        try tmp.dir.writeFile(io, .{ .sub_path = "a", .data = worktree });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "unrelated", .data = "keep\n" });
    try runTestGit(io, &.{ "git", "add", "--", "unrelated" }, tmp.dir);
    const result = try runOperation(allocator, io, .{
        .context = context,
        .kind = if (reverse)
            .{ .unstage_patch = .{ .patch = patch } }
        else
            .{ .stage_patch = .{ .patch = patch } },
    });
    defer result.deinit(allocator);
    if (case.concurrent_index != null) {
        try std.testing.expect(result == .failed);
        try std.testing.expect(std.mem.indexOf(u8, result.failed, "reload") != null);
    } else {
        try std.testing.expect(result == .ok);
    }
    try expectIndexBlobForTest(tmp.dir, "a", case.expected);
    try expectIndexBlobForTest(tmp.dir, "unrelated", "keep\n");
    const file = try tmp.dir.readFileAlloc(io, "a", allocator, .limited(4096));
    defer allocator.free(file);
    try std.testing.expectEqualStrings(worktree, file);
}

const hunk_prefix = "h0\nh1\nh2\nh3\nh4\nh5\nh6\nh7\n";
const hunk_extra = "x0\nx1\nx2\nx3\nx4\nx5\nx6\nx7\n";
const hunk_before = "a\nb\nc\noff\nd\ne\nf\n";
const hunk_after = "a\nb\nc\non\nd\ne\nf\n";

test "hunk operations anchor to the index regardless of preceding changes" {
    inline for (.{ hunk_before, "unique\n" }) |other_block| {
        const tail = "[B]\n" ++ other_block;
        const original = hunk_prefix ++ "[A]\n" ++ hunk_before ++ tail;
        const selected = hunk_prefix ++ "[A]\n" ++ hunk_after ++ tail;
        const before_b = hunk_prefix ++ "[A]\n" ++ other_block ++ "[B]\n";
        for ([_]bool{ false, true }) |reverse| {
            try expectHunkOperation(.{
                .index = original,
                .other = selected,
                .expected = selected,
            }, reverse);
            try expectHunkOperation(.{
                .index = original,
                .other = hunk_extra ++ selected,
                .expected = selected,
                .hunk = 1,
            }, reverse);
            try expectHunkOperation(.{
                .index = hunk_extra ++ before_b ++ hunk_before,
                .other = before_b ++ hunk_after,
                .expected = hunk_extra ++ before_b ++ hunk_after,
                .hunk = 1,
            }, reverse);
        }
    }
}

test "hunk operations refuse stale index blobs even if the context still matches" {
    const tail = "[B]\n" ++ hunk_before;
    const original = "[A]\n" ++ hunk_before ++ tail;
    const selected = "[A]\n" ++ hunk_after ++ tail;
    for ([_]bool{ false, true }) |reverse| {
        for ([_][]const u8{ selected, original ++ "external\n" }) |external| {
            try expectHunkOperation(.{
                .index = original,
                .other = selected,
                .concurrent_index = external,
                .expected = external,
            }, reverse);
        }
    }
}

test "hunk operations require the full identity of the raw index blob" {
    const abbreviated = "diff --git a/a b/a\nindex aaaaaaa..bbbbbbb 100644\n" ++
        "--- a/a\n+++ b/a\n@@ -1 +1 @@\n-old\n+new\n";
    for (std.enums.values(HunkDirection)) |direction| {
        const patch = try guardedHunkPatch(std.testing.allocator, abbreviated, direction);
        defer if (patch) |bytes| std.testing.allocator.free(bytes);
        try std.testing.expect(patch == null);
    }

    // A replacement blob changes the diff bytes without changing the index ID.
    // Applying that synthetic context to the raw index would edit B instead of A.
    const tail = "[B]\n" ++ hunk_before;
    const selected = "[A]\n" ++ hunk_after ++ tail;
    for ([_]bool{ false, true }) |reverse| {
        try expectHunkOperation(.{
            .index = "[A]\na\nb\nc\ndifferent\nd\ne\nf\n" ++ tail,
            .other = selected,
            .replacement = "[A]\n" ++ hunk_before ++ tail,
            .expected = selected,
        }, reverse);
    }
}

test "hunk operations respect diff context and file boundaries" {
    const before = "1\n2\n3\n4\n5\n6\n";
    const after = "7\n8\n9\n10\n11\n";
    const cases = [_]struct { index: []const u8, other: []const u8 }{
        .{ .index = before ++ after, .other = before ++ "insert\n" ++ after },
        .{ .index = before ++ "remove\n" ++ after, .other = before ++ after },
        .{ .index = before ++ "old\n" ++ after, .other = before ++ "new\n" ++ after },
        .{ .index = after, .other = "start\n" ++ after },
        .{ .index = "start\n" ++ after, .other = after },
        .{ .index = before, .other = before ++ "end\n" },
        .{ .index = before ++ "end\n", .other = before },
    };
    for ([_]?[]const u8{ "0", "1", "3", null }) |count| {
        // Exercise both ends separately for zero-context ranges.
        const zero = std.mem.eql(u8, count orelse "", "0");
        for (if (zero) &cases else cases[0..3]) |case| {
            for ([_]bool{ false, true }) |reverse| {
                try expectHunkOperation(.{
                    .index = case.index,
                    .other = case.other,
                    .expected = case.other,
                    .context_lines = count,
                }, reverse);
            }
        }
    }
    // A replacement hides three initial lines. The selected insertion must
    // still land after 5 in the real index, without staging that deletion.
    for ([_]bool{ false, true }) |reverse| {
        try expectHunkOperation(.{
            .index = before ++ after,
            .replacement = "4\n5\n6\n" ++ after,
            .other = "4\n5\ninsert\n6\n" ++ after,
            .expected = "1\n2\n3\n4\n5\ninsert\n6\n" ++ after,
            .context_lines = "0",
            .hunk = 1,
        }, reverse);
        try expectHunkOperation(.{
            .index = before ++ "remove\n" ++ after,
            .other = "prefix\n" ++ before ++ after,
            .expected = before ++ after,
            .context_lines = "0",
            .hunk = 1,
        }, reverse);
        const external = "external\n" ++ before ++ after;
        try expectHunkOperation(.{
            .index = before ++ after,
            .other = before ++ "insert\n" ++ after,
            .concurrent_index = external,
            .expected = external,
            .context_lines = "0",
        }, reverse);
    }
}

test "unstage preserves index units and worktree bytes with unborn or normal HEAD" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Case = enum { unborn_file, unborn_directory, unborn_all, normal_add, normal_delete };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try runTestGit(io, &.{ "git", "init", "--initial-branch=main" }, tmp.dir);
        try tmp.dir.createDirPath(io, "picked");
        const selected = "picked/choice*.txt ";
        const names = [_][]const u8{ selected, "picked/other.txt", "guard.txt" };
        for (names) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "base\n", .flags = .{ .permissions = .executable_file } });
        try runTestGit(io, &.{ "git", "add", "--all" }, tmp.dir);
        const unborn = switch (case) {
            .unborn_file, .unborn_directory, .unborn_all => true,
            .normal_add, .normal_delete => false,
        };
        if (!unborn) try runTestGit(io, &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "base" }, tmp.dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "guard.txt", .data = "guard staged\x00bytes\n" });
        try runTestGit(io, &.{ "git", "add", "--", "guard.txt" }, tmp.dir);
        try tmp.dir.writeFile(io, .{ .sub_path = "guard.txt", .data = "guard worktree\r\n" });
        const expected_index = switch (case) {
            .unborn_file => try gitOutputAlloc(io, tmp.dir, &.{ "git", "ls-files", "--stage", "-z", "--", "picked/other.txt", "guard.txt" }),
            .unborn_directory => try gitOutputAlloc(io, tmp.dir, &.{ "git", "ls-files", "--stage", "-z", "--", "guard.txt" }),
            .unborn_all => try allocator.dupe(u8, ""),
            .normal_add, .normal_delete => try gitOutputAlloc(io, tmp.dir, &.{ "git", "ls-files", "--stage", "-z" }),
        };
        defer allocator.free(expected_index);
        const target = if (case == .normal_add) "picked/added.txt" else selected;
        if (case == .normal_delete) {
            try tmp.dir.deleteFile(io, target);
        } else {
            try tmp.dir.writeFile(io, .{ .sub_path = target, .data = "selected staged\x00bytes\n" });
        }
        try runTestGit(io, &.{ "git", "--literal-pathspecs", "add", "--", target }, tmp.dir);
        if (case != .normal_delete) try tmp.dir.writeFile(io, .{ .sub_path = target, .data = "selected worktree\r\n" });
        const guard_mode = (try tmp.dir.statFile(io, "guard.txt", .{})).permissions;
        const other_mode = (try tmp.dir.statFile(io, "picked/other.txt", .{})).permissions;
        const target_mode = if (case != .normal_delete) (try tmp.dir.statFile(io, target, .{})).permissions else null;
        var environment = try git_command.LocalGitEnvironment.initFromParent(allocator, null);
        defer environment.deinit();
        const kind: OperationKind = switch (case) {
            .unborn_all => .unstage_all,
            .unborn_directory => .{ .unstage_paths = &.{"picked"} },
            else => .{ .unstage_paths = &.{target} },
        };
        const result = try runOperation(allocator, io, .{ .context = .{ .cwd = tmp.dir, .environment = &environment }, .kind = kind });
        defer result.deinit(allocator);
        try std.testing.expect(result == .ok);
        const index_after = try gitOutputAlloc(io, tmp.dir, &.{ "git", "ls-files", "--stage", "-z" });
        defer allocator.free(index_after);
        try std.testing.expectEqualStrings(expected_index, index_after);
        if (case != .unborn_all) try expectIndexBlobForTest(tmp.dir, "guard.txt", "guard staged\x00bytes\n");
        if (case == .unborn_file) try expectIndexBlobForTest(tmp.dir, "picked/other.txt", "base\n");
        if (case == .normal_delete) try expectIndexBlobForTest(tmp.dir, target, "base\n");
        const guard = try tmp.dir.readFileAlloc(io, "guard.txt", allocator, .limited(1024));
        defer allocator.free(guard);
        try std.testing.expectEqualStrings("guard worktree\r\n", guard);
        try std.testing.expectEqual(guard_mode, (try tmp.dir.statFile(io, "guard.txt", .{})).permissions);
        if (target_mode) |mode| {
            const worktree = try tmp.dir.readFileAlloc(io, target, allocator, .limited(1024));
            defer allocator.free(worktree);
            try std.testing.expectEqualStrings("selected worktree\r\n", worktree);
            try std.testing.expectEqual(mode, (try tmp.dir.statFile(io, target, .{})).permissions);
        } else {
            try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, target, .{}));
        }
        const other = try tmp.dir.readFileAlloc(io, "picked/other.txt", allocator, .limited(1024));
        defer allocator.free(other);
        try std.testing.expectEqualStrings("base\n", other);
        try std.testing.expectEqual(other_mode, (try tmp.dir.statFile(io, "picked/other.txt", .{})).permissions);
        if (case == .normal_add) {
            const original = try tmp.dir.readFileAlloc(io, selected, allocator, .limited(1024));
            defer allocator.free(original);
            try std.testing.expectEqualStrings("base\n", original);
            try std.testing.expectEqual(other_mode, (try tmp.dir.statFile(io, selected, .{})).permissions);
        }
    }
}

test "unstage refuses abnormal HEAD and preserves bytes on index lock failures" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Case = enum { broken_ref, missing_nonbranch, direct_tree, normal_lock, unborn_lock };
    for (std.enums.values(Case)) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try runTestGit(io, &.{ "git", "init", "--initial-branch=main" }, tmp.dir);
        for ([_][]const u8{ "selected.txt", "guard.txt" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "base\n" });
        try runTestGit(io, &.{ "git", "add", "--all" }, tmp.dir);
        if (case != .unborn_lock) try runTestGit(io, &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "base" }, tmp.dir);
        for ([_][]const u8{ "selected.txt", "guard.txt" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "staged\x00bytes\n" });
        try runTestGit(io, &.{ "git", "add", "--all" }, tmp.dir);
        for ([_][]const u8{ "selected.txt", "guard.txt" }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "worktree\r\n" });
        switch (case) {
            .broken_ref => try tmp.dir.writeFile(io, .{ .sub_path = ".git/refs/heads/main", .data = "not-an-object-id\n" }),
            .missing_nonbranch => try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = "ref: refs/tags/missing\n" }),
            .direct_tree => {
                const tree = try gitOutputAlloc(io, tmp.dir, &.{ "git", "rev-parse", "HEAD^{tree}" });
                defer allocator.free(tree);
                try tmp.dir.writeFile(io, .{ .sub_path = ".git/HEAD", .data = tree });
            },
            .normal_lock, .unborn_lock => try tmp.dir.writeFile(io, .{ .sub_path = ".git/index.lock", .data = "held\n" }),
        }
        const index_before = try tmp.dir.readFileAlloc(io, ".git/index", allocator, .limited(64 * 1024));
        defer allocator.free(index_before);
        const mode_before = (try tmp.dir.statFile(io, "selected.txt", .{})).permissions;
        var environment = try git_command.LocalGitEnvironment.initFromParent(allocator, null);
        defer environment.deinit();
        const result = try runOperation(allocator, io, .{
            .context = .{ .cwd = tmp.dir, .environment = &environment },
            .kind = .{ .unstage_paths = &.{"selected.txt"} },
        });
        defer result.deinit(allocator);
        switch (case) {
            .broken_ref, .missing_nonbranch, .direct_tree => {
                try std.testing.expect(result == .failed);
                try std.testing.expectEqualStrings("Cannot determine a valid HEAD; unstage was not started", result.failed);
            },
            .normal_lock, .unborn_lock => try std.testing.expect(result == .failed),
        }
        const index_after = try tmp.dir.readFileAlloc(io, ".git/index", allocator, .limited(64 * 1024));
        defer allocator.free(index_after);
        try std.testing.expectEqualSlices(u8, index_before, index_after);
        try std.testing.expectEqual(mode_before, (try tmp.dir.statFile(io, "selected.txt", .{})).permissions);
        for ([_][]const u8{ "selected.txt", "guard.txt" }) |name| {
            try expectIndexBlobForTest(tmp.dir, name, "staged\x00bytes\n");
            try std.testing.expectEqual(mode_before, (try tmp.dir.statFile(io, name, .{})).permissions);
            const bytes = try tmp.dir.readFileAlloc(io, name, allocator, .limited(1024));
            defer allocator.free(bytes);
            try std.testing.expectEqualStrings("worktree\r\n", bytes);
        }
    }
}

fn expectIndexBlobForTest(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const record = try gitOutputAlloc(std.testing.io, dir, &.{ "git", "--literal-pathspecs", "ls-files", "--stage", "-z", "--", path });
    defer allocator.free(record);
    const tab = std.mem.indexOfScalar(u8, record, '\t') orelse return error.MissingIndexEntry;
    try std.testing.expectEqualStrings(path, record[tab + 1 .. record.len - 1]);
    var fields = std.mem.tokenizeScalar(u8, record[0..tab], ' ');
    _ = fields.next() orelse return error.MissingIndexMode;
    const oid = fields.next() orelse return error.MissingIndexOid;
    try std.testing.expectEqualStrings("0", fields.next().?);
    const blob = try gitOutputAlloc(std.testing.io, dir, &.{
        "git", "--no-replace-objects", "cat-file", "blob", oid,
    });
    defer allocator.free(blob);
    try std.testing.expectEqualSlices(u8, expected, blob);
}

test "literal path operations and reads preserve unselected index and worktree bytes" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const read = @import("read.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try runTestGit(io, &.{ "git", "init", "--initial-branch=main" }, tmp.dir);
    const names = [_][]const u8{ "choice*.txt", ":(glob)*.txt", "space name.txt", "-leading.txt", "question?.txt", "bracket[ab].txt" };
    for (names ++ .{"choice-other.txt"}) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "base\n" });
    try runTestGit(io, &.{ "git", "add", "--all" }, tmp.dir);
    try runTestGit(io, &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "base" }, tmp.dir);
    var environment = try git_command.LocalGitEnvironment.initFromParent(allocator, null);
    defer environment.deinit();
    const context: git_command.DirectoryContext = .{ .cwd = tmp.dir, .environment = &environment };

    for (names, 0..) |name, name_index| {
        if (name_index == 3) try runTestGit(io, &.{ "git", "switch", "--detach" }, tmp.dir);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "selected\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "choice-other.txt", .data = "CANARY staged\n" });
        for ([_]read.FileDiffBase{ .unstaged, .cached }) |base| {
            if (base == .cached) {
                const stage = try runOperation(allocator, io, .{ .context = context, .kind = .{ .stage_file = name } });
                defer stage.deinit(allocator);
                try std.testing.expect(stage == .ok);
                const index_names = try gitOutputAlloc(io, tmp.dir, &.{ "git", "diff", "--cached", "--name-only", "-z" });
                defer allocator.free(index_names);
                const expected_names = try std.fmt.allocPrint(allocator, "{s}\x00", .{name});
                defer allocator.free(expected_names);
                try std.testing.expectEqualStrings(expected_names, index_names);
                try runTestGit(io, &.{ "git", "add", "--", "choice-other.txt" }, tmp.dir);
            }
            const diff = try read.loadDiff(allocator, io, .{ .context = context, .kind = .{ .file = .{ .base = base, .path = name } } });
            defer diff.deinit(allocator);
            try std.testing.expect(diff == .ok);
            try std.testing.expect(std.mem.indexOf(u8, diff.ok, "+selected\n") != null);
            try std.testing.expect(std.mem.indexOf(u8, diff.ok, "CANARY") == null);
            const stats = try read.loadTrackedNumstat(allocator, io, .{ .context = context, .paths = &.{name}, .staged = base == .cached });
            defer stats.deinit(allocator);
            try std.testing.expect(stats == .ok);
            const expected_stats = try std.fmt.allocPrint(allocator, "1\t1\t{s}\x00", .{name});
            defer allocator.free(expected_stats);
            try std.testing.expectEqualStrings(expected_stats, stats.ok);
        }

        const unstage = try runOperation(allocator, io, .{ .context = context, .kind = .{ .unstage_paths = &.{name} } });
        defer unstage.deinit(allocator);
        try std.testing.expect(unstage == .ok);
        const staged_names = try gitOutputAlloc(io, tmp.dir, &.{ "git", "diff", "--cached", "--name-only", "-z" });
        defer allocator.free(staged_names);
        try std.testing.expectEqualStrings("choice-other.txt\x00", staged_names);
        try tmp.dir.writeFile(io, .{ .sub_path = "choice-other.txt", .data = "CANARY unstaged\n" });

        const status = try read.loadStatus(allocator, io, .{ .context = context });
        defer status.deinit(allocator);
        try std.testing.expect(status == .ok);
        var bundle = try @import("status.zig").StatusBundle.parseOwned(allocator, status.ok);
        defer bundle.deinit();
        const target = @import("../app/git_ops.zig").discardTarget(.{
            .source = .unstaged,
            .repo_root = "/fixture",
            .action_target = .{ .path = name, .kind = .file },
            .status = .{ .repo_root = "/fixture", .loading = false, .entries = bundle.document.entries },
        });
        try std.testing.expect(target == .ready);
        const discard = try runOperation(allocator, io, .{ .context = context, .kind = .{ .discard_file = target.ready.path } });
        defer discard.deinit(allocator);
        try std.testing.expect(discard == .ok);
        const selected_bytes = try tmp.dir.readFileAlloc(io, name, allocator, .limited(1024));
        defer allocator.free(selected_bytes);
        try std.testing.expectEqualStrings("base\n", selected_bytes);
        const canary_bytes = try tmp.dir.readFileAlloc(io, "choice-other.txt", allocator, .limited(1024));
        defer allocator.free(canary_bytes);
        try std.testing.expectEqualStrings("CANARY unstaged\n", canary_bytes);
        const canary_index = try gitOutputAlloc(io, tmp.dir, &.{ "git", "show", ":choice-other.txt" });
        defer allocator.free(canary_index);
        try std.testing.expectEqualStrings("CANARY staged\n", canary_index);

        try runTestGit(io, &.{ "git", "restore", "--staged", "--worktree", "--", "choice-other.txt" }, tmp.dir);
    }
}

test "operations switch branch succeeds between local branches" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const fixture = try setupBranchSwitchFixture(io, &tmp);
    defer fixture.deinit();
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);

    var parent = std.process.Environ.Map.init(std.testing.allocator);
    defer parent.deinit();
    const remote_root = try tmp.dir.realPathFileAlloc(io, "remote.git", std.testing.allocator);
    defer std.testing.allocator.free(remote_root);
    const updater_root = try tmp.dir.realPathFileAlloc(io, "updater", std.testing.allocator);
    defer std.testing.allocator.free(updater_root);
    try parent.put("GIT_DIR", remote_root);
    try parent.put("gIt_WoRk_TrEe", updater_root);
    try parent.put("GITFRAME_CANARY", "kept");
    var environment = try git_command.LocalGitEnvironment.initFromParent(std.testing.allocator, &parent);
    defer environment.deinit();
    try std.testing.expect(environment.borrow().get("GIT_DIR") == null);
    try std.testing.expect(environment.borrow().get("gIt_WoRk_TrEe") == null);
    try std.testing.expectEqualStrings("kept", environment.borrow().get("GITFRAME_CANARY").?);

    const result = try runOperation(std.testing.allocator, io, .{
        .context = .{ .cwd = work, .environment = &environment },
        .kind = .{ .switch_branch = .{
            .expected_branch = "main",
            .expected_oid = fixture.main_oid,
            .target_branch = "feature/topic",
            .target_oid = fixture.feature_oid,
        } },
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expectEqual(OperationResult.ok, result);
    const current = try gitOutputAlloc(io, work, &.{ "git", "symbolic-ref", "--quiet", "--short", "HEAD" });
    defer std.testing.allocator.free(current);
    try std.testing.expectEqualStrings("feature/topic", trimLineEnd(current));
    const updater_current = try gitOutputAlloc(io, tmp.dir, &.{ "git", "-C", "updater", "symbolic-ref", "--quiet", "--short", "HEAD" });
    defer std.testing.allocator.free(updater_current);
    try std.testing.expectEqualStrings("remote-only", trimLineEnd(updater_current));
}

test "operations switch branch rejects stale current branch or oid" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const fixture = try setupBranchSwitchFixture(io, &tmp);
    defer fixture.deinit();
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    var environment = try git_command.LocalGitEnvironment.initFromParent(std.testing.allocator, null);
    defer environment.deinit();
    const result = try runOperation(std.testing.allocator, io, .{
        .context = .{ .cwd = work, .environment = &environment },
        .kind = .{ .switch_branch = .{ .expected_branch = "main", .expected_oid = "not-the-current-oid", .target_branch = "feature/topic", .target_oid = fixture.feature_oid } },
    });
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .failed_static => |message| try std.testing.expectEqualStrings("Branch changed before switch; reload and try again", message),
        else => return error.ExpectedStaleSwitchCurrentFailure,
    }
}

test "operations switch branch rejects changed target oid" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const fixture = try setupBranchSwitchFixture(io, &tmp);
    defer fixture.deinit();
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    try runTestGit(io, &.{ "git", "switch", "feature/topic" }, work);
    try work.writeFile(io, .{ .sub_path = "FEATURE.md", .data = "changed\n" });
    try runTestGit(io, &.{ "git", "add", "FEATURE.md" }, work);
    try runTestGit(io, &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "move feature" }, work);
    try runTestGit(io, &.{ "git", "switch", "main" }, work);
    var environment = try git_command.LocalGitEnvironment.initFromParent(std.testing.allocator, null);
    defer environment.deinit();
    const result = try runOperation(std.testing.allocator, io, .{
        .context = .{ .cwd = work, .environment = &environment },
        .kind = .{ .switch_branch = .{ .expected_branch = "main", .expected_oid = fixture.main_oid, .target_branch = "feature/topic", .target_oid = fixture.feature_oid } },
    });
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .failed_static => |message| try std.testing.expectEqualStrings("branch list changed; reopen branch switch and try again", message),
        else => return error.ExpectedSwitchTargetChangedFailure,
    }
}

test "operations switch exact local names and reject special names while preserving local changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const fixture = try setupBranchSwitchFixture(io, &tmp);
    defer fixture.deinit();
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    try work.writeFile(io, .{ .sub_path = "README.md", .data = "staged\n" });
    try runTestGit(io, &.{ "git", "add", "README.md" }, work);
    try work.writeFile(io, .{ .sub_path = "README.md", .data = "unstaged\n" });
    try work.writeFile(io, .{ .sub_path = "local.txt", .data = "untracked\n" });
    var environment = try git_command.LocalGitEnvironment.initFromParent(std.testing.allocator, null);
    defer environment.deinit();
    try runTestGit(io, &.{ "git", "tag", "main" }, work);
    try runTestGit(io, &.{ "git", "tag", "topic" }, work);
    for ([_][]const u8{ "plain", "feature/topic", "topic", "--detach", "-" }) |target| {
        try runTestGit(io, &.{ "git", "switch", "--", "main" }, work);
        const full_ref = try std.fmt.allocPrint(std.testing.allocator, "refs/heads/{s}", .{target});
        defer std.testing.allocator.free(full_ref);
        try runTestGit(io, &.{ "git", "update-ref", full_ref, fixture.feature_oid }, work);
        const unsupported = std.mem.startsWith(u8, target, "-");
        const result = try runOperation(std.testing.allocator, io, .{
            .context = .{ .cwd = work, .environment = &environment },
            .kind = .{ .switch_branch = .{ .expected_branch = "main", .expected_oid = fixture.main_oid, .target_branch = target, .target_oid = fixture.feature_oid } },
        });
        defer result.deinit(std.testing.allocator);
        if (unsupported) {
            try std.testing.expect(result == .failed_static);
            try std.testing.expectEqualStrings("unsupported branch name", result.failed_static);
        } else {
            try std.testing.expect(result == .ok);
        }
        const current = try gitOutputAlloc(io, work, &.{ "git", "symbolic-ref", "HEAD" });
        defer std.testing.allocator.free(current);
        try std.testing.expectEqualStrings(if (unsupported) "refs/heads/main" else full_ref, trimLineEnd(current));
        const staged = try gitOutputAlloc(io, work, &.{ "git", "show", ":README.md" });
        defer std.testing.allocator.free(staged);
        try std.testing.expectEqualStrings("staged\n", staged);
        const unstaged = try work.readFileAlloc(io, "README.md", std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(unstaged);
        try std.testing.expectEqualStrings("unstaged\n", unstaged);
        const untracked = try work.readFileAlloc(io, "local.txt", std.testing.allocator, .limited(1024));
        defer std.testing.allocator.free(untracked);
        try std.testing.expectEqualStrings("untracked\n", untracked);
        const status = try gitOutputAlloc(io, work, &.{ "git", "status", "--porcelain=v1" });
        defer std.testing.allocator.free(status);
        try std.testing.expectEqualStrings("MM README.md\n?? local.txt\n", status);
    }
}

test "operations switch branch preserves local state when Git refuses an overwrite" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |tracked| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const fixture = try setupBranchSwitchFixture(io, &tmp);
        defer fixture.deinit();
        var work = try tmp.dir.openDir(io, "work", .{});
        defer work.close(io);
        if (tracked) {
            try runTestGit(io, &.{ "git", "switch", "feature/topic" }, work);
            try work.writeFile(io, .{ .sub_path = "README.md", .data = "target\n" });
            try runTestGit(io, &.{ "git", "add", "README.md" }, work);
            try runTestGit(io, &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "target overlap" }, work);
            try runTestGit(io, &.{ "git", "switch", "main" }, work);
        }
        const target_oid = try gitOutputAlloc(io, work, &.{ "git", "rev-parse", "refs/heads/feature/topic" });
        defer allocator.free(target_oid);
        const path = if (tracked) "README.md" else "FEATURE.md";
        try work.writeFile(io, .{ .sub_path = path, .data = "local content\n" });
        if (tracked) try runTestGit(io, &.{ "git", "add", "README.md" }, work);
        const before_index = try gitOutputAlloc(io, work, &.{ "git", "write-tree" });
        defer allocator.free(before_index);
        const before_status = try gitOutputAlloc(io, work, &.{ "git", "status", "--porcelain=v1" });
        defer allocator.free(before_status);
        var environment = try git_command.LocalGitEnvironment.initFromParent(allocator, null);
        defer environment.deinit();
        const result = try runOperation(allocator, io, .{
            .context = .{ .cwd = work, .environment = &environment },
            .kind = .{ .switch_branch = .{ .expected_branch = "main", .expected_oid = fixture.main_oid, .target_branch = "feature/topic", .target_oid = trimLineEnd(target_oid) } },
        });
        defer result.deinit(allocator);
        switch (result) {
            .failed => |message| {
                try std.testing.expect(std.mem.indexOf(u8, message, "would be overwritten") != null);
                try std.testing.expect(std.mem.indexOf(u8, message, path) != null);
            },
            else => return error.ExpectedGitOverwriteRefusal,
        }
        const current = try gitOutputAlloc(io, work, &.{ "git", "branch", "--show-current" });
        defer allocator.free(current);
        try std.testing.expectEqualStrings("main", trimLineEnd(current));
        const after_index = try gitOutputAlloc(io, work, &.{ "git", "write-tree" });
        defer allocator.free(after_index);
        try std.testing.expectEqualStrings(before_index, after_index);
        const after_status = try gitOutputAlloc(io, work, &.{ "git", "status", "--porcelain=v1" });
        defer allocator.free(after_status);
        try std.testing.expectEqualStrings(before_status, after_status);
        const content = try work.readFileAlloc(io, path, allocator, .limited(1024));
        defer allocator.free(content);
        try std.testing.expectEqualStrings("local content\n", content);
    }
}

test "operations switch branch does not guess remote-only targets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const fixture = try setupBranchSwitchFixture(io, &tmp);
    defer fixture.deinit();
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    var environment = try git_command.LocalGitEnvironment.initFromParent(std.testing.allocator, null);
    defer environment.deinit();
    const result = try runOperation(std.testing.allocator, io, .{
        .context = .{ .cwd = work, .environment = &environment },
        .kind = .{ .switch_branch = .{ .expected_branch = "main", .expected_oid = fixture.main_oid, .target_branch = "remote-only", .target_oid = fixture.remote_only_oid } },
    });
    defer result.deinit(std.testing.allocator);
    switch (result) {
        .failed_static => |message| try std.testing.expectEqualStrings("branch list changed; reopen branch switch and try again", message),
        else => return error.ExpectedSwitchNoGuessFailure,
    }
    const branch_check = try std.process.run(std.testing.allocator, io, .{
        .argv = &[_][]const u8{ "git", "rev-parse", "--verify", "refs/heads/remote-only" },
        .cwd = .{ .dir = work },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer freeRunResult(std.testing.allocator, branch_check);
    switch (branch_check.term) {
        .exited => |code| try std.testing.expect(code != 0),
        else => {},
    }
}

const BranchSwitchFixture = struct {
    main_oid: []u8,
    feature_oid: []u8,
    remote_only_oid: []u8,

    fn deinit(self: BranchSwitchFixture) void {
        std.testing.allocator.free(self.main_oid);
        std.testing.allocator.free(self.feature_oid);
        std.testing.allocator.free(self.remote_only_oid);
    }
};

fn setupBranchSwitchFixture(io: std.Io, tmp: *std.testing.TmpDir) !BranchSwitchFixture {
    try runTestGit(io, &.{ "git", "init", "--bare", "remote.git" }, tmp.dir);
    try tmp.dir.createDir(io, "work", .default_dir);
    try tmp.dir.createDir(io, "updater", .default_dir);
    var work = try tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    var updater = try tmp.dir.openDir(io, "updater", .{});
    defer updater.close(io);
    const remote_root = try tmp.dir.realPathFileAlloc(io, "remote.git", std.testing.allocator);
    defer std.testing.allocator.free(remote_root);

    try runTestGit(io, &.{ "git", "init", "--initial-branch=main" }, work);
    try runTestGit(io, &.{ "git", "remote", "add", "origin", remote_root }, work);
    try work.writeFile(io, .{ .sub_path = "README.md", .data = "main\n" });
    try runTestGit(io, &.{ "git", "add", "README.md" }, work);
    try runTestGit(io, &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "initial" }, work);
    try runTestGit(io, &.{ "git", "push", "-u", "origin", "main" }, work);
    const main_output = try gitOutputAlloc(io, work, &.{ "git", "rev-parse", "--verify", "HEAD" });
    defer std.testing.allocator.free(main_output);
    const main_oid = try std.testing.allocator.dupe(u8, trimLineEnd(main_output));
    errdefer std.testing.allocator.free(main_oid);

    try runTestGit(io, &.{ "git", "switch", "-c", "feature/topic" }, work);
    try work.writeFile(io, .{ .sub_path = "FEATURE.md", .data = "feature\n" });
    try runTestGit(io, &.{ "git", "add", "FEATURE.md" }, work);
    try runTestGit(io, &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "feature" }, work);
    const feature_output = try gitOutputAlloc(io, work, &.{ "git", "rev-parse", "--verify", "HEAD" });
    defer std.testing.allocator.free(feature_output);
    const feature_oid = try std.testing.allocator.dupe(u8, trimLineEnd(feature_output));
    errdefer std.testing.allocator.free(feature_oid);
    try runTestGit(io, &.{ "git", "switch", "main" }, work);
    try runTestGit(io, &.{ "git", "push", "origin", "feature/topic" }, work);

    try runTestGit(io, &.{ "git", "init", "--initial-branch=main" }, updater);
    try runTestGit(io, &.{ "git", "remote", "add", "origin", remote_root }, updater);
    try runTestGit(io, &.{ "git", "pull", "--ff-only", "origin", "main" }, updater);
    try runTestGit(io, &.{ "git", "switch", "-c", "remote-only" }, updater);
    try updater.writeFile(io, .{ .sub_path = "REMOTE.md", .data = "remote\n" });
    try runTestGit(io, &.{ "git", "add", "REMOTE.md" }, updater);
    try runTestGit(io, &.{ "git", "-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "-m", "remote only" }, updater);
    try runTestGit(io, &.{ "git", "push", "origin", "remote-only" }, updater);
    try runTestGit(io, &.{ "git", "fetch", "origin" }, work);
    const remote_only_output = try gitOutputAlloc(io, work, &.{ "git", "rev-parse", "--verify", "refs/remotes/origin/remote-only" });
    defer std.testing.allocator.free(remote_only_output);
    const remote_only_oid = try std.testing.allocator.dupe(u8, trimLineEnd(remote_only_output));
    errdefer std.testing.allocator.free(remote_only_oid);
    return .{ .main_oid = main_oid, .feature_oid = feature_oid, .remote_only_oid = remote_only_oid };
}

fn runTestGit(io: std.Io, argv: []const []const u8, cwd: std.Io.Dir) !void {
    const result = try std.process.run(std.testing.allocator, io, .{
        .argv = argv,
        .cwd = .{ .dir = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    defer freeRunResult(std.testing.allocator, result);
    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    return error.GitCommandFailed;
}

fn gitOutputAlloc(io: std.Io, cwd: std.Io.Dir, argv: []const []const u8) ![]u8 {
    const result = try std.process.run(std.testing.allocator, io, .{
        .argv = argv,
        .cwd = .{ .dir = cwd },
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    errdefer freeRunResult(std.testing.allocator, result);
    switch (result.term) {
        .exited => |code| if (code == 0) {
            std.testing.allocator.free(result.stderr);
            return result.stdout;
        },
        else => {},
    }
    freeRunResult(std.testing.allocator, result);
    return error.GitCommandFailed;
}

fn freeRunResult(allocator: std.mem.Allocator, result: std.process.RunResult) void {
    allocator.free(result.stdout);
    allocator.free(result.stderr);
}
