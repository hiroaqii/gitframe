const std = @import("std");
const chasen = @import("chasen");
const ui = chasen.ui;
const keymap = @import("keymap");
const App = @import("../../app.zig").App;
const stash = @import("../stash.zig");
const input = @import("../input.zig");
const actions = @import("../actions.zig");
const message = @import("../message.zig");
const root_capability = @import("../../repo/root_capability.zig");
const git_status = @import("../../git/status.zig");
const branch_status = @import("../../git/branch_status.zig");
const oid = "0123456789012345678901234567890123456789";

test "stash routing respects effective binding and existing input owners" {
    const s: chasen.Key = .{ .codepoint = 's' };
    try std.testing.expect(input.keyToMsg(.{}, s).?.stash == .open);
    const capital_s: chasen.Key = .{ .codepoint = 'S' };
    try std.testing.expect(input.keyToMsg(.{}, capital_s).?.stash == .open_list);
    try std.testing.expect((input.keyToMsg(.{}, .{ .codepoint = 's', .mods = .{ .shift = true } }) orelse return error.TestUnexpectedResult).stash == .open_list);
    for ([_]input.KeyContext{
        .{ .active_page = .repository },          .{ .active_page = .history },                  .{ .active_page = .compare },
        .{ .help_mode = true },                   .{ .branch_switch_mode = true },               .{ .remote_error_mode = true },
        .{ .changes = .{ .search_mode = true } }, .{ .changes = .{ .file_search_mode = true } }, .{ .changes = .{ .selection_owner = .keyboard_line } },
        .{ .active_selection_gesture = true },    .{ .commit_panel_mode = true },
    }) |context| {
        if (input.keyToMsg(context, s)) |msg| try std.testing.expect(msg != .stash);
        if (input.keyToMsg(context, capital_s)) |msg| try std.testing.expect(msg != .stash);
    }
    var config: keymap.Config = .{};
    config.set(.create_stash, .{ .plain_codepoint = ',' });
    config.set(.commit, .{ .plain_codepoint = 's' });
    config.set(.stash_list, .{ .plain_codepoint = ';' });
    try std.testing.expect(keymap.validateConfig(config));
    const effective = keymap.Effective.fromConfig(config);
    try std.testing.expect(input.keyToMsg(.{ .keymap = effective }, .{ .codepoint = ',' }).?.stash == .open);
    try std.testing.expect(input.keyToMsg(.{ .keymap = effective }, .{ .codepoint = ';' }).?.stash == .open_list);
    try std.testing.expect(input.keyToMsg(.{ .keymap = effective, .changes = .{ .keymap = effective } }, s).? != .stash);
}

test "stash message owns q s space and paste with a UTF-8 byte bound" {
    const allocator = std.testing.allocator;
    var dialog = stash.Create{
        .snapshot = try stash.Snapshot.init(allocator, "/repo", 1, .{ .device = 1, .inode = 2 }, "main", oid),
        .message = try ui.TextInput.init(allocator, stash.Create.message_options),
        .focus = .message,
    };
    defer dialog.deinit(allocator);
    const context: input.KeyContext = .{ .create_stash = &dialog };
    for ("q s", 0..) |cp, index| {
        const msg = input.keyToMsg(context, .{ .codepoint = cp, .text = "q s"[index..][0..1] }).?;
        try std.testing.expectEqual(.handled, try dialog.message.applyEvent(msg.stash_input));
    }
    _ = try dialog.message.applyEvent(.{ .paste = "\r\n\t\x00界" });
    try std.testing.expectEqualStrings("q s   界", dialog.message.text());
    const formatted = try dialog.gitMessage(allocator);
    defer allocator.free(formatted);
    try std.testing.expectEqualStrings("GitFrame [main]: q s   界", formatted);
    try dialog.edit(.clear);
    for ([_]u21{ '\n', 0x7f, 0x85, 0x110000 }) |cp| try dialog.edit(.{ .insert = cp });
    try std.testing.expectEqualStrings("", dialog.message.text());
    for (0..170) |_| try dialog.edit(.{ .insert = '界' });
    try dialog.edit(.{ .insert = '界' });
    try dialog.edit(.{ .insert = 'a' });
    try dialog.edit(.{ .insert = 'b' });
    try dialog.edit(.{ .insert = 'c' });
    try std.testing.expectEqual(@as(usize, 512), dialog.message.text().len);
    try std.testing.expect(std.mem.endsWith(u8, dialog.message.text(), "ab"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(dialog.message.text()));
    for ([_]struct { key: u21, action: stash.Msg }{
        .{ .key = chasen.Key.enter, .action = .confirm },
        .{ .key = chasen.Key.tab, .action = .tab },
        .{ .key = chasen.Key.escape, .action = .cancel },
    }) |shortcut| {
        const msg = input.keyToMsg(context, .{ .codepoint = shortcut.key }).?;
        try std.testing.expectEqual(shortcut.action, msg.stash);
    }
    dialog.focus = .scope;
    try std.testing.expect(input.keyToMsg(context, .{ .codepoint = 'q' }) == null);
}

const Harness = struct {
    tmp: std.testing.TmpDir,
    app: App,

    fn init() !Harness {
        const allocator = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
        defer allocator.free(root);
        var app = App{ .allocator = allocator, .config = .{ .source = .unstaged }, .terminal_size = .{ .width = 120, .height = 32 } };
        app.repo_session.repo_state.discovery = .{ .single_repo = .{
            .label = try allocator.dupe(u8, "fixture"),
            .display_path = try allocator.dupe(u8, root),
            .canonical_root = try allocator.dupe(u8, root),
        } };
        errdefer app.repo_session.deinit(allocator);
        app.repo_session.repo_state.root = try root_capability.RootCapability.openCanonical(root);
        var status = try git_status.StatusBundle.parseOwned(allocator, "MM mixed\x00?? new\x00");
        defer status.deinit();
        try app.pages.changes.git_status.replace(root, &status);
        errdefer app.pages.changes.deinit(allocator);
        var builder = branch_status.Builder.init(allocator);
        errdefer builder.deinit();
        try builder.setBranchHead("main");
        try builder.setOid(oid);
        var branch = builder.finish();
        defer branch.deinit();
        try app.pages.changes.branch_status.replace(root, &branch);
        _ = app.pages.changes.activation.activate(app.repo_session.view().epoch(), .fresh, .fresh, .fresh);
        return .{ .tmp = tmp, .app = app };
    }

    fn deinit(self: *Harness) void {
        const allocator = std.testing.allocator;
        self.app.stash_workflow.deinit(allocator);
        self.app.remote_workflow.deinit(allocator);
        self.app.pages.changes.deinit(allocator);
        self.app.repo_session.deinit(allocator);
        self.tmp.cleanup();
    }

    fn dispatch(self: *Harness, ctx: *chasen.Ctx(message.Msg), event: chasen.Event) !void {
        const msg = self.app.handleEvent(event) orelse return error.ExpectedStashInput;
        try self.app.update(msg, ctx);
    }

    fn openMessage(self: *Harness, ctx: *chasen.Ctx(message.Msg)) !void {
        try self.dispatch(ctx, .{ .key_press = .{ .codepoint = 's' } });
        try self.dispatch(ctx, .{ .key_press = .{ .codepoint = chasen.Key.tab } });
        try std.testing.expectEqual(.message, self.app.stash_workflow.create.?.focus);
    }
};

test "ignored stash keys preserve diagnostics and waiting transitions" {
    var harness = try Harness.init();
    defer harness.deinit();
    var ctx: chasen.testing.TestCtx(message.Msg) = undefined;
    ctx.init(std.testing.allocator, std.testing.io);
    defer ctx.deinit();
    try harness.openMessage(&ctx.ctx);
    const app = &harness.app;
    app.pages.changes.activation.state.active.members.status = .failed;
    try harness.dispatch(&ctx.ctx, .{ .key_press = .{ .codepoint = chasen.Key.enter } });
    const stale = "stash target is stale; cancel and reload";
    try std.testing.expectEqualStrings(stale, app.pages.changes.status.text());
    app.status.set("stash target changed", .{});
    for ([_]chasen.Key{
        .{ .codepoint = chasen.Key.f3 },
        .{ .codepoint = 'x', .text = "x", .mods = .{ .ctrl = true } },
    }) |key| {
        ctx.resetTransient();
        app.screen_transition.arm(@import("../page.zig").RequestIdentity.changes(1, 2));
        if (app.handleEvent(.{ .key_press = key })) |msg| {
            try app.update(msg, &ctx.ctx);
            try std.testing.expect(ctx.redrawSuppressed());
        }
        try std.testing.expectEqualStrings("stash target changed", app.status.text());
        try std.testing.expectEqualStrings(stale, app.pages.changes.status.text());
        try std.testing.expect(app.screen_transition == .waiting);
        try std.testing.expectEqualStrings("", app.stash_workflow.dialog().?.message.text());
    }

    ctx.resetTransient();
    app.screen_transition = .{ .running = 1 };
    try harness.dispatch(&ctx.ctx, .{ .key_press = .{ .codepoint = chasen.Key.f3 } });
    try std.testing.expect(app.screen_transition == .idle);
    try std.testing.expect(!ctx.redrawSuppressed());
    try std.testing.expectEqualStrings("stash target changed", app.status.text());
    try std.testing.expectEqualStrings(stale, app.pages.changes.status.text());

    ctx.resetTransient();
    try harness.dispatch(&ctx.ctx, .{ .key_press = .{ .codepoint = 'x', .text = "x" } });
    try std.testing.expectEqualStrings("x", app.stash_workflow.dialog().?.message.text());
    try std.testing.expectEqualStrings("", app.status.text());
    try std.testing.expectEqualStrings("", app.pages.changes.status.text());
    try std.testing.expect(!ctx.redrawSuppressed());

    app.pages.changes.status.set(stale, .{});
    try harness.dispatch(&ctx.ctx, .{ .paste = "" });
    try std.testing.expectEqualStrings("", app.pages.changes.status.text());
    try std.testing.expectEqualStrings("x", app.stash_workflow.dialog().?.message.text());
}

test "stash message rejects an oversized key and pastes the scalars that fit" {
    var harness = try Harness.init();
    defer harness.deinit();
    var ctx: chasen.testing.TestCtx(message.Msg) = undefined;
    ctx.init(std.testing.allocator, std.testing.io);
    defer ctx.deinit();
    try harness.openMessage(&ctx.ctx);
    const field = &harness.app.stash_workflow.create.?.message;
    const prefix: [510]u8 = @splat('x');
    try harness.dispatch(&ctx.ctx, .{ .paste = &prefix });
    try harness.dispatch(&ctx.ctx, .{ .key_press = .{
        .codepoint = chasen.Key.multicodepoint,
        .text = "a界bc",
    } });
    try std.testing.expectEqualStrings(&prefix, field.text());
    try std.testing.expectEqual(prefix.len, field.cursor);
    try harness.dispatch(&ctx.ctx, .{ .paste = "a界bc" });
    try std.testing.expectEqualStrings(prefix ++ "ab", field.text());
}

test "stash message inserts a whole flag before another regional indicator during a transition" {
    var harness = try Harness.init();
    defer harness.deinit();
    var ctx: chasen.testing.TestCtx(message.Msg) = undefined;
    ctx.init(std.testing.allocator, std.testing.io);
    defer ctx.deinit();
    try harness.openMessage(&ctx.ctx);
    const dialog = &harness.app.stash_workflow.create.?;
    const flag = "🇫🇷";
    var text: [flag.len]u8 = undefined;
    for ([_]chasen.Event{
        .{ .key_press = .{ .codepoint = chasen.Key.multicodepoint, .text = &text } },
        .{ .paste = &text },
    }) |event| {
        try dialog.edit(.clear);
        try dialog.edit(.{ .insert = '🇮' });
        try dialog.edit(.home);
        text = flag.*;
        harness.app.screen_transition = .{ .running = 1 };
        try harness.dispatch(&ctx.ctx, event);
        @memset(&text, 'x');
        try std.testing.expect(harness.app.screen_transition == .idle);
        try std.testing.expectEqualStrings("🇫🇷🇮", dialog.message.text());
        try std.testing.expectEqual(flag.len, dialog.message.cursor);
    }
}

test "stash confirmation survives auto reload, revalidates targets and refreshes exact failure" {
    const allocator = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    const app = &harness.app;
    var ctx: chasen.testing.TestCtx(message.Msg) = undefined;
    ctx.init(allocator, std.testing.io);
    defer ctx.deinit();
    try app.update(.{ .stash = .open }, &ctx.ctx);
    try std.testing.expect(app.overlay.isCreateStash());
    app.pages.changes.activation.state.active.members.status = .failed;
    try app.update(.{ .stash = .confirm }, &ctx.ctx);
    try std.testing.expectEqual(@as(usize, 0), ctx.pendingTaskCount());
    try std.testing.expect(app.stash_workflow.create != null);
    app.pages.changes.activation.state.active.members.status = .fresh;
    const original_head = app.pages.changes.branch_status.status.head;
    app.pages.changes.branch_status.status.head = .{ .branch = "other" };
    try app.update(.{ .stash = .confirm }, &ctx.ctx);
    try std.testing.expectEqual(@as(usize, 0), ctx.pendingTaskCount());
    app.pages.changes.branch_status.status.head = original_head;
    app.pages.changes.branch_status.status.oid = "advanced on the same branch";
    app.pages.changes.load.state = .{ .empty = .no_changes };
    app.reload_policy = .{ .activation = .forced, .interval_ns = 3 * std.time.ns_per_s };
    try app.update(.{ .stash = .tab }, &ctx.ctx);
    try harness.dispatch(&ctx.ctx, .{ .paste = "kept through reload" });
    try app.update(.auto_reload_tick, &ctx.ctx);
    try std.testing.expectEqualStrings("kept through reload", app.stash_workflow.create.?.message.text());
    try std.testing.expectEqual(.pending, app.pages.changes.activation.state.active.members.status);
    try std.testing.expectEqual(@as(usize, 3), ctx.pendingTaskCount());
    var reads = [_]chasen.testing.TestTask(message.Msg){ ctx.takeTask(0).?, ctx.takeTask(0).?, ctx.takeTask(0).? };
    defer for (&reads) |*task| task.deinit();
    try app.update(.{ .stash = .tab }, &ctx.ctx);
    try app.update(.{ .stash = .scope_next }, &ctx.ctx);
    try std.testing.expectEqual(.staged, app.stash_workflow.create.?.scope);
    try app.update(.{ .stash = .confirm }, &ctx.ctx);
    try std.testing.expect(app.action_runtime.view().hasPending());
    try std.testing.expect(!app.pages.changes.repository_read_authority.mayStartRepositoryRead());
    try std.testing.expectEqual(@as(usize, 1), ctx.pendingTaskCount());
    var tasks = ctx.takeTask(0).?;
    defer tasks.deinit();
    var finished = try tasks.fail(error.ConcurrencyUnavailable);
    // Reads started before the mutation must drain without changing its inputs.
    for (&reads) |*task| try app.update(try task.fail(error.ConcurrencyUnavailable), &ctx.ctx);
    // A late, different token must neither reopen the fence nor touch the current owner.
    try app.update(.{ .action_finished = .{ .create_stash = .{
        .pending = .{ .generation = finished.action_finished.create_stash.pending.generation + 1, .kind = .create_stash },
        .snapshot = try finished.action_finished.create_stash.snapshot.clone(allocator),
        .scope = .all,
        .result = .{ .operation = .ok },
    } } }, &ctx.ctx);
    try std.testing.expect(app.action_runtime.view().hasPending());
    finished.action_finished.create_stash.result.saved_oid = try allocator.dupe(u8, oid);
    try app.update(finished, &ctx.ctx);
    try std.testing.expect(!app.action_runtime.view().hasPending());
    try std.testing.expect(app.pages.changes.repository_read_authority.mayStartRepositoryRead());
    try std.testing.expect(app.overlay.isRemoteError());
    try std.testing.expect(std.mem.indexOf(
        u8,
        app.remote_workflow.remote_error_message.?.raw,
        oid,
    ) != null);
    try std.testing.expectEqual(@as(usize, 3), ctx.pendingTaskCount());
}

test "stash verification cancellation preserves a known command result and reloads" {
    const allocator = std.testing.allocator;
    for ([_]bool{ true, false }) |succeeded| {
        var harness = try Harness.init();
        defer harness.deinit();
        const app = &harness.app;
        var ctx: chasen.testing.TestCtx(message.Msg) = undefined;
        ctx.init(allocator, std.testing.io);
        defer ctx.deinit();
        try app.update(.{ .stash = .open }, &ctx.ctx);
        try app.update(.{ .stash = .confirm }, &ctx.ctx);
        var task = ctx.takeTask(0).?;
        defer task.deinit();
        var result = try task.fail(error.ConcurrencyUnavailable);
        result.action_finished.create_stash.result = .{
            .operation = if (succeeded) .ok else .{ .failed_static = "save refused" },
            .inspection_stop = .before_update,
        };
        try app.update(result, &ctx.ctx);
        try std.testing.expect(!app.action_runtime.view().hasPending());
        try std.testing.expect(ctx.pendingTaskCount() > 0);
        try std.testing.expectEqual(!succeeded, app.overlay.isRemoteError());
        if (succeeded) {
            try std.testing.expectEqualStrings(
                "stash command succeeded. Verification canceled. Inspect Stashes",
                app.pages.changes.status.text(),
            );
        } else {
            try std.testing.expectEqualStrings(
                "save refused\n\nVerification canceled. Inspect Stashes",
                app.remote_workflow.remote_error_message.?.raw,
            );
        }
    }
}

test "stash queued task owns its snapshot after dialog close and cleans undelivered results" {
    const allocator = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    var ctx: chasen.testing.TestCtx(message.Msg) = undefined;
    ctx.init(allocator, std.testing.io);
    defer ctx.deinit();
    try harness.app.update(.{ .stash = .open }, &ctx.ctx);
    try harness.app.update(.{ .stash = .confirm }, &ctx.ctx);
    try std.testing.expect(harness.app.stash_workflow.create == null);
    var tasks = ctx.takeTask(0).?;
    defer tasks.deinit();
    var msg = try tasks.fail(error.ConcurrencyUnavailable);
    try std.testing.expectEqualStrings(oid, msg.action_finished.create_stash.snapshot.oid);
    try std.testing.expectEqualStrings("main", msg.action_finished.create_stash.snapshot.branch.?);
    msg.deinitUndelivered(allocator);
}

test "stash catalog owns routing and generations; apply cancellation and exact failure reload" {
    const allocator = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    const app = &harness.app;
    var ctx: chasen.testing.TestCtx(message.Msg) = undefined;
    ctx.init(allocator, std.testing.io);
    defer ctx.deinit();
    try app.update(.{ .stash = .open_list }, &ctx.ctx);
    var old_task = ctx.takeTask(0).?;
    defer old_task.deinit();
    const generation = app.stash_workflow.load_generation;
    try app.update(.{ .stash = .close_list }, &ctx.ctx);
    try app.update(.{ .stash = .open_list }, &ctx.ctx);
    var current_task = ctx.takeTask(0).?;
    defer current_task.deinit();
    try app.update(try old_task.fail(error.ConcurrencyUnavailable), &ctx.ctx);
    try std.testing.expectEqual(generation + 1, app.stash_workflow.catalog.?.pending.?);
    var loaded = try current_task.fail(error.ConcurrencyUnavailable);
    const bytes = try allocator.dupe(u8, "saved message");
    const entries = try allocator.alloc(@import("../../git/stash.zig").Entry, 1);
    entries[0] = .{ .selector = "stash@{0}", .oid = oid, .message = bytes, .created = 1000 };
    loaded.load_finished.shell.stash_list.result = .{ .loaded = .{ .bytes = bytes, .entries = entries } };
    try app.update(loaded, &ctx.ctx);
    const catalog = app.stash_workflow.list().?;
    try std.testing.expect(catalog.pending == null);
    try std.testing.expect(input.keyToMsg(.{ .stash_catalog = catalog }, .{ .codepoint = chasen.Key.enter }) == null);
    try std.testing.expect(input.keyToMsg(.{ .stash_catalog = catalog }, .{ .codepoint = 's' }) == null);
    try std.testing.expect(input.eventToMsg(.{ .stash_catalog = catalog, .command_line_active = true }, .{ .paste = "ignored" }) == null);
    const space = input.keyToMsg(.{ .stash_catalog = catalog }, .{ .codepoint = ' ' }).?;
    try app.update(space, &ctx.ctx);
    try std.testing.expectEqualStrings("stash@{0}", catalog.confirmation.?.selector);
    try std.testing.expect(input.keyToMsg(.{ .stash_catalog = catalog }, .{ .codepoint = ' ' }) == null);
    try app.update(input.keyToMsg(.{ .stash_catalog = catalog }, .{ .codepoint = 'q' }).?, &ctx.ctx);
    try std.testing.expect(catalog.confirmation == null);
    try std.testing.expectEqual(@as(usize, 0), ctx.pendingTaskCount());
    try app.update(space, &ctx.ctx);
    const original_head = app.pages.changes.branch_status.status.oid;
    app.pages.changes.branch_status.status.oid = "different head";
    try app.update(.{ .stash = .confirm_selection }, &ctx.ctx);
    try std.testing.expectEqual(@as(usize, 0), ctx.pendingTaskCount());
    app.pages.changes.branch_status.status.oid = original_head;
    app.pages.changes.activation.state.active.members.status = .pending;
    app.pages.changes.activation.state.active.members.branch = .pending;
    try app.update(.{ .stash = .confirm_selection }, &ctx.ctx);
    try std.testing.expect(app.stash_workflow.catalog == null);
    try std.testing.expect(app.action_runtime.view().hasPending());
    try std.testing.expect(!app.pages.changes.repository_read_authority.mayStartRepositoryRead());
    var task = ctx.takeTask(0).?;
    defer task.deinit();
    const finished = try task.fail(error.ConcurrencyUnavailable);
    const apply_result = finished.action_finished.stash_selection;
    try std.testing.expectEqualStrings("saved message", apply_result.confirmation.message);
    try app.update(.{ .action_finished = .{ .stash_selection = .{
        .pending = .{ .kind = .apply_stash, .generation = apply_result.pending.generation + 1 },
        .confirmation = try apply_result.confirmation.clone(allocator),
        .result = .{ .operation = .ok },
    } } }, &ctx.ctx);
    try std.testing.expect(app.action_runtime.view().hasPending());
    try app.update(finished, &ctx.ctx);
    try std.testing.expect(!app.action_runtime.view().hasPending());
    try std.testing.expect(app.overlay.isRemoteError());
    try std.testing.expectEqual(.apply_stash, app.remote_workflow.remote_error_operation.?);
    try std.testing.expect(std.mem.indexOf(
        u8,
        app.remote_workflow.remote_error_message.?.raw,
        "Stash retained",
    ) != null);
    try std.testing.expectEqual(@as(usize, 3), ctx.pendingTaskCount());
}

test "stash drop confirmation owns input and returns from error to the refreshed list" {
    const allocator = std.testing.allocator;
    var harness = try Harness.init();
    defer harness.deinit();
    const app = &harness.app;
    var ctx: chasen.testing.TestCtx(message.Msg) = undefined;
    ctx.init(allocator, std.testing.io);
    defer ctx.deinit();
    try app.update(.{ .stash = .open_list }, &ctx.ctx);
    try app.update(.{ .stash = .{ .request_selection = .drop } }, &ctx.ctx);
    try std.testing.expect(app.stash_workflow.catalog.?.confirmation == null);
    var load_task = ctx.takeTask(0).?;
    defer load_task.deinit();
    var loaded = try load_task.fail(error.ConcurrencyUnavailable);
    const bytes = try allocator.dupe(u8, "drop target");
    const entries = try allocator.alloc(@import("../../git/stash.zig").Entry, 1);
    entries[0] = .{ .selector = "stash@{0}", .oid = oid, .message = bytes, .created = 1000 };
    loaded.load_finished.shell.stash_list.result = .{ .loaded = .{ .bytes = bytes, .entries = entries } };
    try app.update(loaded, &ctx.ctx);
    const d = chasen.Event{ .key_press = .{ .codepoint = 'd' } };
    try app.update(app.handleEvent(d).?, &ctx.ctx);
    try std.testing.expectEqual(.drop, app.stash_workflow.catalog.?.confirmation.?.action);
    try std.testing.expect(app.handleEvent(.{ .key_press = .{ .codepoint = ' ' } }) == null);
    try app.update(app.handleEvent(.{ .key_press = .{ .codepoint = chasen.Key.escape } }).?, &ctx.ctx);
    try std.testing.expect(app.stash_workflow.catalog.?.confirmation == null);
    try std.testing.expectEqual(@as(usize, 0), ctx.pendingTaskCount());
    try app.update(app.handleEvent(d).?, &ctx.ctx);
    const enter = chasen.Event{ .key_press = .{ .codepoint = chasen.Key.enter } };
    // Queue rejection keeps confirmation available, without acquiring a mutation fence.
    try ctx.fillTaskSlots(16);
    try app.update(app.handleEvent(enter).?, &ctx.ctx);
    ctx.discardPendingTasks();
    try std.testing.expect(app.stash_workflow.catalog.?.confirmation != null);
    try std.testing.expect(!app.action_runtime.view().hasPending());
    try app.update(app.handleEvent(enter).?, &ctx.ctx);
    var task = ctx.takeTask(0).?;
    defer task.deinit();
    var finished = try task.fail(error.ConcurrencyUnavailable);
    const target = &finished.action_finished.stash_selection;
    try std.testing.expectEqual(.drop_stash, target.pending.kind);
    try app.update(.{ .action_finished = .{ .stash_selection = .{
        .pending = .{ .kind = .drop_stash, .generation = target.pending.generation + 1 },
        .confirmation = try target.confirmation.clone(allocator),
        .result = .{ .operation = .ok },
    } } }, &ctx.ctx);
    try std.testing.expect(app.action_runtime.view().hasPending());
    // A nonzero Git terminal with an actual empty refresh must not revive the old row.
    target.result.operation = .{ .failed_static = "drop failed after external removal" };
    target.result.refreshed_catalog = .{ .loaded = .{ .bytes = try allocator.dupe(u8, ""), .entries = try allocator.alloc(@import("../../git/stash.zig").Entry, 0) } };
    try app.update(finished, &ctx.ctx);
    try std.testing.expect(app.overlay.isRemoteError());
    try std.testing.expect(app.handleEvent(d) == null);
    try std.testing.expect(app.handleEvent(.{ .key_press = .{ .codepoint = ' ' } }) == null);
    try std.testing.expectEqual(@as(usize, 3), ctx.pendingTaskCount());
    try std.testing.expect(!app.action_runtime.view().hasPending());
    try std.testing.expect(app.pages.changes.repository_read_authority.mayStartRepositoryRead());
    try app.update(app.handleEvent(enter).?, &ctx.ctx);
    try std.testing.expect(app.overlay.isStashes());
    try std.testing.expectEqual(@as(usize, 0), app.stash_workflow.catalog.?.focus.len);
    try std.testing.expectEqual(@as(usize, 0), app.stash_workflow.catalog.?.focus.index);
    try app.update(app.handleEvent(d).?, &ctx.ctx);
    try std.testing.expect(app.stash_workflow.catalog.?.confirmation == null);
    try std.testing.expect(app.handleEvent(enter) == null);
}
