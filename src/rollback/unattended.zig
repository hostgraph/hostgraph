//! Unattended rollback (phase 3 step 4, D17): the policy parts that need
//! no host. `hostgraph rollback TX --unattended REASON` is what the
//! watcher, the backstop and the boot unit run; it differs from a
//! user-run rollback only where D17 says (`docs/rollback.md` ->
//! Unattended rollback).

const std = @import("std");

pub const Reason = enum {
    expired,
    check_failed,
    boot,
    /// A person's `hostgraph rollback` of a `try` before its deadline (Q2):
    /// the deadline's rollback started early, the same policy.
    requested,

    pub fn name(r: Reason) []const u8 {
        return switch (r) {
            .expired => "expired",
            .check_failed => "check-failed",
            .boot => "boot",
            .requested => "requested",
        };
    }

    pub fn parse(s: []const u8) ?Reason {
        inline for (@typeInfo(Reason).@"enum".field_names, 0..) |_, i| {
            const r: Reason = @enumFromInt(i);
            if (std.mem.eql(u8, s, r.name())) return r;
        }
        return null;
    }

    /// Why it rolls back, after the short id ("c4d5e6 was not confirmed
    /// in time"). Step 5 names the deadline.
    pub fn why(r: Reason) []const u8 {
        return switch (r) {
            .expired => "was not confirmed in time",
            .check_failed => "failed its health checks",
            .boot => "was not confirmed before the host rebooted",
            .requested => "was not confirmed and a person asked for its rollback",
        };
    }
};

/// The first line: on stdout, to every terminal (`wall`), in the journal
/// and on the console.
pub fn firstLine(a: std.mem.Allocator, r: Reason, short: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "hostgraph: {s} {s}: rolling back (unattended)", .{ short, r.why() });
}

/// The account (or group) names whose lines differ between two versions
/// of passwd, shadow, group or gshadow: present on one side only, or
/// with a different line. Sorted, each once. Only names: a shadow line
/// holds a password hash, which no report may show.
pub fn accountNames(a: std.mem.Allocator, x: []const u8, y: []const u8) ![]const []const u8 {
    var mx = try linesByName(a, x);
    var my = try linesByName(a, y);
    var out: std.ArrayList([]const u8) = .empty;
    var it = mx.iterator();
    while (it.next()) |e| {
        const other = my.get(e.key_ptr.*);
        if (other == null or !std.mem.eql(u8, other.?, e.value_ptr.*)) try out.append(a, e.key_ptr.*);
    }
    var it2 = my.iterator();
    while (it2.next()) |e| if (!mx.contains(e.key_ptr.*)) try out.append(a, e.key_ptr.*);
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, p: []const u8, q: []const u8) bool {
            return std.mem.order(u8, p, q) == .lt;
        }
    }.lt);
    return out.items;
}

/// name -> its lines (joined: a name on several lines counts as one).
fn linesByName(a: std.mem.Allocator, b: []const u8) !std.StringHashMapUnmanaged([]const u8) {
    var m: std.StringHashMapUnmanaged([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, b, '\n');
    while (it.next()) |ln| {
        if (ln.len == 0) continue;
        const n = ln[0 .. std.mem.indexOfScalar(u8, ln, ':') orelse ln.len];
        // Names are what the report shows: nothing that is not one.
        if (n.len == 0 or n.len > 64 or !printable(n)) continue;
        const g = try m.getOrPut(a, n);
        g.value_ptr.* = if (g.found_existing) try std.mem.concat(a, u8, &.{ g.value_ptr.*, "\n", ln }) else ln;
    }
    return m;
}

fn printable(s: []const u8) bool {
    for (s) |c| if (c <= ' ' or c >= 0x7f) return false;
    return true;
}

/// What follows a forced sshd or PAM file (D17, a proposal that step 5's
/// scenario 1 checks on a running system).
pub const SshAction = enum {
    /// Nothing runs sshd: nothing to reload.
    none,
    /// Socket activation whose listening addresses changed with the
    /// restored files (`sshd-socket-generator` reads `sshd_config`):
    /// restart `ssh.socket`, after `daemon-reload`.
    restart_socket,
    /// `reload ssh.service` (after `daemon-reload` under socket
    /// activation): sshd reads its configuration again; open connections
    /// stay.
    reload_service,
};

pub const SshState = struct {
    socket_active: bool,
    /// `systemctl show -p Listen ssh.socket` before and after the
    /// daemon-reload differ (only asked under socket activation).
    listen_changed: bool = false,
    service_active: bool,
};

pub fn sshAction(s: SshState) SshAction {
    if (s.socket_active and s.listen_changed) return .restart_socket;
    if (s.service_active) return .reload_service;
    return .none;
}

test Reason {
    const t = std.testing;
    try t.expectEqual(Reason.check_failed, Reason.parse("check-failed").?);
    try t.expectEqual(Reason.boot, Reason.parse("boot").?);
    try t.expect(Reason.parse("check_failed") == null);
    try t.expect(Reason.parse("") == null);
    var ab = std.heap.ArenaAllocator.init(t.allocator);
    defer ab.deinit();
    try t.expectEqualStrings("hostgraph: c4d5e6 was not confirmed in time: rolling back (unattended)", try firstLine(ab.allocator(), .expired, "c4d5e6"));
}

test accountNames {
    const t = std.testing;
    var ab = std.heap.ArenaAllocator.init(t.allocator);
    defer ab.deinit();
    const a = ab.allocator();
    const before = "root:$y$j9T$AAAA:20000:0:99999:7:::\nalice:$y$j9T$BBBB:20000:0:99999:7:::\nbob:!:20000::::::\n";
    const after = "root:$y$j9T$AAAA:20000:0:99999:7:::\nalice:$y$j9T$CCCC:20001:0:99999:7:::\ncarol:!:20001::::::\n";
    const n = try accountNames(a, before, after);
    try t.expectEqual(@as(usize, 3), n.len);
    try t.expectEqualStrings("alice", n[0]);
    try t.expectEqualStrings("bob", n[1]);
    try t.expectEqualStrings("carol", n[2]);
    for (n) |x| try t.expect(std.mem.indexOf(u8, x, "$") == null);
    try t.expectEqual(@as(usize, 0), (try accountNames(a, before, before)).len);
    // A line without a name, or with bytes no name has, is not reported.
    try t.expectEqual(@as(usize, 0), (try accountNames(a, "\n:x\n", ":y\n")).len);
    try t.expectEqual(@as(usize, 0), (try accountNames(a, "a b:x\n", "a b:y\n")).len);
}

test sshAction {
    const t = std.testing;
    // Ubuntu: ssh.socket active, the port changed back: restart the socket.
    try t.expectEqual(SshAction.restart_socket, sshAction(.{ .socket_active = true, .listen_changed = true, .service_active = true }));
    try t.expectEqual(SshAction.restart_socket, sshAction(.{ .socket_active = true, .listen_changed = true, .service_active = false }));
    // Same port: sshd reads the files again; nothing to do until a connection starts it.
    try t.expectEqual(SshAction.reload_service, sshAction(.{ .socket_active = true, .service_active = true }));
    try t.expectEqual(SshAction.none, sshAction(.{ .socket_active = true, .service_active = false }));
    // Debian: no socket activation.
    try t.expectEqual(SshAction.reload_service, sshAction(.{ .socket_active = false, .service_active = true }));
    try t.expectEqual(SshAction.none, sshAction(.{ .socket_active = false, .service_active = false }));
}
