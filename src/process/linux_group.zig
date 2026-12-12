//! Process-group observation while the spawned leader is still waitable.
//! A successful kill(2) alone does not establish that descendants have stopped.
const std = @import("std");
const linux = std.os.linux;
const Pid = std.posix.pid_t;

const max_processes = 65_536;
const unconfirmed = error.GroupTerminationUnconfirmed;

/// Only the direct child belongs to our wait set. Other members may remain
/// visible as zombies until their own parent reaps them.
pub fn terminal(io: std.Io, pgid: Pid) !bool {
    std.debug.assert(pgid > 0);
    const proc = try std.Io.Dir.openDirAbsolute(io, "/proc", .{ .iterate = true });
    defer proc.close(io);
    var entries = proc.iterate();
    var checked: u32 = 0;
    var saw_leader = false;
    while (try entries.next(io)) |entry| {
        if (!std.ascii.isDigit(entry.name[0])) continue;
        if (checked == max_processes) return unconfirmed;
        checked += 1;
        const pid = try std.fmt.parseInt(Pid, entry.name, 10);
        const group = linux.getpgid(pid);
        switch (linux.errno(group)) {
            .SUCCESS => if (group != @as(usize, @intCast(pgid))) continue,
            .SRCH => continue,
            else => return unconfirmed,
        }

        var stat_buf: [1024]u8 = undefined;
        const stat = try readStat(proc, pid, &stat_buf) orelse continue;
        if (!try memberTerminal(stat, pgid)) return false;
        if (pid == pgid) saw_leader = true;
    }
    // A mismatched /proc mount or an incomplete view cannot prove termination.
    if (!saw_leader) return unconfirmed;
    return true;
}

// A process can be reaped after openat succeeds. Read procfs directly:
// ESRCH is an ordinary disappearance here, not an unexpected I/O error.
pub fn readStat(proc: std.Io.Dir, pid: Pid, buf: []u8) !?[]const u8 {
    std.debug.assert(pid > 0);
    var path_buf: [32]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, "{d}/stat", .{pid}, 0);
    const fd: linux.fd_t = while (true) {
        const result = linux.openat(proc.handle, path, .{ .CLOEXEC = true }, 0);
        switch (linux.errno(result)) {
            .SUCCESS => break @intCast(result),
            .INTR => continue,
            .NOENT, .SRCH => return null,
            else => return unconfirmed,
        }
    };
    defer _ = linux.close(fd);
    return readOpenStat(fd, buf);
}

fn readOpenStat(fd: linux.fd_t, buf: []u8) !?[]const u8 {
    std.debug.assert(buf.len > 0);
    while (true) {
        const size = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(size)) {
            .SUCCESS => {
                if (size == 0 or size == buf.len) return unconfirmed;
                return buf[0..size];
            },
            .INTR => continue,
            .NOENT, .SRCH => return null,
            else => return unconfirmed,
        }
    }
}

fn memberTerminal(stat: []const u8, pgid: Pid) !bool {
    // comm can contain spaces, newlines and parentheses. Fields following its
    // last ')' start at 3 (state), then 4 (ppid), 5 (pgrp), ... 20 (threads).
    if (!std.mem.endsWith(u8, stat, "\n")) return unconfirmed;
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return unconfirmed;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    const state = fields.next() orelse return unconfirmed;
    _ = fields.next() orelse return unconfirmed;
    const group = try std.fmt.parseInt(Pid, fields.next() orelse return unconfirmed, 10);
    if (group != pgid or state.len != 1) return unconfirmed;
    if (state[0] != 'Z' and state[0] != 'X') return false;

    // /proc enumerates thread-group leaders. A leader can be a zombie while
    // a surviving worker still holds a pipe or runs a hook.
    for (6..20) |_| _ = fields.next() orelse return unconfirmed;
    const threads = try std.fmt.parseInt(u32, fields.next() orelse return unconfirmed, 10);
    return threads == 1;
}

test "process group Linux terminal state includes the last thread" {
    const prefix = "321 (sh ) worker) Z 1 321 6 7 8 9 10 11 12 13 14 15 16 17 18 19 ";
    try std.testing.expect(try memberTerminal(prefix ++ "1 21 22\n", 321));
    try std.testing.expect(!try memberTerminal(prefix ++ "2 21 22\n", 321));
    try std.testing.expect(!try memberTerminal("321 (sh) R 1 321 6\n", 321));
    try std.testing.expectError(unconfirmed, memberTerminal(prefix ++ "1 21", 321));
    try std.testing.expectError(unconfirmed, memberTerminal(prefix ++ "1 21\n", 322));
}

test "process group Linux member reaped between open and read is absent" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer if (child.id != null) child.kill(io);
    var path: [48]u8 = undefined;
    const name = try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{child.id.?});
    const stat = try std.Io.Dir.openFileAbsolute(io, name, .{});
    defer stat.close(io);
    _ = try child.wait(io);

    var buf: [1024]u8 = undefined;
    try std.testing.expect(try readOpenStat(stat.handle, &buf) == null);
}
