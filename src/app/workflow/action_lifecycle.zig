//! Sole owner for Git action launch/terminal correlation and spinner state.
//!
//! Task launchers prepare owned payloads, but only this controller commits an
//! accepted launch. Mutating launches close Changes read authority in the same
//! synchronous transition; exact terminals reopen it before retiring the
//! action token. The controller owns no task payloads.

const std = @import("std");
const builtin = @import("builtin");
const chasen = @import("chasen");

const app_actions = @import("../actions.zig");
const app_message = @import("../message.zig");
const action_fence = @import("../pages/changes/action_fence.zig");

const spinner_timer_id = "gitframe.git_action_spinner";
const spinner_interval_ns = 120 * std.time.ns_per_ms;

pub const ActionRuntime = struct {
    pending: ?PendingOwner = null,
    generation_value: u64 = 0,
    local_stop: std.atomic.Value(u64) = .init(0),
    spinner_tick: u8 = 0,
    spinner_timer: union(enum) { stopped, running: u64, failed: u64 } = .stopped,

    pub fn view(self: *const ActionRuntime) View {
        return .{ .runtime = self };
    }
};

pub const View = struct {
    runtime: *const ActionRuntime,

    pub fn hasPending(self: View) bool {
        return self.runtime.pending != null;
    }

    pub fn acceptedPending(self: View) ?app_actions.PendingAction {
        const owner = self.runtime.pending orelse return null;
        return if (owner.phase == .accepted) owner.token else null;
    }

    pub fn localGeneration(self: View) ?u64 {
        const pending = self.acceptedPending() orelse return null;
        return if (pending.kind.isRemote()) null else pending.generation;
    }

    pub fn localCanceling(self: View) bool {
        const owner = self.localGeneration() orelse return false;
        return self.runtime.local_stop.load(.acquire) == owner;
    }

    pub fn generation(self: View) u64 {
        return self.runtime.generation_value;
    }

    pub fn isCurrent(self: View, pending_action: app_actions.PendingAction) bool {
        const owner = self.runtime.pending orelse return false;
        return owner.matches(pending_action);
    }

    pub fn isAccepted(self: View, pending_action: app_actions.PendingAction) bool {
        const owner = self.runtime.pending orelse return false;
        return owner.matches(pending_action) and owner.phase == .accepted;
    }

    pub fn spinnerTick(self: View) u8 {
        return self.runtime.spinner_tick;
    }

    pub fn spinnerPresentation(self: View) ?SpinnerPresentation {
        const pending_action = self.acceptedPending() orelse return null;
        return .{ .kind = pending_action.kind, .tick = self.runtime.spinner_tick };
    }
};

pub const SpinnerPresentation = struct {
    kind: app_actions.ActionKind,
    tick: u8,
};

pub const PreparedLaunch = struct {
    pending: app_actions.PendingAction,
};

pub const AcceptedLaunch = struct {
    pending: app_actions.PendingAction,
};

const LaunchPhase = enum { preparing, accepted };

const PendingOwner = struct {
    token: app_actions.PendingAction,
    phase: LaunchPhase,

    fn matches(self: PendingOwner, pending_action: app_actions.PendingAction) bool {
        return self.token.generation == pending_action.generation and self.token.kind == pending_action.kind;
    }
};

pub const TerminalTarget = enum {
    current_changes,
    detached_changes,
};

pub const AcceptedTerminal = struct {
    pending: app_actions.PendingAction,
    target: TerminalTarget,
};

pub const TerminalAdmission = union(enum) {
    rejected,
    accepted: AcceptedTerminal,
};

pub const Controller = struct {
    runtime: *ActionRuntime,
    fence: action_fence.Controller,

    pub fn view(self: Controller) View {
        return self.runtime.view();
    }

    pub fn prepare(self: Controller, kind: app_actions.ActionKind) PreparedLaunch {
        if (self.view().hasPending()) @panic("action prepare requires an idle runtime");
        self.runtime.generation_value +%= 1;
        if (self.runtime.generation_value == 0) self.runtime.generation_value = 1;
        self.runtime.local_stop.store(0, .release);
        const pending_action: app_actions.PendingAction = .{
            .generation = self.runtime.generation_value,
            .kind = kind,
            .local_stop = if (kind.isRemote()) null else &self.runtime.local_stop,
        };
        self.runtime.pending = .{ .token = pending_action, .phase = .preparing };
        return .{ .pending = pending_action };
    }

    /// Keep the accepted task and mutation fence until its exact terminal.
    /// A queued task must still run and report that it never launched Git.
    pub fn cancelLocal(self: Controller, generation: u64) void {
        const owner = self.view().localGeneration() orelse return;
        if (generation != owner) return;
        self.runtime.local_stop.store(owner, .release);
    }

    pub fn rejectSpawn(self: Controller, prepared: PreparedLaunch) void {
        const pending_action = prepared.pending;
        const owner = self.runtime.pending orelse
            @panic("action spawn rejection has no preparing owner");
        if (!owner.matches(pending_action) or owner.phase != .preparing) {
            @panic("action spawn rejection did not match its preparing owner");
        }
        self.runtime.pending = null;
    }

    /// Commits a concrete queued task and closes mutation read authority before
    /// returning to the update dispatcher.
    pub fn acceptSpawn(
        self: Controller,
        allocator: std.mem.Allocator,
        prepared: PreparedLaunch,
    ) AcceptedLaunch {
        const pending_action = prepared.pending;
        const owner = if (self.runtime.pending) |*pending_owner| pending_owner else @panic("action launch acceptance has no preparing owner");
        if (!owner.matches(pending_action) or owner.phase != .preparing) {
            @panic("action launch acceptance did not match its preparing owner");
        }
        owner.phase = .accepted;
        if (pending_action.kind.blocksBackgroundAcceptance()) {
            if (!self.fence.closeForAcceptedMutation(allocator, pending_action)) {
                @panic("accepted mutating action could not close Changes read authority");
            }
        }
        return .{ .pending = pending_action };
    }

    /// Accepts only the exact current launched action. Mutations reopen their
    /// matching fence and queue recovery before the runtime becomes idle.
    pub fn finishExact(
        self: Controller,
        allocator: std.mem.Allocator,
        pending_action: app_actions.PendingAction,
        repo_root: []const u8,
        current_changes_root: ?[]const u8,
    ) TerminalAdmission {
        if (!self.view().isAccepted(pending_action)) return .rejected;
        if (pending_action.kind.blocksBackgroundAcceptance() and
            !self.fence.reopenForExactTerminal(pending_action))
        {
            @panic("exact mutating action terminal could not reopen Changes read authority");
        }
        var target: TerminalTarget = .detached_changes;
        if (current_changes_root) |current_root| {
            if (std.mem.eql(u8, current_root, repo_root)) target = .current_changes;
        }
        if (target == .detached_changes and pending_action.kind.blocksBackgroundAcceptance()) {
            self.fence.discardDetachedTerminal(allocator, pending_action);
        }
        self.runtime.pending = null;
        return .{ .accepted = .{
            .pending = pending_action,
            .target = target,
        } };
    }

    pub fn clearMatchingActionCursor(
        self: Controller,
        allocator: std.mem.Allocator,
        generation_value: u64,
    ) void {
        _ = self.fence.clearMatchingActionCursor(allocator, generation_value);
    }

    /// Stale ticks cannot animate a newer action or a failed timer.
    pub fn tick(self: Controller, generation: u64) bool {
        const pending = self.view().acceptedPending() orelse return true;
        if (pending.generation != generation) return true;
        switch (self.runtime.spinner_timer) {
            .running => |running| if (running != generation) return true,
            else => return true,
        }
        self.runtime.spinner_tick +%= 1;
        return false;
    }

    pub fn timerFailed(self: Controller, generation: u64) void {
        const pending = self.view().acceptedPending() orelse return;
        if (pending.generation != generation) return;
        switch (self.runtime.spinner_timer) {
            .running => |running| if (running != generation) return,
            else => return,
        }
        self.runtime.spinner_timer = .{ .failed = generation };
        self.runtime.spinner_tick = 0;
    }

    pub fn reconcileSpinner(self: Controller, ctx: *chasen.Ctx(app_message.Msg)) void {
        if (self.runtime.pending) |owner| {
            if (owner.phase != .accepted) @panic("preparing action crossed the update boundary");
            const generation = owner.token.generation;
            switch (self.runtime.spinner_timer) {
                .running, .failed => |current| if (current == generation) return,
                .stopped => {},
            }
            ctx.timer().every(spinner_timer_id, spinner_interval_ns, .{ .spinner = generation }, timerNotice) catch {
                self.runtime.spinner_timer = .{ .failed = generation };
                self.runtime.spinner_tick = 0;
                return;
            };
            self.runtime.spinner_timer = .{ .running = generation };
            self.runtime.spinner_tick = 0;
            return;
        }

        if (self.runtime.spinner_timer == .stopped) return;
        self.runtime.spinner_timer = .stopped;
        self.runtime.spinner_tick = 0;
        ctx.timer().cancel(spinner_timer_id) catch {};
    }
};

pub fn timerNotice(notice: app_message.Msg.TimerNotice, outcome: chasen.TimerOutcome, _: std.mem.Allocator) ?app_message.Msg {
    return switch (outcome) {
        .fired => .{ .git_action_spinner_tick = notice.spinner },
        .failed => .{ .git_action_spinner_timer_failed = notice.spinner },
    };
}

pub const testing = if (builtin.is_test) struct {
    pub fn installAccepted(
        runtime: *ActionRuntime,
        pending_action: app_actions.PendingAction,
    ) void {
        runtime.generation_value = @max(runtime.generation_value, pending_action.generation);
        runtime.pending = .{ .token = pending_action, .phase = .accepted };
    }

    pub fn clear(runtime: *ActionRuntime) void {
        runtime.pending = null;
    }

    pub fn setSpinner(runtime: *ActionRuntime, tick_value: u8, timer_running: bool) void {
        runtime.spinner_tick = tick_value;
        runtime.spinner_timer = if (timer_running) .{ .running = runtime.generation_value } else .stopped;
    }

    pub fn spinnerTick(runtime: *const ActionRuntime) u8 {
        return runtime.spinner_tick;
    }

    pub fn spinnerTimerRunning(runtime: *const ActionRuntime) bool {
        return runtime.spinner_timer == .running;
    }
} else struct {};

const UnitHarness = if (builtin.is_test) struct {
    const changes_page = @import("../pages/changes.zig");

    runtime: ActionRuntime = .{},
    changes: changes_page.ChangesPageState = .{},

    fn controller(self: *@This()) Controller {
        return .{
            .runtime = &self.runtime,
            .fence = .{
                .read_authority = &self.changes.repository_read_authority,
                .activation = &self.changes.activation,
                .action_cursor = &self.changes.action_cursor,
                .auto_reload = &self.changes.auto_reload,
                .changes_projection = &self.changes.changes_projection,
                .deferred_projection_apply = &self.changes.deferred_projection_apply,
            },
        };
    }

    fn finish(self: *@This(), pending: app_actions.PendingAction) bool {
        return switch (self.controller().finishExact(
            std.testing.allocator,
            pending,
            "",
            null,
        )) {
            .rejected => false,
            .accepted => true,
        };
    }
} else struct {};

test "ActionState tracks current pending action" {
    var harness: UnitHarness = .{};
    const prepared = harness.controller().prepare(.fetch);
    try std.testing.expect(harness.runtime.view().isCurrent(prepared.pending));
    try std.testing.expect(!harness.runtime.view().isAccepted(prepared.pending));

    const accepted = harness.controller().acceptSpawn(std.testing.allocator, prepared);
    try std.testing.expect(harness.runtime.view().isAccepted(accepted.pending));
    try std.testing.expect(harness.finish(accepted.pending));
    try std.testing.expect(!harness.runtime.view().hasPending());
}

test "ActionState cancels only exact preparing owner" {
    var harness: UnitHarness = .{};
    const preparing = harness.controller().prepare(.pull);
    const wrong: app_actions.PendingAction = .{
        .generation = preparing.pending.generation + 1,
        .kind = .pull,
    };
    try std.testing.expect(!harness.runtime.view().isCurrent(wrong));
    try std.testing.expect(harness.runtime.view().isCurrent(preparing.pending));
    harness.controller().rejectSpawn(preparing);
    try std.testing.expect(!harness.runtime.view().hasPending());

    const accepted_prepared = harness.controller().prepare(.fetch);
    const accepted = harness.controller().acceptSpawn(std.testing.allocator, accepted_prepared);
    try std.testing.expect(harness.runtime.view().isAccepted(accepted.pending));
    try std.testing.expect(harness.finish(accepted.pending));
}

test "ActionState scopes local cancellation to an accepted nonzero generation" {
    var harness: UnitHarness = .{};
    harness.runtime.generation_value = std.math.maxInt(u64);
    const actions = harness.controller();
    const prepared = actions.prepare(.switch_branch);
    const view = prepared.pending.cancellation().?;
    try std.testing.expectEqual(1, view.generation);
    actions.cancelLocal(view.generation);
    try std.testing.expect(!view.requested());
    const owner = actions.acceptSpawn(std.testing.allocator, prepared).pending;
    actions.cancelLocal(view.generation);
    try std.testing.expect(view.requested());
    try std.testing.expect(harness.finish(owner));

    const remote = actions.acceptSpawn(std.testing.allocator, actions.prepare(.fetch)).pending;
    try std.testing.expect(remote.cancellation() == null);
    actions.cancelLocal(remote.generation);
    try std.testing.expect(!actions.view().localCanceling());
    try std.testing.expect(harness.finish(remote));
}
