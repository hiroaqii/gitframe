//! Owned state shared by the remote workflow controller and repository
//! replacement invalidation. The state vocabulary is lower-level than either
//! coordinator, so both callers keep typed access without importing a peer.

const std = @import("std");
const meta_text = @import("../../metadata.zig");

const app_push_retry = @import("../push_retry.zig");
const remote_request = @import("../remote_request.zig");
const app_state = @import("../state.zig");
const app_actions = @import("../actions.zig");

pub const RemoteOwner = struct {
    origin: @import("../effect_origin.zig").PageOrigin,
    root_identity: @import("../../repo/root_capability.zig").Identity,
};

/// Only the public message reaches this layer. Keep the original for copy
/// and one stable layout for drawing, scrolling, and resize events.
pub const ErrorMessage = struct {
    raw: []u8,
    display: ?[]u8,

    pub fn init(allocator: std.mem.Allocator, message: []const u8) !ErrorMessage {
        const raw = try allocator.dupe(u8, message);
        errdefer allocator.free(raw);
        return .{ .raw = raw, .display = try displayAlloc(allocator, raw) };
    }

    pub fn text(self: ErrorMessage) []const u8 {
        return self.display orelse self.raw;
    }

    fn deinit(self: ErrorMessage, allocator: std.mem.Allocator) void {
        if (self.display) |bytes| allocator.free(bytes);
        allocator.free(self.raw);
    }

    fn displayAlloc(allocator: std.mem.Allocator, raw: []const u8) !?[]u8 {
        const text_bytes = std.mem.trimEnd(u8, raw, "\r\n");
        var out: std.Io.Writer.Allocating = .init(allocator);
        defer out.deinit();
        var lines = std.mem.splitScalar(u8, text_bytes, '\n');
        var first = true;
        while (lines.next()) |line| {
            if (!first) try out.writer.writeByte('\n');
            first = false;
            const data = meta_text.beforeLf(line);
            try meta_text.writeField(&out.writer, data);
        }
        if (std.mem.eql(u8, out.written(), text_bytes)) return null;
        return try out.toOwnedSlice();
    }
};

pub const State = struct {
    owner: ?RemoteOwner = null,
    push_confirmation: ?app_state.PushConfirmation = null,
    pull_confirmation: ?app_state.PullConfirmation = null,
    remote_error_operation: ?app_state.GitErrorOperation = null,
    remote_error_message: ?ErrorMessage = null,
    push_retry: app_push_retry.Model = .{},
    branch_switch: app_state.BranchSwitchState = .{},
    branch_switch_load_generation: u64 = 0,
    branch_switch_load_pending: ?u64 = null,
    branch_switch_pending: ?struct {
        token: app_actions.PendingAction,
        owner: app_state.BranchSwitchOwner,
    } = null,
    action_control: remote_request.RemoteActionControl = .{},
    canceling_generation: ?u64 = null,
    quit_after_remote_terminal: bool = false,

    pub fn deinit(self: *State, allocator: std.mem.Allocator) void {
        if (self.push_confirmation) |*confirmation| confirmation.deinit(allocator);
        if (self.pull_confirmation) |*confirmation| confirmation.deinit(allocator);
        self.push_retry.deinit(allocator);
        self.clearErrorMessage(allocator);
        if (self.branch_switch.hasState()) self.branch_switch.deinit(allocator);
        self.* = .{};
    }

    pub fn clearErrorMessage(self: *State, allocator: std.mem.Allocator) void {
        if (self.remote_error_message) |message| message.deinit(allocator);
        self.remote_error_operation = null;
        self.remote_error_message = null;
    }

    pub fn repositoryInvalidationPort(
        self: *State,
        overlay: *app_state.OverlayState,
    ) RepositoryInvalidationPort {
        return .{ .state = self, .overlay = overlay };
    }

    pub fn clearBranchSwitch(
        self: *State,
        allocator: std.mem.Allocator,
        overlay: *app_state.OverlayState,
    ) void {
        if (self.branch_switch.hasState()) self.branch_switch.deinit(allocator);
        self.branch_switch_load_pending = null;
        if (overlay.isSwitchBranch()) overlay.close();
    }

    fn invalidateBeforeRepositoryReplacement(
        self: *State,
        allocator: std.mem.Allocator,
        overlay: *app_state.OverlayState,
    ) void {
        self.owner = null;
        if (self.push_confirmation) |*confirmation| confirmation.deinit(allocator);
        if (self.pull_confirmation) |*confirmation| confirmation.deinit(allocator);
        self.push_confirmation = null;
        self.pull_confirmation = null;
        if (overlay.isPushBranch() or overlay.isPullBranch()) overlay.close();
        self.clearErrorMessage(allocator);
        if (overlay.isRemoteError()) overlay.close();
        switch (self.push_retry.state) {
            .available, .inspecting => self.push_retry.state.deinit(allocator),
            .idle, .foreground, .finalizing => {},
        }
        self.clearBranchSwitch(allocator, overlay);
    }
};

/// Narrow synchronous capability for repository-session invalidation. The
/// root composes this short-lived port; consumers cannot reach unrelated
/// remote workflow operations or retain a whole application context.
pub const RepositoryInvalidationPort = struct {
    state: *State,
    overlay: *app_state.OverlayState,

    pub fn clearBranchSwitch(
        self: RepositoryInvalidationPort,
        allocator: std.mem.Allocator,
    ) void {
        self.state.clearBranchSwitch(allocator, self.overlay);
    }

    pub fn invalidateBeforeRepositoryReplacement(
        self: RepositoryInvalidationPort,
        allocator: std.mem.Allocator,
    ) void {
        self.state.invalidateBeforeRepositoryReplacement(allocator, self.overlay);
    }
};
