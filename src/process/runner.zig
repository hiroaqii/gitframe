const std = @import("std");
const builtin = @import("builtin");

pub const Error = error{
    EmptyArgv,
    StreamTooLong,
    StdoutLimitExceeded,
    StderrLimitExceeded,
    WriteFailed,
} || std.process.SpawnError || std.process.Child.WaitError || std.Io.ConcurrentError || std.Io.File.MultiReader.UnendingError || std.Io.Timeout.Error || std.Io.File.Writer.Error;

pub const Options = struct {
    argv: []const []const u8,
    cwd: std.process.Child.Cwd = .inherit,
    /// Complete child environment. Non-null replaces, rather than augments,
    /// the inherited process environment.
    environ_map: ?*const std.process.Environ.Map = null,
    stdin: []const u8 = &.{},
    stdout_limit: std.Io.Limit = .unlimited,
    stderr_limit: std.Io.Limit = .unlimited,
};

/// Selects whether captured bytes have ordinary or zeroizing ownership.
pub const CaptureMode = enum {
    ordinary,
    sensitive,
};

/// A generation-scoped cancellation signal borrowed for the duration of a
/// controlled process run. Generation zero is reserved as "not canceled".
pub const CancellationView = struct {
    canceled_generation: *const std.atomic.Value(u64),
    generation: u64,

    pub fn requested(self: CancellationView) bool {
        return self.generation != 0 and self.canceled_generation.load(.acquire) == self.generation;
    }
};

/// Bounds one process run with an operation-wide absolute deadline and/or a
/// generation-scoped cancellation view.
pub const ProcessControl = struct {
    deadline: ?std.Io.Clock.Timestamp = null,
    cancellation: ?CancellationView = null,
    /// Only the task which owns the child can observe its Io cancellation.
    task_cancellation: bool = false,
};

/// Captured bytes whose entire allocation is securely cleared before free.
///
/// The storage is represented as a pointer and scalar lengths so generic
/// debug formatting cannot reflect the captured contents.
pub const SensitiveBytes = struct {
    allocator: std.mem.Allocator,
    storage: ?[*]u8,
    len: usize,
    capacity: usize,

    pub fn bytes(self: *const SensitiveBytes) []const u8 {
        const ptr = self.storage orelse return &.{};
        return ptr[0..self.len];
    }

    pub fn deinit(self: *SensitiveBytes) void {
        if (self.storage) |ptr| {
            const allocation = ptr[0..self.capacity];
            std.crypto.secureZero(u8, allocation);
            // Allocator.free poisons memory before calling the allocator
            // vtable. Use rawFree so the final observable write is the secure
            // zeroization above.
            self.allocator.rawFree(allocation, .of(u8), @returnAddress());
        }
        self.storage = null;
        self.len = 0;
        self.capacity = 0;
    }
};

pub const SensitiveResult = struct {
    term: std.process.Child.Term,
    stdout: SensitiveBytes,
    stderr: SensitiveBytes,

    pub fn deinit(self: *SensitiveResult) void {
        self.stdout.deinit();
        self.stderr.deinit();
    }
};

pub const CapturedResult = union(CaptureMode) {
    ordinary: Result,
    sensitive: SensitiveResult,

    pub fn deinit(self: *CapturedResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ordinary => |result| result.deinit(allocator),
            .sensitive => |*result| result.deinit(),
        }
    }
};

pub const ControlledFailure = union(enum) {
    empty_argv,
    unsupported_process_control,
    spawn: anyerror,
    stdin_start: std.Io.ConcurrentError,
    control_start: std.Io.ConcurrentError,
    capture: anyerror,
    terminate: anyerror,
    wait: anyerror,

    pub fn errorName(self: ControlledFailure) []const u8 {
        return switch (self) {
            .empty_argv => "EmptyArgv",
            .unsupported_process_control => "UnsupportedProcessControl",
            inline .spawn, .stdin_start, .control_start, .capture, .terminate, .wait => |err| {
                return @errorName(err);
            },
        };
    }
};

/// Whether a child was spawned before cancellation or timeout was accepted.
pub const SpawnPhase = enum { not_started, started };

/// A controlled run returns captured output only when the direct child
/// completes before cancellation or timeout is accepted.
pub const ControlledResult = union(enum) {
    completed: CapturedResult,
    /// Preserve both the failed write and the child's own diagnostic, even on exit 0.
    stdin_failed: struct { err: anyerror, result: CapturedResult },
    canceled: SpawnPhase,
    timed_out: SpawnPhase,
    failed: ControlledFailure,

    pub fn deinit(self: *ControlledResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .completed => |*result| result.deinit(allocator),
            .stdin_failed => |*failure| failure.result.deinit(allocator),
            .canceled, .timed_out, .failed => {},
        }
        self.* = .{ .failed = .empty_argv };
    }
};

pub const Result = struct {
    term: std.process.Child.Term,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: Result, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub const StdinFailure = struct {
    err: anyerror,
    result: Result,

    pub fn takeResult(self: *StdinFailure) Result {
        const result = self.result;
        self.result.stdout = &.{};
        self.result.stderr = &.{};
        return result;
    }
};

pub const Failure = union(enum) {
    empty_argv,
    spawn: anyerror,
    stdin_start: std.Io.ConcurrentError,
    stdin: StdinFailure,
    capture: anyerror,
    wait: anyerror,

    pub fn deinit(self: *Failure, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .stdin => |*failure| failure.result.deinit(allocator),
            else => {},
        }
        self.* = .empty_argv;
    }

    pub fn errorName(self: Failure) []const u8 {
        return switch (self) {
            .empty_argv => "EmptyArgv",
            .stdin => |failure| @errorName(failure.err),
            inline .spawn, .stdin_start, .capture, .wait => |err| @errorName(err),
        };
    }

    pub fn toError(self: Failure) Error {
        return switch (self) {
            .empty_argv => error.EmptyArgv,
            .stdin => |failure| @errorCast(failure.err),
            inline .spawn, .stdin_start, .capture, .wait => |err| @errorCast(err),
        };
    }
};

pub const DetailedResult = union(enum) {
    ok: Result,
    failed: Failure,

    pub fn deinit(self: *DetailedResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .ok => |result| result.deinit(allocator),
            .failed => |*failure| failure.deinit(allocator),
        }
        self.* = .{ .failed = .empty_argv };
    }
};

/// Captured process result which preserves which bounded output stream crossed
/// its limit. Overflow never exposes partial bytes; all other lifecycle and IO
/// failures retain the existing detailed failure ownership.
pub const BoundedCaptureResult = union(enum) {
    completed: Result,
    stdout_limit_exceeded,
    stderr_limit_exceeded,
    failed: Failure,

    pub fn deinit(self: *BoundedCaptureResult, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .completed => |result| result.deinit(allocator),
            .failed => |*failure| failure.deinit(allocator),
            .stdout_limit_exceeded, .stderr_limit_exceeded => {},
        }
        self.* = .{ .failed = .empty_argv };
    }
};

const FailurePhase = enum {
    capture,
    wait,
    stdin,
};

fn primaryFailurePhase(capture_error: ?anyerror, wait_error: ?anyerror, stdin_error: ?anyerror) ?FailurePhase {
    if (capture_error != null) return .capture;
    if (wait_error != null) return .wait;
    if (stdin_error != null) return .stdin;
    return null;
}

fn failureWithoutResult(capture_error: ?anyerror, wait_error: ?anyerror, stdin_error: ?anyerror) Failure {
    return switch (primaryFailurePhase(capture_error, wait_error, stdin_error).?) {
        .capture => .{ .capture = capture_error.? },
        .wait => .{ .wait = wait_error.? },
        .stdin => unreachable,
    };
}

/// Run a child process with structured argv and captured stdout/stderr, without stdin.
pub fn runCaptured(allocator: std.mem.Allocator, io: std.Io, options: Options) Error!Result {
    var captured_options = options;
    captured_options.stdin = &.{};
    return runWithStdin(allocator, io, captured_options);
}

/// Bounded counterpart to `runCaptured` which keeps stdout and stderr limit
/// terminals distinct for domains whose public failure taxonomy depends on
/// the overflowing stream.
pub fn runCapturedBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
) std.mem.Allocator.Error!BoundedCaptureResult {
    var captured_options = options;
    captured_options.stdin = &.{};
    return runWithStdinBounded(allocator, io, captured_options);
}

/// Run a child process with structured argv and captured stdout/stderr.
///
/// Git commands use this runner so process ownership,
/// stdin handling, output caps, and child cleanup stay in one place.
pub fn runWithStdin(allocator: std.mem.Allocator, io: std.Io, options: Options) Error!Result {
    const detailed = try runWithStdinDetailed(allocator, io, options);
    return resultFromDetailed(allocator, detailed);
}

/// Bounded counterpart to `runWithStdin`. The implementation shares the same
/// spawn, pump, capture, kill/reap, and allocation owner as the legacy API.
pub fn runWithStdinBounded(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
) std.mem.Allocator.Error!BoundedCaptureResult {
    const detailed = try runWithStdinDetailedInternal(allocator, io, options, .distinct);
    return switch (detailed) {
        .ok => |result| .{ .completed = result },
        .failed => |failure| switch (failure) {
            .capture => |err| if (err == error.StdoutLimitExceeded)
                .stdout_limit_exceeded
            else if (err == error.StderrLimitExceeded)
                .stderr_limit_exceeded
            else
                .{ .failed = failure },
            else => .{ .failed = failure },
        },
    };
}

fn resultFromDetailed(allocator: std.mem.Allocator, detailed: DetailedResult) Error!Result {
    return switch (detailed) {
        .ok => |result| result,
        .failed => |failure_value| {
            var failure = failure_value;
            defer failure.deinit(allocator);
            if (failure == .capture and
                (failure.capture == error.StdoutLimitExceeded or failure.capture == error.StderrLimitExceeded))
            {
                return error.StreamTooLong;
            }
            return failure.toError();
        },
    };
}

/// Same process runner as `runWithStdin`, but preserves the failure phase.
///
/// Consumers which need failure evidence use this to distinguish "could not
/// start command" from "command started, but runner IO/capture/wait failed".
pub fn runWithStdinDetailed(allocator: std.mem.Allocator, io: std.Io, options: Options) std.mem.Allocator.Error!DetailedResult {
    return runWithStdinDetailedInternal(allocator, io, options, .coalesced);
}

const LimitClassification = enum { coalesced, distinct };

fn runWithStdinDetailedInternal(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    limit_classification: LimitClassification,
) std.mem.Allocator.Error!DetailedResult {
    if (options.argv.len == 0) return .{ .failed = .empty_argv };

    var child = std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
    }) catch |err| return .{ .failed = .{ .spawn = err } };
    var child_waited = false;
    var stdin_future: ?std.Io.Future(?anyerror) = null;
    defer {
        if (!child_waited) child.kill(io);
        if (stdin_future) |*future| _ = future.cancel(io);
    }

    const stdin_file = child.stdin.?;
    child.stdin = null;
    var stdin_error: ?anyerror = null;
    if (options.stdin.len == 0) {
        stdin_file.close(io);
    } else {
        stdin_future = io.concurrent(pumpStdin, .{ stdin_file, io, options.stdin }) catch |err| {
            // Keep stdin open until the child is reaped so admission failure
            // cannot look like a normal EOF to the command.
            child.kill(io);
            child_waited = true;
            stdin_file.close(io);
            return .{ .failed = .{ .stdin_start = err } };
        };
    }

    var multi_reader_buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var multi_reader: std.Io.File.MultiReader = undefined;
    multi_reader.init(allocator, io, multi_reader_buffer.toStreams(), &.{ child.stdout.?, child.stderr.? });
    defer multi_reader.deinit();

    const stdout_reader = multi_reader.reader(0);
    const stderr_reader = multi_reader.reader(1);
    var capture_error: ?anyerror = null;
    while (multi_reader.fill(64, .none)) |_| {
        if (options.stdout_limit.toInt()) |limit| {
            if (stdout_reader.buffered().len > limit) {
                capture_error = if (limit_classification == .distinct)
                    error.StdoutLimitExceeded
                else
                    error.StreamTooLong;
                break;
            }
        }
        if (options.stderr_limit.toInt()) |limit| {
            if (stderr_reader.buffered().len > limit) {
                capture_error = if (limit_classification == .distinct)
                    error.StderrLimitExceeded
                else
                    error.StreamTooLong;
                break;
            }
        }
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => |e| capture_error = e,
    }

    if (capture_error == null) {
        multi_reader.checkAnyError() catch |err| {
            capture_error = err;
        };
    }
    if (capture_error) |err| {
        return .{ .failed = failureWithoutResult(err, null, stdin_error) };
    }

    if (stdin_future) |*future| {
        stdin_error = future.await(io);
        stdin_future = null;
    }

    const term = child.wait(io) catch |err| {
        return .{ .failed = failureWithoutResult(null, err, stdin_error) };
    };
    child_waited = true;
    const stdout = try multi_reader.toOwnedSlice(0);
    errdefer allocator.free(stdout);
    const stderr = try multi_reader.toOwnedSlice(1);
    const result: Result = .{ .term = term, .stdout = stdout, .stderr = stderr };
    if (stdin_error) |err| {
        std.debug.assert(primaryFailurePhase(null, null, err).? == .stdin);
        return .{ .failed = .{ .stdin = .{ .err = err, .result = result } } };
    }
    return .{ .ok = result };
}

fn pumpStdin(file: std.Io.File, io: std.Io, stdin: []const u8) ?anyerror {
    defer file.close(io);

    var write_buffer: [4096]u8 = undefined;
    var writer = file.writerStreaming(io, &write_buffer);
    writer.interface.writeAll(stdin) catch |err| return writer.err orelse err;
    writer.interface.flush() catch |err| return writer.err orelse err;
    return null;
}

const ControlTerminal = enum {
    canceled,
    timed_out,

    fn result(self: ControlTerminal, phase: SpawnPhase) ControlledResult {
        return switch (self) {
            .canceled => .{ .canceled = phase },
            .timed_out => .{ .timed_out = phase },
        };
    }
};

const ControlledTestHooks = struct {
    terminate_grace: std.Io.Duration = .fromSeconds(1),
    wait_failure_after_reap: ?anyerror = null,
    group_signal_failure: ?anyerror = null,
    fail_group_observation: bool = false,
    lifecycle_audit: ?*ControlledLifecycleAudit = null,
    ready_race: ?*ControlledReadyRace = null,
    synchronize_final_signal_after_child_exit: bool = false,
};

const ControlledLifecycleAudit = struct {
    signal_attempts: usize = 0,
    signal_attempts_after_reap: usize = 0,
    wait_calls: usize = 0,
    reaps: usize = 0,
    signal_attempts_after_child_exit: usize = 0,
    child_exit_observed: std.atomic.Value(bool) = .init(false),
};

const ControlledReadyRace = struct {
    canceled_generation: *std.atomic.Value(u64),
    generation: u64,
    child_observed: std.atomic.Value(bool) = .init(false),
    control_observed: std.atomic.Value(bool) = .init(false),
};

const WaitPhaseResult = union(enum) {
    completed: std.process.Child.Term,
    stopped: ControlTerminal,
    failed: ControlledFailure,
};

const ChildReadyResult = anyerror!void;
const ControlWatchResult = std.Io.Cancelable!ControlTerminal;
const WaitEvent = union(enum) {
    child_ready: ChildReadyResult,
    control: ControlWatchResult,
};

const DarwinWaitId = struct {
    extern "c" fn waitid(id_type: c_uint, id: u32, info: *std.c.siginfo_t, options: c_int) c_int;
};

const DarwinProcessInfo = if (builtin.os.tag == .macos) @import("native_c") else struct {};

const ZeroizingAllocator = struct {
    child: std.mem.Allocator,

    fn allocator(self: *ZeroizingAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ZeroizingAllocator = @ptrCast(@alignCast(context));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        _ = context;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return false;
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        _ = context;
        _ = memory;
        _ = alignment;
        _ = new_len;
        _ = ret_addr;
        return null;
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ZeroizingAllocator = @ptrCast(@alignCast(context));
        std.crypto.secureZero(u8, memory);
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn supportsControlledProcessGroups() bool {
    return switch (builtin.os.tag) {
        .linux, .macos => true,
        else => false,
    };
}

/// Keep spawn, pipe ownership, termination and the destructive wait protected.
/// Re-arm only a cancellation actually consumed by the owning task. The task
/// can still need to execute another command after this call.
fn pollOwner(io: std.Io, control: ProcessControl) ?ControlTerminal {
    if (control.task_cancellation) {
        const protection = io.swapCancelProtection(.unblocked);
        defer _ = io.swapCancelProtection(protection);
        io.checkCancel() catch {
            io.recancel();
            return .canceled;
        };
    }
    return pollControl(io, control);
}

fn pollControl(io: std.Io, control: ProcessControl) ?ControlTerminal {
    if (control.cancellation) |cancellation| {
        if (cancellation.requested()) return .canceled;
    }
    if (control.deadline) |deadline| {
        const now = std.Io.Clock.Timestamp.now(io, deadline.clock);
        if (deadline.compare(.lte, now)) return .timed_out;
    }
    return null;
}

fn captureTimeout(io: std.Io, control: ProcessControl) std.Io.Timeout {
    if (control.task_cancellation or control.cancellation != null) {
        return controlledPollTimeout(io, control);
    }
    return if (control.deadline) |deadline| .{ .deadline = deadline } else .none;
}

fn watchControl(io: std.Io, control: ProcessControl, hooks: ControlledTestHooks) ControlWatchResult {
    while (true) {
        if (pollControl(io, control)) |terminal| {
            if (hooks.ready_race) |race| {
                race.control_observed.store(true, .release);
                while (!race.child_observed.load(.acquire)) {
                    try io.sleep(.fromMilliseconds(1), .awake);
                }
                // Let the non-reaping child observer publish its event first.
                // This test-only barrier proves the real concurrent boundary
                // without depending on scheduler timing.
                try io.sleep(.fromMilliseconds(10), .awake);
            }
            return terminal;
        }
        try captureTimeout(io, control).sleep(io);
    }
}

fn childExitedWithoutReaping(pid: std.posix.pid_t) anyerror!bool {
    return switch (builtin.os.tag) {
        .linux => linux: {
            const linux_os = std.os.linux;
            var info: linux_os.siginfo_t = std.mem.zeroes(linux_os.siginfo_t);
            while (true) switch (linux_os.errno(linux_os.waitid(
                .PID,
                pid,
                &info,
                linux_os.W.EXITED | linux_os.W.NOWAIT | linux_os.W.NOHANG,
                null,
            ))) {
                .SUCCESS => break :linux info.fields.common.first.piduid.pid != 0,
                .INTR => continue,
                .CHILD => return error.ChildAlreadyReaped,
                else => |err| return std.posix.unexpectedErrno(err),
            };
        },
        .macos => darwin: {
            var info: std.c.siginfo_t = std.mem.zeroes(std.c.siginfo_t);
            while (true) switch (std.c.errno(DarwinWaitId.waitid(
                1, // P_PID
                @intCast(pid),
                &info,
                0x00000001 | // WNOHANG
                    0x00000004 | // WEXITED
                    0x00000020, // WNOWAIT
            ))) {
                .SUCCESS => break :darwin info.pid != 0,
                .INTR => continue,
                .CHILD => return error.ChildAlreadyReaped,
                else => |err| return std.posix.unexpectedErrno(err),
            };
        },
        else => unreachable,
    };
}

fn recordChildExitObserved(hooks: ControlledTestHooks) void {
    if (hooks.lifecycle_audit) |audit| audit.child_exit_observed.store(true, .release);
}

fn observeChildExit(
    io: std.Io,
    pid: std.posix.pid_t,
    hooks: ControlledTestHooks,
) ChildReadyResult {
    while (!try childExitedWithoutReaping(pid)) {
        try io.sleep(.fromMilliseconds(8), .awake);
    }
    if (hooks.lifecycle_audit) |audit| audit.child_exit_observed.store(true, .release);
    if (hooks.ready_race) |race| {
        race.canceled_generation.store(race.generation, .release);
        race.child_observed.store(true, .release);
        while (!race.control_observed.load(.acquire)) {
            try io.sleep(.fromMilliseconds(1), .awake);
        }
    }
}

fn childReadyResultFromEvents(events: []const WaitEvent) ?ChildReadyResult {
    for (events) |event| switch (event) {
        .child_ready => |result| return result,
        .control => {},
    };
    return null;
}

fn controlResultFromEvents(events: []const WaitEvent) ?ControlWatchResult {
    for (events) |event| switch (event) {
        .child_ready => {},
        .control => |result| return result,
    };
    return null;
}

fn recordSignalAttempt(child: *const std.process.Child, hooks: ControlledTestHooks) void {
    if (hooks.lifecycle_audit) |audit| {
        audit.signal_attempts += 1;
        if (child.id == null) audit.signal_attempts_after_reap += 1;
        if (audit.child_exit_observed.load(.acquire)) audit.signal_attempts_after_child_exit += 1;
    }
}

fn signalProcessGroup(
    child: *const std.process.Child,
    pid: std.posix.pid_t,
    signal: std.posix.SIG,
    hooks: ControlledTestHooks,
) ?anyerror {
    std.debug.assert(child.id != null and child.id.? == pid);
    recordSignalAttempt(child, hooks);
    const signal_error = hooks.group_signal_failure orelse failed: {
        std.posix.kill(-pid, signal) catch |err| break :failed err;
        return null;
    };
    if (signal_error == error.ProcessNotFound) return null;
    if (builtin.os.tag == .macos and signal_error == error.PermissionDenied and
        darwinProcessGroupExiting(pid, std.heap.page_allocator, &std.c.sysctl)) return null;
    return signal_error;
}

/// Darwin's group kill can return EPERM when every member is already exiting
/// or a zombie. A leader's waitid result alone cannot establish this: a live
/// descendant may remain, and P_WEXIT precedes waitid's completion observation.
/// Never use partial or failed queries to suppress a real permission failure.
fn darwinProcessGroupExiting(
    pid: std.posix.pid_t,
    allocator: std.mem.Allocator,
    query: *const @TypeOf(std.c.sysctl),
) bool {
    return (darwinGroupState(pid, allocator, query) orelse .running) != .running;
}

const GroupState = enum { running, exiting, terminal };

fn darwinGroupState(
    pid: std.posix.pid_t,
    allocator: std.mem.Allocator,
    query: *const @TypeOf(std.c.sysctl),
) ?GroupState {
    const c = DarwinProcessInfo;
    const mib = [_]c_int{ c.CTL_KERN, c.KERN_PROC, c.KERN_PROC_PGRP, pid };
    const max_bytes = 4 * 1024 * 1024;
    for (0..3) |_| {
        var size: usize = 0;
        switch (std.c.errno(query(&mib, mib.len, null, &size, null, 0))) {
            .SUCCESS => {},
            .INTR, .NOMEM => continue,
            else => return null,
        }
        if (size > max_bytes or size % @sizeOf(c.struct_kinfo_proc) != 0) return null;
        // Even a zero size query needs a non-null data buffer for a fresh,
        // complete snapshot rather than another size-only observation.
        const count = @max(1, size / @sizeOf(c.struct_kinfo_proc));
        const members = allocator.alloc(c.struct_kinfo_proc, count) catch return null;
        defer allocator.free(members);
        size = std.mem.sliceAsBytes(members).len;
        switch (std.c.errno(query(&mib, mib.len, members.ptr, &size, null, 0))) {
            .SUCCESS => {},
            .INTR, .NOMEM => continue,
            else => return null,
        }
        const stride = @sizeOf(c.struct_kinfo_proc);
        if (size > std.mem.sliceAsBytes(members).len or size % stride != 0) return null;
        var state: GroupState = .terminal;
        for (members[0 .. size / stride]) |member| {
            if (member.kp_proc.p_pid <= 0 or member.kp_eproc.e_pgid != pid) return null;
            if (member.kp_proc.p_stat == c.SZOMB) continue;
            if (member.kp_proc.p_flag & c.P_WEXIT == 0) return .running;
            state = .exiting;
        }
        return state;
    }
    return null;
}

fn groupTerminal(io: std.Io, pid: std.posix.pid_t, hooks: ControlledTestHooks) !bool {
    std.debug.assert(pid > 0);
    if (hooks.fail_group_observation) return error.GroupTerminationUnconfirmed;
    switch (builtin.os.tag) {
        .linux => return @import("linux_group.zig").terminal(io, pid) catch
            return error.GroupTerminationUnconfirmed,
        .macos => {
            const state = darwinGroupState(pid, std.heap.page_allocator, &std.c.sysctl) orelse
                return error.GroupTerminationUnconfirmed;
            return state == .terminal;
        },
        else => unreachable,
    }
}

/// SIGKILL is asynchronous. Keep the leader waitable, pinning the group
/// identity until there are no more live members. This budget is exclusively
/// for cleanup and never limits the duration of a local Git operation.
fn confirmGroupTermination(io: std.Io, pid: std.posix.pid_t, hooks: ControlledTestHooks) !void {
    const budget_ms = 200;
    const limit = std.Io.Clock.Timestamp.fromNow(io, .{
        .clock = .awake,
        .raw = .fromMilliseconds(budget_ms),
    });
    for (0..budget_ms + 1) |_| {
        // Membership can change during a scan. Only a complete subsequent
        // snapshot can turn an observation failure into confirmed termination.
        if (groupTerminal(io, pid, hooks) catch false) return;
        if (limit.compare(.lte, .now(io, .awake))) break;
        io.sleep(.fromMilliseconds(1), .awake) catch unreachable;
    }
    return error.GroupTerminationUnconfirmed;
}

fn signalDirectChild(
    child: *const std.process.Child,
    pid: std.posix.pid_t,
    signal: std.posix.SIG,
    hooks: ControlledTestHooks,
) ?anyerror {
    recordSignalAttempt(child, hooks);
    std.posix.kill(pid, signal) catch |err| switch (err) {
        error.ProcessNotFound => return null,
        else => |signal_error| return signal_error,
    };
    return null;
}

fn beginGroupTermination(
    child: *const std.process.Child,
    pid: std.posix.pid_t,
    hooks: ControlledTestHooks,
) ?anyerror {
    return signalProcessGroup(child, pid, .TERM, hooks);
}

fn finishGroupTermination(
    child: *const std.process.Child,
    pid: std.posix.pid_t,
    hooks: ControlledTestHooks,
) ?anyerror {
    const group_error = signalProcessGroup(child, pid, .KILL, hooks);
    if (signalDirectChild(child, pid, .KILL, hooks)) |direct_error| {
        if (group_error == null) return direct_error;
    }
    return group_error;
}

fn reapChild(
    child: *std.process.Child,
    io: std.Io,
    hooks: ControlledTestHooks,
) anyerror!std.process.Child.Term {
    if (hooks.lifecycle_audit) |audit| audit.wait_calls += 1;
    std.debug.assert(child.id != null);
    const term = try child.wait(io);
    std.debug.assert(child.id == null);
    if (hooks.lifecycle_audit) |audit| audit.reaps += 1;
    if (hooks.wait_failure_after_reap) |err| return err;
    return term;
}

fn synchronizeFinalSignal(io: std.Io, hooks: ControlledTestHooks) void {
    if (!hooks.synchronize_final_signal_after_child_exit) return;
    const audit = hooks.lifecycle_audit orelse return;
    for (0..1000) |_| {
        if (audit.child_exit_observed.load(.acquire)) return;
        io.sleep(.fromMilliseconds(1), .awake) catch unreachable;
    }
}

fn terminateGroup(
    child: *const std.process.Child,
    io: std.Io,
    pid: std.posix.pid_t,
    hooks: ControlledTestHooks,
) ?anyerror {
    std.debug.assert(child.id.? == pid and pid > 0);
    const term_failure = beginGroupTermination(child, pid, hooks);
    io.sleep(hooks.terminate_grace, .awake) catch unreachable;
    synchronizeFinalSignal(io, hooks);
    const kill_failure = finishGroupTermination(child, pid, hooks);
    confirmGroupTermination(io, pid, hooks) catch |err| return err;
    return term_failure orelse kill_failure;
}

fn terminateGroupAndReap(
    child: *std.process.Child,
    io: std.Io,
    pid: std.posix.pid_t,
    hooks: ControlledTestHooks,
) ?ControlledFailure {
    const terminate_error = terminateGroup(child, io, pid, hooks);
    return reapTerminatedChild(child, io, hooks, terminate_error);
}

fn reapTerminatedChild(
    child: *std.process.Child,
    io: std.Io,
    hooks: ControlledTestHooks,
    terminate_error: ?anyerror,
) ?ControlledFailure {
    _ = reapChild(child, io, hooks) catch |err| return .{ .wait = err };
    if (terminate_error) |err| return .{ .terminate = err };
    return null;
}

fn waitForControlledChild(
    child: *std.process.Child,
    io: std.Io,
    pid: std.posix.pid_t,
    control: ProcessControl,
    hooks: ControlledTestHooks,
) WaitPhaseResult {
    if (control.deadline == null and control.cancellation == null) {
        const term = reapChild(child, io, hooks) catch |err| return .{ .failed = .{ .wait = err } };
        return .{ .completed = term };
    }

    var event_storage: [2]WaitEvent = undefined;
    var select: std.Io.Select(WaitEvent) = .init(io, &event_storage);
    select.concurrent(.control, watchControl, .{ io, control, hooks }) catch |err| {
        if (terminateGroupAndReap(child, io, pid, hooks)) |cleanup_failure| {
            return .{ .failed = cleanup_failure };
        }
        return .{ .failed = .{ .control_start = err } };
    };
    select.concurrent(.child_ready, observeChildExit, .{ io, pid, hooks }) catch |err| {
        select.cancelDiscard();
        if (terminateGroupAndReap(child, io, pid, hooks)) |cleanup_failure| {
            return .{ .failed = cleanup_failure };
        }
        return .{ .failed = .{ .control_start = err } };
    };
    defer select.cancelDiscard();

    var ready: [2]WaitEvent = undefined;
    const ready_len = select.awaitMany(&ready, 1) catch unreachable;

    // A non-reaping direct-child observation already present in the same
    // ready batch wins the completion/control race. Cancel the watcher before
    // the single destructive wait so no signal can follow identity release.
    if (childReadyResultFromEvents(ready[0..ready_len])) |child_ready_result| {
        _ = child_ready_result catch |err| {
            if (terminateGroupAndReap(child, io, pid, hooks)) |cleanup_failure| {
                return .{ .failed = cleanup_failure };
            }
            return .{ .failed = .{ .wait = err } };
        };
        select.cancelDiscard();
        const term = reapChild(child, io, hooks) catch |err| return .{ .failed = .{ .wait = err } };
        return .{ .completed = term };
    }

    const control_result = controlResultFromEvents(ready[0..ready_len]).?;
    const terminal = control_result catch unreachable;
    // The observer uses WNOWAIT. Retain the leader as the PID/PGID anchor
    // through the final signals and the group observation.
    const terminate_error = terminateGroup(child, io, pid, hooks);
    select.cancelDiscard();
    if (reapTerminatedChild(child, io, hooks, terminate_error)) |problem| {
        return .{ .failed = problem };
    }
    return .{ .stopped = terminal };
}

fn takeSensitiveBytes(multi_reader: *std.Io.File.MultiReader, index: usize, allocator: std.mem.Allocator) SensitiveBytes {
    const reader = multi_reader.reader(index);
    std.debug.assert(reader.seek == 0);
    const allocation = reader.buffer;
    const result: SensitiveBytes = .{
        .allocator = allocator,
        .storage = if (allocation.len == 0) null else allocation.ptr,
        .len = reader.end,
        .capacity = allocation.len,
    };
    reader.buffer = &.{};
    reader.seek = 0;
    reader.end = 0;
    return result;
}

fn finishControlledCapture(
    allocator: std.mem.Allocator,
    multi_reader: *std.Io.File.MultiReader,
    capture_mode: CaptureMode,
    term: std.process.Child.Term,
) ControlledResult {
    return switch (capture_mode) {
        .ordinary => ordinary: {
            const stdout = multi_reader.toOwnedSlice(0) catch |err| {
                break :ordinary .{ .failed = .{ .capture = err } };
            };
            const stderr = multi_reader.toOwnedSlice(1) catch |err| {
                allocator.free(stdout);
                break :ordinary .{ .failed = .{ .capture = err } };
            };
            break :ordinary .{ .completed = .{ .ordinary = .{
                .term = term,
                .stdout = stdout,
                .stderr = stderr,
            } } };
        },
        .sensitive => .{ .completed = .{ .sensitive = .{
            .term = term,
            .stdout = takeSensitiveBytes(multi_reader, 0, allocator),
            .stderr = takeSensitiveBytes(multi_reader, 1, allocator),
        } } },
    };
}

fn controlledPollTimeout(io: std.Io, control: ProcessControl) std.Io.Timeout {
    const poll_deadline = std.Io.Clock.Timestamp.fromNow(io, .{
        .raw = .fromMilliseconds(8),
        .clock = if (control.deadline) |deadline| deadline.clock else std.Io.Clock.awake,
    });
    if (control.deadline) |deadline| {
        if (deadline.compare(.lte, poll_deadline)) return .{ .deadline = deadline };
    }
    return .{ .deadline = poll_deadline };
}

fn controlledLimitError(
    multi_reader: *std.Io.File.MultiReader,
    options: Options,
) ?anyerror {
    if (options.stdout_limit.toInt()) |limit| {
        if (multi_reader.reader(0).buffered().len > limit) return error.StdoutLimitExceeded;
    }
    if (options.stderr_limit.toInt()) |limit| {
        if (multi_reader.reader(1).buffered().len > limit) return error.StderrLimitExceeded;
    }
    return null;
}

fn drainControlledPipes(
    multi_reader: *std.Io.File.MultiReader,
    io: std.Io,
    options: Options,
) ?anyerror {
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{
        .raw = .fromSeconds(2),
        .clock = .awake,
    });
    while (true) {
        multi_reader.fill(64, .{ .deadline = deadline }) catch |err| switch (err) {
            error.EndOfStream => {
                multi_reader.checkAnyError() catch |failure| return failure;
                return controlledLimitError(multi_reader, options);
            },
            else => return err,
        };
        if (controlledLimitError(multi_reader, options)) |err| return err;
    }
}

/// The local command boundary always honors the owner task's cancellation.
/// Empty input is immediate EOF. Keep the two stream limits distinct so the
/// repository domain can decide whether to coalesce them.
pub fn runLocal(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    cancellation: ?CancellationView,
) ControlledResult {
    return runControlled(allocator, io, options, .{
        .control = .{ .task_cancellation = true, .cancellation = cancellation },
        .pump = options.stdin.len != 0,
    });
}

pub fn runWithStdinControlled(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    capture_mode: CaptureMode,
    control: ProcessControl,
) ControlledResult {
    return runWithStdinControlledInternal(allocator, io, options, capture_mode, control, .{});
}

fn runWithStdinControlledInternal(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    capture_mode: CaptureMode,
    control: ProcessControl,
    hooks: ControlledTestHooks,
) ControlledResult {
    return runControlled(allocator, io, options, .{
        .control = control,
        .mode = capture_mode,
        .pump = true,
        .hooks = hooks,
    });
}

pub fn runCapturedControlled(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    capture_mode: CaptureMode,
    control: ProcessControl,
) ControlledResult {
    return runCapturedControlledInternal(allocator, io, options, capture_mode, control, .{});
}

fn runCapturedControlledInternal(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    capture_mode: CaptureMode,
    control: ProcessControl,
    hooks: ControlledTestHooks,
) ControlledResult {
    return runControlled(allocator, io, options, .{
        .control = control,
        .mode = capture_mode,
        .limits = .coalesced,
        .hooks = hooks,
    });
}

const CapturePolicy = struct {
    control: ProcessControl,
    mode: CaptureMode = .ordinary,
    pump: bool = false,
    limits: LimitClassification = .distinct,
    hooks: ControlledTestHooks = .{},
};

fn runControlled(
    allocator: std.mem.Allocator,
    io: std.Io,
    options: Options,
    policy: CapturePolicy,
) ControlledResult {
    if (options.argv.len == 0) return .{ .failed = .empty_argv };
    if (comptime !supportsControlledProcessGroups()) {
        return .{ .failed = .unsupported_process_control };
    }

    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    if (pollOwner(io, policy.control)) |stop| return stop.result(.not_started);

    var child = std.process.spawn(io, .{
        .argv = options.argv,
        .cwd = options.cwd,
        .environ_map = options.environ_map,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }) catch |err| return .{ .failed = .{ .spawn = err } };

    var zeroizing: ZeroizingAllocator = .{ .child = allocator };
    const capture_allocator = switch (policy.mode) {
        .ordinary => allocator,
        .sensitive => zeroizing.allocator(),
    };
    var buffer: std.Io.File.MultiReader.Buffer(2) = undefined;
    var reader: std.Io.File.MultiReader = undefined;
    const files = [_]std.Io.File{ child.stdout.?, child.stderr.? };
    reader.init(capture_allocator, io, buffer.toStreams(), &files);
    defer reader.deinit();

    const input = child.stdin.?;
    var writer: ?std.Io.Future(?anyerror) = null;
    if (policy.pump and options.stdin.len > 0) {
        writer = io.concurrent(pumpStdin, .{ input, io, options.stdin }) catch |err| {
            // Keep the input open through termination: an admission failure
            // must not deliver a successful empty document to the command.
            if (terminateGroupAndReap(&child, io, child.id.?, policy.hooks)) |failure| {
                return .{ .failed = failure };
            }
            return .{ .failed = .{ .stdin_start = err } };
        };
    } else input.close(io);
    child.stdin = null;

    return finishCommand(allocator, io, &child, &reader, options, policy, &writer);
}

const Observation = union(enum) {
    pipes_closed,
    leader_ready,
    stopped: ControlTerminal,
    failed: ControlledFailure,
};

fn observeOutput(
    io: std.Io,
    pid: std.posix.pid_t,
    reader: *std.Io.File.MultiReader,
    options: Options,
    policy: CapturePolicy,
) Observation {
    const control = policy.control;
    reader.checkAnyError() catch |err| return .{ .failed = .{ .capture = err } };
    while (true) {
        if (policy.pump) {
            const exited = childExitedWithoutReaping(pid) catch |err|
                return .{ .failed = .{ .wait = err } };
            if (exited) return .leader_ready;
        }
        const timeout = if (policy.pump)
            controlledPollTimeout(io, control)
        else
            captureTimeout(io, control);
        var eof = false;
        reader.fill(64, timeout) catch |err| switch (err) {
            error.Timeout => {},
            error.EndOfStream => eof = true,
            else => return .{ .failed = .{ .capture = err } },
        };
        reader.checkAnyError() catch |err| return .{ .failed = .{ .capture = err } };
        if (controlledLimitError(reader, options)) |err| {
            const overflow = if (policy.limits == .distinct) err else error.StreamTooLong;
            return .{ .failed = .{ .capture = overflow } };
        }
        if (eof) {
            if (policy.pump or control.task_cancellation) return waitAfterEof(io, pid, policy);
            return .pipes_closed;
        }
        if (pollOwner(io, control)) |stop| {
            // Remote capture includes EOF: a helper can still own the output
            // after the Git leader exits. Do not report a stopped fetch as OK.
            if (!policy.pump and !control.task_cancellation) return .{ .stopped = stop };
            return arbitrateStop(pid, stop);
        }
    }
}

// The caller owns the task cancellation signal. A watcher's Io cancellation
// belongs to that watcher, so local commands wait on the owner after EOF.
fn waitAfterEof(io: std.Io, pid: std.posix.pid_t, policy: CapturePolicy) Observation {
    while (true) {
        const exited = childExitedWithoutReaping(pid) catch |err|
            return .{ .failed = .{ .wait = err } };
        if (exited) return if (policy.pump) .leader_ready else .pipes_closed;
        if (pollOwner(io, policy.control)) |stop| return arbitrateStop(pid, stop);
        io.sleep(.fromMilliseconds(1), .awake) catch unreachable;
    }
}

fn arbitrateStop(pid: std.posix.pid_t, stop: ControlTerminal) Observation {
    // An already observable exit wins, even if a descendant holds the pipes.
    const exited = childExitedWithoutReaping(pid) catch |err|
        return .{ .failed = .{ .wait = err } };
    return if (exited) .leader_ready else .{ .stopped = stop };
}

fn finishCommand(
    allocator: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    reader: *std.Io.File.MultiReader,
    options: Options,
    policy: CapturePolicy,
    writer: *?std.Io.Future(?anyerror),
) ControlledResult {
    const hooks = policy.hooks;
    const pid = child.id.?;
    const outcome = observeOutput(io, pid, reader, options, policy);
    switch (outcome) {
        .failed, .stopped => {
            reader.batch.cancel(io);
            // Stopping the writer closes stdin. Never deliver a truncated
            // request as EOF to a live command before signaling its group.
            const terminate_error = terminateGroup(child, io, pid, hooks);
            if (writer.*) |*future| _ = future.cancel(io);
            if (reapTerminatedChild(child, io, hooks, terminate_error)) |problem| {
                return .{ .failed = problem };
            }
            return switch (outcome) {
                .failed => |failure| .{ .failed = failure },
                .stopped => |stop| stop.result(.started),
                else => unreachable,
            };
        },
        .pipes_closed => {
            std.debug.assert(writer.* == null);
            // The local owner has already observed exit using WNOWAIT.
            const control: ProcessControl = if (policy.control.task_cancellation)
                .{}
            else
                policy.control;
            const wait = waitForControlledChild(child, io, pid, control, hooks);
            return switch (wait) {
                .completed => |term| finishControlledCapture(allocator, reader, policy.mode, term),
                .stopped => |stop| stop.result(.started),
                .failed => |failure| .{ .failed = failure },
            };
        },
        .leader_ready => {},
    }

    return finishExitedLeader(allocator, io, child, reader, options, policy, writer);
}

fn finishExitedLeader(
    allocator: std.mem.Allocator,
    io: std.Io,
    child: *std.process.Child,
    reader: *std.Io.File.MultiReader,
    options: Options,
    policy: CapturePolicy,
    writer: *?std.Io.Future(?anyerror),
) ControlledResult {
    const hooks = policy.hooks;
    const pid = child.id.?;
    recordChildExitObserved(hooks);
    // A descendant may still hold the read end of stdin. Close that path
    // before joining the writer, without canceling a genuine write failure.
    if (!(groupTerminal(io, pid, hooks) catch false)) {
        if (terminateGroup(child, io, pid, hooks)) |err| {
            reader.batch.cancel(io);
            if (writer.*) |*future| _ = future.cancel(io);
            return .{ .failed = reapTerminatedChild(child, io, hooks, err).? };
        }
    }
    const write_error = if (writer.*) |*future| future.await(io) else null;
    const drain_error = drainControlledPipes(reader, io, options);
    if (drain_error != null) reader.batch.cancel(io);
    const term = reapChild(child, io, hooks) catch |err| return .{ .failed = .{ .wait = err } };
    if (drain_error) |err| {
        if (policy.limits == .coalesced and
            (err == error.StdoutLimitExceeded or err == error.StderrLimitExceeded))
        {
            return .{ .failed = .{ .capture = error.StreamTooLong } };
        }
        return .{ .failed = .{ .capture = err } };
    }
    const result = finishControlledCapture(allocator, reader, policy.mode, term);
    if (write_error) |err| {
        if (result == .completed) {
            return .{ .stdin_failed = .{ .err = err, .result = result.completed } };
        }
    }
    return result;
}

const TestWatchResult = union(enum) {
    runner: std.mem.Allocator.Error!DetailedResult,
    timeout: std.Io.Cancelable!void,
};

fn testWatchdogSleep(io: std.Io) std.Io.Cancelable!void {
    try io.sleep(.fromSeconds(5), .awake);
}

fn deinitTestWatchResult(allocator: std.mem.Allocator, result: TestWatchResult) void {
    switch (result) {
        .runner => |runner_result| {
            var detailed = runner_result catch return;
            detailed.deinit(allocator);
        },
        .timeout => {},
    }
}

fn drainTestWatchSelect(allocator: std.mem.Allocator, select: *std.Io.Select(TestWatchResult)) void {
    while (select.cancel()) |result| deinitTestWatchResult(allocator, result);
}

fn runDetailedWithTestWatchdog(allocator: std.mem.Allocator, io: std.Io, options: Options) !DetailedResult {
    var result_buffer: [2]TestWatchResult = undefined;
    var select: std.Io.Select(TestWatchResult) = .init(io, &result_buffer);
    defer drainTestWatchSelect(allocator, &select);

    try select.concurrent(.runner, runWithStdinDetailed, .{ allocator, io, options });
    try select.concurrent(.timeout, testWatchdogSleep, .{io});

    return switch (try select.await()) {
        .runner => |runner_result| try runner_result,
        .timeout => |timeout_result| {
            try timeout_result;
            return error.TestTimedOut;
        },
    };
}

test "concurrent stdin preserves diagnostics after early child exit" {
    const stdin = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(stdin);
    @memset(stdin, 'i');

    const argv = [_][]const u8{ "sh", "-c", "exec 0<&-; printf retained-diagnostic >&2; exit 7" };
    var detailed = try runDetailedWithTestWatchdog(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdin = stdin,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(1024),
    });
    defer detailed.deinit(std.testing.allocator);

    switch (detailed) {
        .failed => |failure| switch (failure) {
            .stdin => |stdin_failure| {
                try std.testing.expectEqualStrings("", stdin_failure.result.stdout);
                try std.testing.expectEqualStrings("retained-diagnostic", stdin_failure.result.stderr);
                try std.testing.expectEqual(std.process.Child.Term{ .exited = 7 }, stdin_failure.result.term);
            },
            else => return error.ExpectedStdinFailure,
        },
        .ok => return error.ExpectedStdinFailure,
    }
}

test "concurrent stdin drains large bidirectional IO without deadlock" {
    const stdin = try std.testing.allocator.alloc(u8, 128 * 1024);
    defer std.testing.allocator.free(stdin);
    @memset(stdin, 'i');

    const output_bytes = 96 * 1024;
    const argv = [_][]const u8{
        "sh",
        "-c",
        "yes stdout | head -c 98304; yes stderr | head -c 98304 >&2; cat",
    };
    var detailed = try runDetailedWithTestWatchdog(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdin = stdin,
        .stdout_limit = .limited(512 * 1024),
        .stderr_limit = .limited(512 * 1024),
    });
    defer detailed.deinit(std.testing.allocator);

    const result = switch (detailed) {
        .ok => |result| result,
        .failed => return error.ExpectedSuccessfulBidirectionalRun,
    };
    try std.testing.expectEqual(output_bytes + stdin.len, result.stdout.len);
    try std.testing.expectEqual(output_bytes, result.stderr.len);
    try std.testing.expectEqualStrings(stdin, result.stdout[result.stdout.len - stdin.len ..]);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "concurrent stdin capture failure outranks simultaneous writer failure" {
    const stdin = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(stdin);
    @memset(stdin, 'i');

    const argv = [_][]const u8{
        "sh",
        "-c",
        "exec 0<&-; yes overflow | head -c 131072; printf ignored-diagnostic >&2; exit 9",
    };
    var detailed = try runDetailedWithTestWatchdog(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdin = stdin,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer detailed.deinit(std.testing.allocator);

    switch (detailed) {
        .failed => |failure| switch (failure) {
            .capture => |err| try std.testing.expectEqual(error.StreamTooLong, err),
            else => return error.ExpectedCaptureFailure,
        },
        .ok => return error.ExpectedCaptureFailure,
    }
}

test "concurrent stdin arbitration orders capture wait and writer failures" {
    try std.testing.expectEqual(
        FailurePhase.capture,
        primaryFailurePhase(error.StreamTooLong, error.AccessDenied, error.WriteFailed).?,
    );
    try std.testing.expectEqual(
        FailurePhase.wait,
        primaryFailurePhase(null, error.AccessDenied, error.WriteFailed).?,
    );
    try std.testing.expectEqual(
        FailurePhase.capture,
        primaryFailurePhase(error.StreamTooLong, null, error.WriteFailed).?,
    );
    try std.testing.expectEqual(
        FailurePhase.stdin,
        primaryFailurePhase(null, null, error.WriteFailed).?,
    );
}

test "stdin admission runner kills child when concurrency start is unavailable" {
    var threaded = std.Io.Threaded.init(std.testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "IFS= read -r _ || :; printf child-ran > child-ran",
    };
    var detailed = try runWithStdinDetailed(std.testing.allocator, io, .{
        .argv = &argv,
        .cwd = .{ .dir = tmp.dir },
        .stdin = "payload",
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer detailed.deinit(std.testing.allocator);

    switch (detailed) {
        .failed => |failure| switch (failure) {
            .stdin_start => |err| try std.testing.expectEqual(error.ConcurrencyUnavailable, err),
            else => return error.ExpectedStdinStartFailure,
        },
        .ok => return error.ExpectedStdinStartFailure,
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "child-ran", .{}));
}

test "stdin admission compatibility wrapper propagates concurrency unavailable" {
    try std.testing.expectError(error.ConcurrencyUnavailable, resultFromDetailed(std.testing.allocator, .{
        .failed = .{ .stdin_start = error.ConcurrencyUnavailable },
    }));
}

test "concurrent stdin compatibility wrapper releases failure evidence" {
    const stdout = try std.testing.allocator.dupe(u8, "out");
    const stderr = std.testing.allocator.dupe(u8, "diagnostic") catch |err| {
        std.testing.allocator.free(stdout);
        return err;
    };

    try std.testing.expectError(error.WriteFailed, resultFromDetailed(std.testing.allocator, .{
        .failed = .{ .stdin = .{
            .err = error.WriteFailed,
            .result = .{
                .term = .{ .exited = 7 },
                .stdout = stdout,
                .stderr = stderr,
            },
        } },
    }));
}

test "runCaptured captures stdout and stderr" {
    const argv = [_][]const u8{ "sh", "-c", "printf out; printf err >&2" };
    const result = try runCaptured(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("out", result.stdout);
    try std.testing.expectEqualStrings("err", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "runCaptured forwards explicit environment map" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("GITFRAME_RUNNER_SENTINEL", "explicit");

    const argv = [_][]const u8{ "sh", "-c", "printf %s \"$GITFRAME_RUNNER_SENTINEL\"" };
    const result = try runCaptured(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .environ_map = &env,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("explicit", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "runCaptured enforces output caps" {
    const argv = [_][]const u8{ "sh", "-c", "printf abcdef" };
    try std.testing.expectError(error.StreamTooLong, runCaptured(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdout_limit = .limited(3),
        .stderr_limit = .limited(64),
    }));
}

test "bounded capture distinguishes stdout and stderr overflow while legacy mapping stays stable" {
    const stdout_argv = [_][]const u8{ "sh", "-c", "printf abcdef" };
    var stdout_result = try runCapturedBounded(std.testing.allocator, std.testing.io, .{
        .argv = &stdout_argv,
        .stdout_limit = .limited(3),
        .stderr_limit = .limited(64),
    });
    defer stdout_result.deinit(std.testing.allocator);
    try std.testing.expect(stdout_result == .stdout_limit_exceeded);

    const stderr_argv = [_][]const u8{ "sh", "-c", "printf abcdef >&2" };
    var stderr_result = try runCapturedBounded(std.testing.allocator, std.testing.io, .{
        .argv = &stderr_argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(3),
    });
    defer stderr_result.deinit(std.testing.allocator);
    try std.testing.expect(stderr_result == .stderr_limit_exceeded);

    try std.testing.expectError(error.StreamTooLong, runCaptured(std.testing.allocator, std.testing.io, .{
        .argv = &stderr_argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(3),
    }));
}

test "bounded stdout and stderr overflow kill and reap their direct child" {
    if (builtin.os.tag != .linux and builtin.os.tag != .macos) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);

    const stdout_command = try std.fmt.allocPrint(
        std.testing.allocator,
        "printf %d $$ > '{s}/stdout.pid'; printf abcdef; exec sleep 60",
        .{root},
    );
    defer std.testing.allocator.free(stdout_command);
    const stdout_argv = [_][]const u8{ "sh", "-c", stdout_command };
    var stdout_result = try runCapturedBounded(std.testing.allocator, std.testing.io, .{
        .argv = &stdout_argv,
        .stdout_limit = .limited(3),
        .stderr_limit = .limited(64),
    });
    defer stdout_result.deinit(std.testing.allocator);
    try std.testing.expect(stdout_result == .stdout_limit_exceeded);
    try expectProcessGone(std.testing.io, try readTestPid(tmp.dir, std.testing.io, "stdout.pid"));

    const stderr_command = try std.fmt.allocPrint(
        std.testing.allocator,
        "printf %d $$ > '{s}/stderr.pid'; printf abcdef >&2; exec sleep 60",
        .{root},
    );
    defer std.testing.allocator.free(stderr_command);
    const stderr_argv = [_][]const u8{ "sh", "-c", stderr_command };
    var stderr_result = try runCapturedBounded(std.testing.allocator, std.testing.io, .{
        .argv = &stderr_argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(3),
    });
    defer stderr_result.deinit(std.testing.allocator);
    try std.testing.expect(stderr_result == .stderr_limit_exceeded);
    try expectProcessGone(std.testing.io, try readTestPid(tmp.dir, std.testing.io, "stderr.pid"));
}

test "runCaptured rejects empty argv" {
    try std.testing.expectError(error.EmptyArgv, runCaptured(std.testing.allocator, std.testing.io, .{
        .argv = &.{},
    }));
}

test "runWithStdin captures stdout and stderr" {
    const argv = [_][]const u8{ "sh", "-c", "printf out; printf err >&2" };
    const result = try runWithStdin(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdin = &.{},
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("out", result.stdout);
    try std.testing.expectEqualStrings("err", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "runWithStdin writes stdin" {
    const argv = [_][]const u8{ "sh", "-c", "cat" };
    const result = try runWithStdin(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdin = "from stdin",
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    });
    defer result.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("from stdin", result.stdout);
    try std.testing.expectEqualStrings("", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "runWithStdin enforces output caps" {
    const argv = [_][]const u8{ "sh", "-c", "printf abcdef" };
    try std.testing.expectError(error.StreamTooLong, runWithStdin(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdin = &.{},
        .stdout_limit = .limited(3),
        .stderr_limit = .limited(64),
    }));
}

test "runWithStdin rejects empty argv" {
    try std.testing.expectError(error.EmptyArgv, runWithStdin(std.testing.allocator, std.testing.io, .{
        .argv = &.{},
    }));
}

const ZeroAuditAllocator = struct {
    child: std.mem.Allocator,
    free_count: usize = 0,
    observed_nonzero_free: bool = false,

    fn allocator(self: *ZeroAuditAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &vtable };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(context: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ZeroAuditAllocator = @ptrCast(@alignCast(context));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *ZeroAuditAllocator = @ptrCast(@alignCast(context));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *ZeroAuditAllocator = @ptrCast(@alignCast(context));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn free(context: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *ZeroAuditAllocator = @ptrCast(@alignCast(context));
        self.free_count += 1;
        for (memory) |byte| {
            if (byte != 0) {
                self.observed_nonzero_free = true;
            }
        }
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

fn requireControlledProcessTest() !void {
    if (!supportsControlledProcessGroups()) return error.SkipZigTest;
}

fn cancellationAfter(
    io: std.Io,
    canceled_generation: *std.atomic.Value(u64),
    generation: u64,
) std.Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(40), .awake);
    canceled_generation.store(generation, .release);
}

fn readTestPid(dir: std.Io.Dir, io: std.Io, name: []const u8) !std.posix.pid_t {
    const bytes = try dir.readFileAlloc(io, name, std.testing.allocator, .limited(64));
    defer std.testing.allocator.free(bytes);
    return try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, bytes, " \r\n\t"), 10);
}

fn processExists(pid: std.posix.pid_t) !bool {
    const signal_zero: std.posix.SIG = @fromBackingInt(@intCast(0));
    std.posix.kill(pid, signal_zero) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        error.PermissionDenied => return true,
        else => |unexpected| return unexpected,
    };
    return true;
}

fn expectProcessGone(io: std.Io, pid: std.posix.pid_t) !void {
    for (0..100) |_| {
        if (!try processExists(pid)) return;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ProcessStillExists;
}

pub const testing = if (builtin.is_test) struct {
    pub const readPid = readTestPid;
    pub const expectPidGone = expectProcessGone;
} else struct {};

test "process group controlled ordinary capture preserves existing result ownership" {
    try requireControlledProcessTest();

    const argv = [_][]const u8{ "sh", "-c", "printf out; printf err >&2" };
    var controlled = runCapturedControlled(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .ordinary, .{});
    defer controlled.deinit(std.testing.allocator);

    const result = switch (controlled) {
        .completed => |captured| switch (captured) {
            .ordinary => |result| result,
            .sensitive => return error.ExpectedOrdinaryCapture,
        },
        else => return error.ExpectedControlledCompletion,
    };
    try std.testing.expectEqualStrings("out", result.stdout);
    try std.testing.expectEqualStrings("err", result.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
}

test "process cancel is generation scoped before and during a controlled run" {
    try requireControlledProcessTest();

    var canceled_generation: std.atomic.Value(u64) = .init(7);
    const quick_argv = [_][]const u8{ "sh", "-c", "printf completed" };
    var mismatched = runCapturedControlled(std.testing.allocator, std.testing.io, .{
        .argv = &quick_argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .ordinary, .{ .cancellation = .{
        .canceled_generation = &canceled_generation,
        .generation = 8,
    } });
    defer mismatched.deinit(std.testing.allocator);
    switch (mismatched) {
        .completed => |captured| switch (captured) {
            .ordinary => |result| try std.testing.expectEqualStrings("completed", result.stdout),
            .sensitive => return error.ExpectedOrdinaryCapture,
        },
        else => return error.GenerationMismatchCanceledRun,
    }

    const should_not_spawn_argv = [_][]const u8{"/definitely/not/a/gitframe-command"};
    var canceled_before_spawn = runCapturedControlled(std.testing.allocator, std.testing.io, .{
        .argv = &should_not_spawn_argv,
    }, .ordinary, .{ .cancellation = .{
        .canceled_generation = &canceled_generation,
        .generation = 7,
    } });
    defer canceled_before_spawn.deinit(std.testing.allocator);
    try std.testing.expect(canceled_before_spawn == .canceled);
    try std.testing.expectEqual(SpawnPhase.not_started, canceled_before_spawn.canceled);

    canceled_generation.store(0, .release);
    var cancel_future = try std.testing.io.concurrent(cancellationAfter, .{
        std.testing.io,
        &canceled_generation,
        9,
    });
    defer _ = cancel_future.cancel(std.testing.io) catch {};

    const hanging_argv = [_][]const u8{ "sh", "-c", "trap '' TERM; while :; do sleep 1; done" };
    var canceled = runCapturedControlledInternal(std.testing.allocator, std.testing.io, .{
        .argv = &hanging_argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .ordinary, .{ .cancellation = .{
        .canceled_generation = &canceled_generation,
        .generation = 9,
    } }, .{ .terminate_grace = .fromMilliseconds(20) });
    defer canceled.deinit(std.testing.allocator);
    try cancel_future.await(std.testing.io);
    try std.testing.expect(canceled == .canceled);
    try std.testing.expectEqual(SpawnPhase.started, canceled.canceled);
}

test "process timeout uses an absolute deadline before spawn and while running" {
    try requireControlledProcessTest();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const marker_argv = [_][]const u8{ "sh", "-c", "printf started > marker" };
    const expired_deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .raw = .fromMilliseconds(-1),
        .clock = .awake,
    });
    var expired = runCapturedControlled(std.testing.allocator, std.testing.io, .{
        .argv = &marker_argv,
        .cwd = .{ .dir = tmp.dir },
    }, .ordinary, .{ .deadline = expired_deadline });
    defer expired.deinit(std.testing.allocator);
    try std.testing.expect(expired == .timed_out);
    try std.testing.expectEqual(SpawnPhase.not_started, expired.timed_out);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "marker", .{}));

    const hanging_argv = [_][]const u8{ "sh", "-c", "trap '' TERM; while :; do sleep 1; done" };
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .raw = .fromMilliseconds(50),
        .clock = .awake,
    });
    var timed_out = runCapturedControlledInternal(std.testing.allocator, std.testing.io, .{
        .argv = &hanging_argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .ordinary, .{ .deadline = deadline }, .{ .terminate_grace = .fromMilliseconds(20) });
    defer timed_out.deinit(std.testing.allocator);
    try std.testing.expect(timed_out == .timed_out);
    try std.testing.expectEqual(SpawnPhase.started, timed_out.timed_out);
}

test "process cancel completion race prefers a ready child result" {
    try requireControlledProcessTest();

    var canceled_generation: std.atomic.Value(u64) = .init(0);
    var race: ControlledReadyRace = .{
        .canceled_generation = &canceled_generation,
        .generation = 17,
    };
    var audit: ControlledLifecycleAudit = .{};
    const argv = [_][]const u8{ "sh", "-c", "exit 0" };
    var result = runCapturedControlledInternal(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .ordinary, .{ .cancellation = .{
        .canceled_generation = &canceled_generation,
        .generation = 17,
    } }, .{
        .lifecycle_audit = &audit,
        .ready_race = &race,
    });
    defer result.deinit(std.testing.allocator);

    const term = switch (result) {
        .completed => |captured| switch (captured) {
            .ordinary => |ordinary| ordinary.term,
            .sensitive => return error.ExpectedOrdinaryCapture,
        },
        else => return error.ExpectedControlledCompletion,
    };
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    try std.testing.expect(race.child_observed.load(.acquire));
    try std.testing.expect(race.control_observed.load(.acquire));
    try std.testing.expectEqual(@as(usize, 0), audit.signal_attempts);
    try std.testing.expectEqual(@as(usize, 0), audit.signal_attempts_after_reap);
    try std.testing.expectEqual(@as(usize, 1), audit.wait_calls);
    try std.testing.expectEqual(@as(usize, 1), audit.reaps);
}

test "process group macOS snapshots require complete terminal membership" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    const c = DarwinProcessInfo;
    const Fake = struct {
        const Mode = enum { normal, size_failure, data_failure, short_size, short_data, oversized_size, oversized_data, interrupted, growing, grow_once };
        var mode: Mode = .normal;
        var members: [2]c.struct_kinfo_proc = undefined;
        var count: usize = 2;
        var calls: usize = 0;

        fn query(mib: [*]const c_int, len: c_uint, buffer: ?*anyopaque, size: ?*usize, new: ?*anyopaque, new_len: usize) callconv(.c) c_int {
            std.debug.assert(len == 4 and mib[2] == c.KERN_PROC_PGRP and mib[3] == 541);
            std.debug.assert(new == null and new_len == 0);
            calls += 1;
            const failure: std.posix.E = switch (mode) {
                .size_failure => if (buffer == null) .PERM else .SUCCESS,
                .data_failure => if (buffer != null) .PERM else .SUCCESS,
                .interrupted => .INTR,
                .growing => if (buffer != null) .NOMEM else .SUCCESS,
                .grow_once => if (calls == 2) .NOMEM else .SUCCESS,
                else => .SUCCESS,
            };
            if (failure != .SUCCESS) {
                std.c._errno().* = @backingInt(failure);
                return -1;
            }
            if (buffer == null) {
                size.?.* = switch (mode) {
                    .short_size => 1,
                    .oversized_size => 4 * 1024 * 1024 + @sizeOf(c.struct_kinfo_proc),
                    else => count * @sizeOf(c.struct_kinfo_proc),
                };
                return 0;
            }
            if (mode == .short_data or mode == .oversized_data) {
                size.?.* = if (mode == .short_data) 1 else size.?.* + @sizeOf(c.struct_kinfo_proc);
                return 0;
            }
            const destination: [*]c.struct_kinfo_proc = @ptrCast(@alignCast(buffer.?));
            std.debug.assert(size.?.* >= count * @sizeOf(c.struct_kinfo_proc));
            @memcpy(destination[0..count], members[0..count]);
            size.?.* = count * @sizeOf(c.struct_kinfo_proc);
            return 0;
        }
    };
    Fake.members = @splat(std.mem.zeroes(c.struct_kinfo_proc));
    for (&Fake.members, 0..) |*member, i| {
        member.kp_proc.p_pid = @intCast(541 + i);
        member.kp_eproc.e_pgid = 541;
        member.kp_proc.p_stat = c.SZOMB;
    }
    // P_WEXIT permits EPERM, but does not prove the group has stopped.
    Fake.members[1].kp_proc.p_stat = c.SRUN;
    Fake.members[1].kp_proc.p_flag = c.P_WEXIT;
    const snapshot = darwinGroupState(541, std.testing.allocator, &Fake.query);
    try std.testing.expectEqual(GroupState.exiting, snapshot.?);
    try std.testing.expect(darwinProcessGroupExiting(541, std.testing.allocator, &Fake.query));
    Fake.members[1].kp_proc.p_flag = 0;
    try std.testing.expect(!darwinProcessGroupExiting(541, std.testing.allocator, &Fake.query));
    Fake.members[1].kp_proc.p_flag = c.P_SYSTEM;
    try std.testing.expect(!darwinProcessGroupExiting(541, std.testing.allocator, &Fake.query));
    Fake.members[1].kp_proc.p_stat = c.SZOMB;
    const stopped = darwinGroupState(541, std.testing.allocator, &Fake.query);
    try std.testing.expectEqual(GroupState.terminal, stopped.?);
    Fake.members[1].kp_proc.p_pid = 0;
    try std.testing.expect(!darwinProcessGroupExiting(541, std.testing.allocator, &Fake.query));
    Fake.members[1].kp_proc.p_pid = 542;
    Fake.members[1].kp_eproc.e_pgid = 999;
    try std.testing.expect(!darwinProcessGroupExiting(541, std.testing.allocator, &Fake.query));
    Fake.members[1].kp_eproc.e_pgid = 541;
    for ([_]Fake.Mode{ .size_failure, .data_failure, .short_size, .short_data, .oversized_size, .oversized_data, .interrupted, .growing }) |mode| {
        Fake.mode = mode;
        Fake.calls = 0;
        try std.testing.expect(!darwinProcessGroupExiting(541, std.testing.allocator, &Fake.query));
        try std.testing.expect(Fake.calls <= 6);
        if (mode == .interrupted) try std.testing.expectEqual(@as(usize, 3), Fake.calls);
        if (mode == .growing) try std.testing.expectEqual(@as(usize, 6), Fake.calls);
    }
    Fake.mode = .grow_once;
    Fake.calls = 0;
    try std.testing.expect(darwinProcessGroupExiting(541, std.testing.allocator, &Fake.query));
    try std.testing.expectEqual(@as(usize, 4), Fake.calls);
    Fake.mode = .normal;
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expect(!darwinProcessGroupExiting(541, failing.allocator(), &Fake.query));
    Fake.count = 0;
    Fake.calls = 0;
    try std.testing.expect(darwinProcessGroupExiting(541, std.testing.allocator, &Fake.query));
    try std.testing.expectEqual(@as(usize, 2), Fake.calls);
}

test "process group signaling preserves failures for live members and accepts a zombie" {
    try requireControlledProcessTest();
    const io = std.testing.io;
    var audit: ControlledLifecycleAudit = .{};
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "while :; do sleep 1; done" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    const pid = child.id.?;
    defer if (child.id != null) {
        _ = finishGroupTermination(&child, pid, .{});
        _ = reapChild(&child, io, .{}) catch {};
    };
    // Inject only the group syscall result; membership is read from the real OS.
    try std.testing.expectEqual(error.PermissionDenied, signalProcessGroup(&child, pid, .TERM, .{ .group_signal_failure = error.PermissionDenied }).?);
    try std.testing.expectEqual(error.InjectedSignalFailure, signalProcessGroup(&child, pid, .TERM, .{ .group_signal_failure = error.InjectedSignalFailure }).?);
    try std.testing.expect(signalProcessGroup(&child, pid, .TERM, .{ .group_signal_failure = error.ProcessNotFound }) == null);
    // Actual signals, never the injected failure, own fixture cleanup.
    try std.testing.expect(finishGroupTermination(&child, pid, .{ .lifecycle_audit = &audit }) == null);
    for (0..1000) |_| {
        if (try childExitedWithoutReaping(pid)) break;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expect(try childExitedWithoutReaping(pid));
    try std.testing.expect(signalProcessGroup(&child, pid, .TERM, .{ .lifecycle_audit = &audit }) == null);
    try std.testing.expect(finishGroupTermination(&child, pid, .{ .lifecycle_audit = &audit }) == null);
    _ = try reapChild(&child, io, .{ .lifecycle_audit = &audit });
    try std.testing.expectEqual(@as(usize, 1), audit.wait_calls);
    try std.testing.expectEqual(@as(usize, 1), audit.reaps);
    try std.testing.expectEqual(@as(usize, 0), audit.signal_attempts_after_reap);
}

test "controlled stdin preserves fast completion across group exit observation races" {
    try requireControlledProcessTest();
    for (0..16) |_| {
        var result = runWithStdinControlledInternal(std.testing.allocator, std.testing.io, .{
            .argv = &.{ "/bin/sh", "-c", "printf done" },
            .stdout_limit = .limited(64),
            .stderr_limit = .limited(64),
        }, .ordinary, .{}, .{ .terminate_grace = .fromMilliseconds(0) });
        defer result.deinit(std.testing.allocator);
        switch (result) {
            .completed => |captured| {
                try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, captured.ordinary.term);
                try std.testing.expectEqualStrings("done", captured.ordinary.stdout);
            },
            else => return error.ExpectedControlledCompletion,
        }
    }
}

test "process group timeout kills TERM ignoring leader and descendant and reaps direct child" {
    try requireControlledProcessTest();

    {
        var audit: ControlledLifecycleAudit = .{};
        const cooperative_argv = [_][]const u8{
            "sh",
            "-c",
            "exec 1>&- 2>&-; trap 'exit 0' TERM; while :; do :; done",
        };
        const cooperative_deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
            .raw = .fromMilliseconds(200),
            .clock = .awake,
        });
        var cooperative = runCapturedControlledInternal(std.testing.allocator, std.testing.io, .{
            .argv = &cooperative_argv,
            .stdout_limit = .limited(64),
            .stderr_limit = .limited(64),
        }, .ordinary, .{ .deadline = cooperative_deadline }, .{
            .terminate_grace = .fromMilliseconds(20),
            .lifecycle_audit = &audit,
            .synchronize_final_signal_after_child_exit = true,
        });
        defer cooperative.deinit(std.testing.allocator);
        try std.testing.expect(cooperative == .timed_out);
        try std.testing.expect(audit.child_exit_observed.load(.acquire));
        try std.testing.expect(audit.signal_attempts_after_child_exit >= 2);
        try std.testing.expectEqual(@as(usize, 0), audit.signal_attempts_after_reap);
        try std.testing.expectEqual(@as(usize, 1), audit.wait_calls);
        try std.testing.expectEqual(@as(usize, 1), audit.reaps);
    }

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const argv = [_][]const u8{
        "sh",
        "-c",
        \\trap '' TERM
        \\sh -c 'trap "" TERM; printf "%s" "$$" > descendant.pid; while :; do sleep 1; done' &
        \\printf "%s" "$$" > leader.pid
        \\while :; do sleep 1; done
        ,
    };
    const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
        .raw = .fromMilliseconds(200),
        .clock = .awake,
    });
    var result = runCapturedControlledInternal(std.testing.allocator, std.testing.io, .{
        .argv = &argv,
        .cwd = .{ .dir = tmp.dir },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .ordinary, .{ .deadline = deadline }, .{ .terminate_grace = .fromMilliseconds(50) });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result == .timed_out);

    const leader_pid = try readTestPid(tmp.dir, std.testing.io, "leader.pid");
    const descendant_pid = try readTestPid(tmp.dir, std.testing.io, "descendant.pid");
    try expectProcessGone(std.testing.io, leader_pid);
    try expectProcessGone(std.testing.io, descendant_pid);
}

test "process group sensitive capture zeroizes success partial failure OOM timeout and wait failure" {
    try requireControlledProcessTest();

    {
        var audit: ZeroAuditAllocator = .{ .child = std.testing.allocator };
        const argv = [_][]const u8{ "sh", "-c", "yes secret | head -c 8192; printf diagnostic >&2" };
        var result = runCapturedControlled(audit.allocator(), std.testing.io, .{
            .argv = &argv,
            .stdout_limit = .limited(16 * 1024),
            .stderr_limit = .limited(1024),
        }, .sensitive, .{});
        switch (result) {
            .completed => |*captured| switch (captured.*) {
                .sensitive => |*sensitive| {
                    try std.testing.expect(std.mem.startsWith(u8, sensitive.stdout.bytes(), "secret"));
                    try std.testing.expectEqualStrings("diagnostic", sensitive.stderr.bytes());
                },
                .ordinary => return error.ExpectedSensitiveCapture,
            },
            else => return error.ExpectedControlledCompletion,
        }
        result.deinit(audit.allocator());
        try std.testing.expect(audit.free_count > 2);
        try std.testing.expect(!audit.observed_nonzero_free);
    }

    {
        var audit: ZeroAuditAllocator = .{ .child = std.testing.allocator };
        const argv = [_][]const u8{ "sh", "-c", "printf secretsecret" };
        var result = runCapturedControlled(audit.allocator(), std.testing.io, .{
            .argv = &argv,
            .stdout_limit = .limited(3),
            .stderr_limit = .limited(64),
        }, .sensitive, .{});
        defer result.deinit(audit.allocator());
        switch (result) {
            .failed => |failure| switch (failure) {
                .capture => |err| try std.testing.expectEqual(error.StreamTooLong, err),
                else => return error.ExpectedCaptureFailure,
            },
            else => return error.ExpectedCaptureFailure,
        }
        try std.testing.expect(audit.free_count >= 2);
        try std.testing.expect(!audit.observed_nonzero_free);
    }

    {
        var audit: ZeroAuditAllocator = .{ .child = std.testing.allocator };
        var failing = std.testing.FailingAllocator.init(audit.allocator(), .{ .fail_index = 2 });
        const argv = [_][]const u8{ "sh", "-c", "yes secret | head -c 1048576" };
        const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
            .raw = .fromMilliseconds(500),
            .clock = .awake,
        });
        var result = runCapturedControlledInternal(failing.allocator(), std.testing.io, .{
            .argv = &argv,
            .stdout_limit = .limited(2 * 1024 * 1024),
            .stderr_limit = .limited(64),
        }, .sensitive, .{ .deadline = deadline }, .{ .terminate_grace = .fromMilliseconds(10) });
        defer result.deinit(failing.allocator());
        switch (result) {
            .failed => |failure| switch (failure) {
                .capture => |err| try std.testing.expectEqual(error.OutOfMemory, err),
                else => return error.ExpectedCaptureFailure,
            },
            else => return error.ExpectedCaptureFailure,
        }
        try std.testing.expect(failing.has_induced_failure);
        try std.testing.expect(!audit.observed_nonzero_free);
    }

    {
        var audit: ZeroAuditAllocator = .{ .child = std.testing.allocator };
        const argv = [_][]const u8{ "sh", "-c", "printf secret; trap '' TERM; while :; do sleep 1; done" };
        const deadline = std.Io.Clock.Timestamp.fromNow(std.testing.io, .{
            .raw = .fromMilliseconds(50),
            .clock = .awake,
        });
        var result = runCapturedControlledInternal(audit.allocator(), std.testing.io, .{
            .argv = &argv,
            .stdout_limit = .limited(64),
            .stderr_limit = .limited(64),
        }, .sensitive, .{ .deadline = deadline }, .{ .terminate_grace = .fromMilliseconds(10) });
        defer result.deinit(audit.allocator());
        try std.testing.expect(result == .timed_out);
        try std.testing.expect(audit.free_count >= 2);
        try std.testing.expect(!audit.observed_nonzero_free);
    }

    {
        var audit: ZeroAuditAllocator = .{ .child = std.testing.allocator };
        var canceled_generation: std.atomic.Value(u64) = .init(0);
        var cancel_future = try std.testing.io.concurrent(cancellationAfter, .{
            std.testing.io,
            &canceled_generation,
            11,
        });
        defer _ = cancel_future.cancel(std.testing.io) catch {};

        const argv = [_][]const u8{ "sh", "-c", "printf secret; trap '' TERM; while :; do sleep 1; done" };
        var result = runCapturedControlledInternal(audit.allocator(), std.testing.io, .{
            .argv = &argv,
            .stdout_limit = .limited(64),
            .stderr_limit = .limited(64),
        }, .sensitive, .{ .cancellation = .{
            .canceled_generation = &canceled_generation,
            .generation = 11,
        } }, .{ .terminate_grace = .fromMilliseconds(10) });
        defer result.deinit(audit.allocator());
        try cancel_future.await(std.testing.io);
        try std.testing.expect(result == .canceled);
        try std.testing.expect(audit.free_count >= 2);
        try std.testing.expect(!audit.observed_nonzero_free);
    }

    {
        var audit: ZeroAuditAllocator = .{ .child = std.testing.allocator };
        const argv = [_][]const u8{ "sh", "-c", "printf secret" };
        var result = runCapturedControlledInternal(audit.allocator(), std.testing.io, .{
            .argv = &argv,
            .stdout_limit = .limited(64),
            .stderr_limit = .limited(64),
        }, .sensitive, .{}, .{ .wait_failure_after_reap = error.InjectedWaitFailure });
        defer result.deinit(audit.allocator());
        switch (result) {
            .failed => |failure| switch (failure) {
                .wait => |err| try std.testing.expectEqual(error.InjectedWaitFailure, err),
                else => return error.ExpectedWaitFailure,
            },
            else => return error.ExpectedWaitFailure,
        }
        try std.testing.expect(audit.free_count >= 2);
        try std.testing.expect(!audit.observed_nonzero_free);
    }

    {
        var audit: ZeroAuditAllocator = .{ .child = std.testing.allocator };
        const argv = [_][]const u8{"/definitely/not/a/gitframe-command"};
        var result = runCapturedControlled(audit.allocator(), std.testing.io, .{
            .argv = &argv,
        }, .sensitive, .{});
        defer result.deinit(audit.allocator());
        switch (result) {
            .failed => |failure| switch (failure) {
                .spawn => {},
                else => return error.ExpectedSpawnFailure,
            },
            else => return error.ExpectedSpawnFailure,
        }
        try std.testing.expectEqual(@as(usize, 0), audit.free_count);
        try std.testing.expect(!audit.observed_nonzero_free);
    }
}

test "controlled stdin drains bidirectional IO and retains the primary capture failure" {
    try requireControlledProcessTest();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const stdin = try allocator.alloc(u8, 128 * 1024);
    defer allocator.free(stdin);
    @memset(stdin, 'i');

    const success_argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "yes o | head -c 98304; yes e | head -c 98304 >&2; cat",
    };
    var success = runWithStdinControlledInternal(allocator, io, .{
        .argv = &success_argv,
        .stdin = stdin,
        .stdout_limit = .limited(256 * 1024),
        .stderr_limit = .limited(128 * 1024),
    }, .ordinary, .{}, .{ .terminate_grace = .fromMilliseconds(10) });
    defer success.deinit(allocator);
    const captured = switch (success) {
        .completed => |value| switch (value) {
            .ordinary => |ordinary| ordinary,
            .sensitive => return error.ExpectedOrdinaryCapture,
        },
        else => return error.ExpectedControlledCompletion,
    };
    try std.testing.expectEqual(@as(usize, 98304 + stdin.len), captured.stdout.len);
    try std.testing.expectEqual(@as(usize, 98304), captured.stderr.len);
    try std.testing.expectEqualStrings(stdin, captured.stdout[captured.stdout.len - stdin.len ..]);

    const failure_argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "exec 0<&-; yes overflow | head -c 131072; exit 9",
    };
    var failure = runWithStdinControlledInternal(allocator, io, .{
        .argv = &failure_argv,
        .stdin = stdin,
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(64),
    }, .sensitive, .{}, .{ .terminate_grace = .fromMilliseconds(10) });
    defer failure.deinit(allocator);
    switch (failure) {
        .failed => |value| switch (value) {
            .capture => |err| try std.testing.expectEqual(error.StdoutLimitExceeded, err),
            else => return error.ExpectedCaptureFailure,
        },
        else => return error.ExpectedCaptureFailure,
    }
}

// Inspect the original descendant as soon as the runner returns. A zombie
// can wait for its parent, but none of its threads may still be running.
fn expectDescendantStopped(dir: std.Io.Dir, io: std.Io) !void {
    const pid = try readTestPid(dir, io, "descendant.pid");
    if (builtin.os.tag != .linux) return expectProcessGone(io, pid);

    const proc = try std.Io.Dir.openDirAbsolute(io, "/proc", .{});
    defer proc.close(io);
    var buf: [1024]u8 = undefined;
    const current = try @import("linux_group.zig").readStat(proc, pid, &buf) orelse return;
    var saved: [1024]u8 = undefined;
    const original = try dir.readFile(io, "descendant.stat", &saved);
    if (!std.mem.eql(u8, try testStatField(original, 22), try testStatField(current, 22))) return;
    const state = try testStatField(current, 3);
    try std.testing.expect(std.mem.eql(u8, state, "Z") or std.mem.eql(u8, state, "X"));
    try std.testing.expectEqualStrings("1", try testStatField(current, 20));
}

fn testStatField(stat: []const u8, field: usize) ![]const u8 {
    std.debug.assert(field >= 3);
    const end = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return error.BadStat;
    var it = std.mem.tokenizeScalar(u8, stat[end + 1 ..], ' ');
    for (3..field) |_| _ = it.next() orelse return error.BadStat;
    return it.next() orelse error.BadStat;
}

const held_descendant =
    \\sh -c '
    \\    trap "" TERM HUP
    \\    if [ -r /proc/$$/stat ]; then cat /proc/$$/stat > descendant.stat; fi
    \\    printf "%s" "$$" > descendant.pid
    \\    exec sleep 6
    \\' &
    \\i=0
    \\while [ ! -s descendant.pid ]; do
    \\    i=$((i + 1))
    \\    [ "$i" -lt 100 ] || exit 1
    \\    sleep 0.01
    \\done
;

test "controlled stdin empties background process groups before one final reap" {
    try requireControlledProcessTest();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var audit: ControlledLifecycleAudit = .{};
    const argv = [_][]const u8{ "/bin/sh", "-c", held_descendant ++ "\nprintf ok" };
    var result = runWithStdinControlledInternal(allocator, io, .{
        .argv = &argv,
        .cwd = .{ .dir = tmp.dir },
        .stdin = "input",
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .ordinary, .{}, .{
        .terminate_grace = .fromMilliseconds(20),
        .lifecycle_audit = &audit,
    });
    defer result.deinit(allocator);
    const term = switch (result) {
        .completed => |value| switch (value) {
            .ordinary => |ordinary| ordinary.term,
            .sensitive => return error.ExpectedOrdinaryCapture,
        },
        else => return error.ExpectedControlledCompletion,
    };
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    try expectDescendantStopped(tmp.dir, io);
    try std.testing.expectEqual(@as(usize, 1), audit.wait_calls);
    try std.testing.expectEqual(@as(usize, 1), audit.reaps);
    try std.testing.expectEqual(@as(usize, 0), audit.signal_attempts_after_reap);
}

test "controlled stdin cancel and timeout kill TERM-ignoring groups" {
    try requireControlledProcessTest();
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const argv = [_][]const u8{
        "/bin/sh",
        "-c",
        "trap '' TERM; sh -c 'trap \"\" TERM; while :; do sleep 1; done' & while :; do sleep 1; done",
    };
    const deadline = std.Io.Clock.Timestamp.fromNow(io, .{
        .raw = .fromMilliseconds(60),
        .clock = .awake,
    });
    var timed_out = runWithStdinControlledInternal(allocator, io, .{
        .argv = &argv,
        .stdin = "input",
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .sensitive, .{ .deadline = deadline }, .{ .terminate_grace = .fromMilliseconds(20) });
    defer timed_out.deinit(allocator);
    try std.testing.expect(timed_out == .timed_out);
    try std.testing.expectEqual(SpawnPhase.started, timed_out.timed_out);

    var canceled_generation: std.atomic.Value(u64) = .init(27);
    var canceled = runWithStdinControlled(allocator, io, .{
        .argv = &.{"/definitely/not/a/gitframe-command"},
        .stdin = "secret",
    }, .sensitive, .{ .cancellation = .{
        .canceled_generation = &canceled_generation,
        .generation = 27,
    } });
    defer canceled.deinit(allocator);
    try std.testing.expect(canceled == .canceled);
    try std.testing.expectEqual(SpawnPhase.not_started, canceled.canceled);
}

test "controlled local stdin needs neither a termination signal nor grace on completion" {
    try requireControlledProcessTest();
    var audit: ControlledLifecycleAudit = .{};
    var result = runControlled(std.testing.allocator, std.testing.io, .{
        .argv = &.{"cat"},
        .stdin = "read until eof",
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .{
        .control = .{ .task_cancellation = true },
        .pump = true,
        .hooks = .{ .lifecycle_audit = &audit },
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result == .completed);
    try std.testing.expectEqualStrings("read until eof", result.completed.ordinary.stdout);
    try std.testing.expectEqual(0, audit.signal_attempts);
    try std.testing.expectEqual(1, audit.reaps);
}

test "controlled stdin early close keeps diagnostics even with a zero exit" {
    try requireControlledProcessTest();
    const allocator = std.testing.allocator;
    const payload = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(payload);
    @memset(payload, 'x');
    for ([_]u8{ 0, 7 }) |code| {
        const argv = [_][]const u8{
            "/bin/sh", "-c",                        "exec 0<&-; printf message >&2; exit $1",
            "test",    if (code == 0) "0" else "7",
        };
        var result = runLocal(allocator, std.testing.io, .{
            .argv = &argv,
            .stdin = payload,
            .stdout_limit = .limited(64),
            .stderr_limit = .limited(64),
        }, null);
        defer result.deinit(allocator);
        try std.testing.expect(result == .stdin_failed);
        const evidence = result.stdin_failed;
        try std.testing.expect(evidence.err != error.Canceled);
        try std.testing.expectEqualStrings("message", evidence.result.ordinary.stderr);
        try std.testing.expectEqual(code, evidence.result.ordinary.term.exited);
    }
}

test "process group unconfirmed termination fails closed and still reaps the leader" {
    try requireControlledProcessTest();
    const io = std.testing.io;
    var audit: ControlledLifecycleAudit = .{};
    var result = runCapturedControlledInternal(std.testing.allocator, io, .{
        .argv = &.{ "/bin/sh", "-c", "exec sleep 6" },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    }, .ordinary, .{ .deadline = .fromNow(io, .{
        .raw = .fromMilliseconds(80),
        .clock = .awake,
    }) }, .{
        .terminate_grace = .fromMilliseconds(5),
        .lifecycle_audit = &audit,
        .fail_group_observation = true,
    });
    defer result.deinit(std.testing.allocator);
    try std.testing.expect(result == .failed and result.failed == .terminate);
    try std.testing.expectEqual(error.GroupTerminationUnconfirmed, result.failed.terminate);
    try std.testing.expectEqual(1, audit.wait_calls);
    try std.testing.expectEqual(1, audit.reaps);
    try std.testing.expectEqual(0, audit.signal_attempts_after_reap);
}

fn exerciseOwnerCancellation(io: std.Io, options: Options) !void {
    const allocator = std.testing.allocator;
    var result = runControlled(allocator, io, options, .{
        .control = .{ .task_cancellation = true },
        .pump = options.stdin.len != 0,
        .hooks = .{ .terminate_grace = .fromMilliseconds(5) },
    });
    defer result.deinit(allocator);
    try std.testing.expect(result == .canceled and result.canceled == .started);
    var next = runLocal(allocator, io, .{ .argv = &.{"true"} }, null);
    defer next.deinit(allocator);
    try std.testing.expect(next == .canceled and next.canceled == .not_started);
    try std.testing.expectError(error.Canceled, io.checkCancel());
}

fn checkOwnerCancellation(io: std.Io, script: []const u8, input: []const u8) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const argv = [_][]const u8{ "/bin/sh", "-c", script };
    var future = try io.concurrent(exerciseOwnerCancellation, .{ io, Options{
        .argv = &argv,
        .cwd = .{ .dir = tmp.dir },
        .stdin = input,
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    } });
    errdefer _ = future.cancel(io) catch {};
    // A bounded fixture keeps a lost stop signal from hanging the test.
    for (0..500) |_| {
        tmp.dir.access(io, "ready", .{}) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(2), .awake);
                continue;
            },
            else => return err,
        };
        break;
    } else return error.ChildNotReady;
    try future.cancel(io);
    try expectDescendantStopped(tmp.dir, io);
    const pid = try readTestPid(tmp.dir, io, "ready");
    try std.testing.expect(!try processExists(pid));
}

test "process cancel reaches the owner in capture, after EOF and during a blocked write" {
    try requireControlledProcessTest();
    const fixture = "trap '' TERM HUP; " ++ held_descendant ++
        "\nprintf %s $$ > ready; exec sleep 6";
    const io = std.testing.io;
    try checkOwnerCancellation(io, fixture, "");
    try checkOwnerCancellation(io, "exec 1>&- 2>&-; " ++ fixture, "");
    const payload = try std.testing.allocator.alloc(u8, 512 * 1024);
    defer std.testing.allocator.free(payload);
    @memset(payload, 'x');
    try checkOwnerCancellation(io, fixture, payload);
}

test "process group capture retains remote cancellation until the pipes close" {
    try requireControlledProcessTest();
    const io = std.testing.io;
    var canceled: std.atomic.Value(u64) = .init(0);
    const options: Options = .{
        .argv = &.{ "/bin/sh", "-c", "sleep 6 & exit 0" },
        .stdout_limit = .limited(64),
        .stderr_limit = .limited(64),
    };
    for ([_]bool{ false, true }) |manual| {
        const deadline = std.Io.Clock.Timestamp.fromNow(io, .{
            .raw = .fromMilliseconds(if (manual) 3000 else 150),
            .clock = .awake,
        });
        const control: ProcessControl = .{
            .deadline = deadline,
            .cancellation = if (manual) .{
                .canceled_generation = &canceled,
                .generation = 7,
            } else null,
        };
        var request = if (manual)
            try io.concurrent(cancellationAfter, .{ io, &canceled, 7 })
        else
            null;
        defer if (request) |*future| {
            _ = future.cancel(io) catch {};
        };
        var result = runCapturedControlledInternal(
            std.testing.allocator,
            io,
            options,
            .sensitive,
            control,
            .{ .terminate_grace = .fromMilliseconds(10) },
        );
        defer result.deinit(std.testing.allocator);
        if (manual) {
            try std.testing.expect(result == .canceled and result.canceled == .started);
        } else {
            try std.testing.expect(result == .timed_out and result.timed_out == .started);
        }
    }
}
