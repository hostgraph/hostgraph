//! The boot split (phase 3 step 5, D14, R1-R5): a pending rollback at
//! boot runs in two parts of one rollback transaction. The early part
//! (`recover --boot`, before `sysinit.target`) runs the file plan, the
//! enablement links as files included (R1); the late part (`recover
//! --late`, after `basic.target`, nothing waits for it) finishes what the
//! early part left, the package files from kept .debs, the dpkg checks
//! and the report.
//! R2': a rollback at boot ends only in a clean boot, one in which it
//! changed no file, link or package. A boot in which it changed
//! something ends, once the file plan is finished (package files too),
//! in a full reboot, if the machine is known to come back by itself
//! (R5); at most two per rollback. Reboot 1 unloads the session's
//! configuration from PID 1; reboot 2 removes what that configuration
//! wrote on its way down (a unit started from the session's links before
//! the files were back, a write at shutdown). A change found after that
//! comes from something that survives the restore: a person decides.
//!
//! Pure: the marks' format, the retry rule, the reboot rule. The marks
//! live in the rollback's transaction directory (docs/events.md ->
//! Rollback transactions):
//!   early        the early part's attempt: `v=1`, `boot`, `starts`
//!                (consecutive boots that started it without an outcome),
//!                `outcome` (`none`, `done`, `timeout`), `at`
//!   files_done   the early part's end: `v=1`, `boot`, `mono_ns`, `at`
//!   stepped      the last boot in which a run of the rollback changed a
//!                file (a plan step, an enablement link, a package file; not
//!                a directory's times alone), written before that change:
//!                `v=1`, `boot`, `by`, `at`
//!   rebooted     the reboots of R2' (at most MAX_REBOOTS), synced before
//!                each request: `v=2`, `boots` (the boots they were
//!                requested in, oldest first, space-separated), `boot`
//!                (the last of them), `by` (`hostgraph`, `rollback.sh`),
//!                `at`; `v=1` (one reboot) has `boot` only
const std = @import("std");

pub const Outcome = enum {
    /// Started, no outcome recorded (a power loss, a crash, a kill).
    none,
    done,
    /// The early part's deadline or the unit's start timeout (SIGTERM).
    timeout,
};

pub const Attempt = struct {
    boot: []const u8,
    starts: u32 = 1,
    outcome: Outcome = .none,
};

pub const FilesDone = struct {
    boot: []const u8,
    mono_ns: u64,
};

/// `stepped` and `rebooted`: a boot and who wrote it.
pub const BootMark = struct {
    boot: []const u8,
    by: []const u8 = "",
};

fn field(body: []const u8, key: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        if (l.len > key.len and std.mem.startsWith(u8, l, key) and l[key.len] == '=') return l[key.len + 1 ..];
    }
    return null;
}

pub fn parseAttempt(body: []const u8) ?Attempt {
    const boot = field(body, "boot") orelse return null;
    if (boot.len == 0) return null;
    return .{
        .boot = boot,
        .starts = std.fmt.parseInt(u32, field(body, "starts") orelse "1", 10) catch 1,
        .outcome = std.meta.stringToEnum(Outcome, field(body, "outcome") orelse "none") orelse .none,
    };
}

pub fn formatAttempt(a: std.mem.Allocator, x: Attempt, at: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "v=1\nboot={s}\nstarts={d}\noutcome={s}\nat={s}\n", .{ x.boot, x.starts, @tagName(x.outcome), at });
}

pub fn parseFilesDone(body: []const u8) ?FilesDone {
    const boot = field(body, "boot") orelse return null;
    if (boot.len == 0) return null;
    return .{ .boot = boot, .mono_ns = std.fmt.parseInt(u64, field(body, "mono_ns") orelse return null, 10) catch return null };
}

pub fn formatFilesDone(a: std.mem.Allocator, x: FilesDone, at: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "v=1\nboot={s}\nmono_ns={d}\nat={s}\n", .{ x.boot, x.mono_ns, at });
}

pub fn parseMark(body: []const u8) ?BootMark {
    const boot = field(body, "boot") orelse return null;
    if (boot.len == 0) return null;
    return .{ .boot = boot, .by = field(body, "by") orelse "" };
}

pub fn formatMark(a: std.mem.Allocator, x: BootMark, at: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "v=1\nboot={s}\nby={s}\nat={s}\n", .{ x.boot, x.by, at });
}

/// R2': at most two reboots per rollback.
pub const MAX_REBOOTS = 2;

/// The `rebooted` mark: the boots its reboots were requested in.
pub const Rebooted = struct {
    boots: [MAX_REBOOTS][]const u8 = .{ "", "" },
    n: usize = 0,
    by: []const u8 = "",

    pub fn list(x: *const Rebooted) []const []const u8 {
        return x.boots[0..x.n];
    }

    pub fn last(x: *const Rebooted) ?[]const u8 {
        return if (x.n == 0) null else x.boots[x.n - 1];
    }

    pub fn has(x: *const Rebooted, boot: []const u8) bool {
        for (x.list()) |b| if (std.mem.eql(u8, b, boot)) return true;
        return false;
    }
};

/// v=2 (`boots`), or v=1 (`boot`: one reboot). Null: no valid boot id.
/// More than MAX_REBOOTS ids: the first ones (the cap is the writer's).
pub fn parseRebooted(body: []const u8) ?Rebooted {
    var x = Rebooted{ .by = field(body, "by") orelse "" };
    if (field(body, "boots")) |bs| {
        var it = std.mem.tokenizeScalar(u8, bs, ' ');
        while (it.next()) |b| {
            if (x.n == MAX_REBOOTS) break;
            x.boots[x.n] = b;
            x.n += 1;
        }
    } else if (field(body, "boot")) |b| if (b.len > 0) {
        x.boots[0] = b;
        x.n = 1;
    };
    return if (x.n == 0) null else x;
}

/// The mark after one more reboot requested in `boot` (null: the cap is
/// reached, no reboot may be requested).
pub fn formatRebooted(a: std.mem.Allocator, prev: ?Rebooted, boot: []const u8, by: []const u8, at: []const u8) !?[]const u8 {
    var x = prev orelse Rebooted{};
    if (x.n == MAX_REBOOTS) return null;
    x.boots[x.n] = boot;
    x.n += 1;
    var ids: std.ArrayList(u8) = .empty;
    for (x.list(), 0..) |b, i| try ids.print(a, "{s}{s}", .{ if (i > 0) " " else "", b });
    return try std.fmt.allocPrint(a, "v=2\nboots={s}\nboot={s}\nby={s}\nat={s}\n", .{ ids.items, boot, by, at });
}

pub const Reboot = enum {
    /// Nothing changed in this boot: it started from the restored files
    /// (a clean boot); the rollback ends here.
    not_needed,
    /// R2': a reboot (if R5 holds).
    reboot,
    /// A reboot was requested in this boot and it is still running.
    pending,
    /// Something changed in this boot after both reboots: no third one;
    /// the rollback ends, a person decides.
    limit,
};

/// R2': once the file plan is finished, a boot in which the rollback
/// changed something reboots, at most MAX_REBOOTS times per rollback.
pub fn rebootRule(mark: ?Rebooted, boot: []const u8, stepped: bool) Reboot {
    const m = mark orelse Rebooted{};
    if (m.last()) |l| if (std.mem.eql(u8, l, boot)) return .pending;
    if (!stepped) return .not_needed;
    return if (m.n < MAX_REBOOTS) .reboot else .limit;
}

pub const Decision = union(enum) {
    /// Run the early part; `starts` goes into the attempt mark.
    run: u32,
    /// Skip it (reported; the late part resumes the rollback).
    skip: []const u8,
};

/// The retry rule (accepted at the step 1 review): an attempt that timed
/// out is not retried early (a hang repeats); one without an outcome (a
/// power loss or a crash during the early part) is retried once and
/// skipped the second time (two boots in a row that never got past it).
/// A rollback whose files the early part finished in this boot is not run
/// early again in it.
pub fn decide(prev: ?Attempt, files_done: ?FilesDone, boot: []const u8) Decision {
    if (files_done) |f| if (std.mem.eql(u8, f.boot, boot))
        return .{ .skip = "the early part already finished in this boot" };
    const p = prev orelse return .{ .run = 1 };
    const same = std.mem.eql(u8, p.boot, boot);
    switch (p.outcome) {
        .timeout => return .{ .skip = if (same) "the early part timed out in this boot" else "the early part timed out at an earlier boot (a hang repeats)" },
        // Done at an earlier boot, the late part not finished: the early
        // part again (every step is conditional).
        .done => return .{ .run = 1 },
        .none => {
            // Run again in the same boot (by hand): not one more boot.
            if (same) return .{ .run = p.starts };
            if (p.starts >= 2) return .{ .skip = "the early part was interrupted at two boots in a row" };
            return .{ .run = p.starts + 1 };
        },
    }
}

test "decide: the retry rule" {
    const T = std.testing;
    const b1 = "11111111-1111-1111-1111-111111111111";
    const b2 = "22222222-2222-2222-2222-222222222222";
    const b3 = "33333333-3333-3333-3333-333333333333";
    try T.expectEqual(Decision{ .run = 1 }, decide(null, null, b1));
    // Power loss during the early part at boot 1: retried once at boot 2.
    try T.expectEqual(Decision{ .run = 2 }, decide(.{ .boot = b1, .starts = 1 }, null, b2));
    // Again at boot 2: skipped at boot 3.
    try T.expect(decide(.{ .boot = b2, .starts = 2 }, null, b3) == .skip);
    // Timed out: never retried early.
    try T.expect(decide(.{ .boot = b1, .outcome = .timeout }, null, b2) == .skip);
    try T.expect(decide(.{ .boot = b2, .outcome = .timeout }, null, b2) == .skip);
    // Done at boot 1 (the late part never finished): early again.
    try T.expectEqual(Decision{ .run = 1 }, decide(.{ .boot = b1, .starts = 1, .outcome = .done }, .{ .boot = b1, .mono_ns = 5 }, b2));
    // Already finished in this boot: not again.
    try T.expect(decide(.{ .boot = b2, .outcome = .done }, .{ .boot = b2, .mono_ns = 5 }, b2) == .skip);
    // Started in this boot, no outcome (run again by hand): runs, same count.
    try T.expectEqual(Decision{ .run = 2 }, decide(.{ .boot = b2, .starts = 2 }, null, b2));
}

test "rebootRule" {
    const T = std.testing;
    const one = parseRebooted("v=1\nboot=b1\n").?;
    const two = parseRebooted("v=2\nboots=b1 b2\nboot=b2\n").?;
    try T.expectEqual(Reboot.reboot, rebootRule(null, "b1", true));
    try T.expectEqual(Reboot.not_needed, rebootRule(null, "b1", false));
    try T.expectEqual(Reboot.pending, rebootRule(one, "b1", false));
    try T.expectEqual(Reboot.pending, rebootRule(one, "b1", true));
    try T.expectEqual(Reboot.not_needed, rebootRule(one, "b2", false));
    try T.expectEqual(Reboot.reboot, rebootRule(one, "b2", true));
    try T.expectEqual(Reboot.pending, rebootRule(two, "b2", true));
    try T.expectEqual(Reboot.not_needed, rebootRule(two, "b3", false));
    try T.expectEqual(Reboot.limit, rebootRule(two, "b3", true));
}

test "rebooted mark: v1, v2, the cap" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const b1 = (try formatRebooted(a, null, "b1", "hostgraph", "t")).?;
    const p1 = parseRebooted(b1).?;
    try T.expectEqual(@as(usize, 1), p1.n);
    try T.expectEqualStrings("b1", p1.last().?);
    try T.expectEqualStrings("hostgraph", p1.by);
    const b2 = (try formatRebooted(a, p1, "b2", "rollback.sh", "t")).?;
    const p2 = parseRebooted(b2).?;
    try T.expectEqual(@as(usize, 2), p2.n);
    try T.expectEqualStrings("b1", p2.boots[0]);
    try T.expectEqualStrings("b2", p2.last().?);
    try T.expect(p2.has("b1") and !p2.has("b3"));
    try T.expect(std.mem.find(u8, b2, "\nboot=b2\n") != null);
    try T.expect((try formatRebooted(a, p2, "b3", "hostgraph", "t")) == null);
    try T.expect(parseRebooted("v=2\nboots=\n") == null);
    try T.expect(parseRebooted("v=1\nboot=\n") == null);
    try T.expectEqual(@as(usize, 2), parseRebooted("v=2\nboots=x y z\n").?.n);
}

test "marks round trip" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = try formatAttempt(a, .{ .boot = "x", .starts = 2, .outcome = .timeout }, "2026-12-19T00:00:00Z");
    const p = parseAttempt(t).?;
    try T.expectEqualStrings("x", p.boot);
    try T.expectEqual(@as(u32, 2), p.starts);
    try T.expectEqual(Outcome.timeout, p.outcome);
    const f = parseFilesDone(try formatFilesDone(a, .{ .boot = "y", .mono_ns = 42 }, "t")).?;
    try T.expectEqualStrings("y", f.boot);
    try T.expectEqual(@as(u64, 42), f.mono_ns);
    try T.expect(parseAttempt("v=1\n") == null);
    const rb = parseMark(try formatMark(a, .{ .boot = "z", .by = "rollback.sh" }, "t")).?;
    try T.expectEqualStrings("z", rb.boot);
    try T.expectEqualStrings("rollback.sh", rb.by);
    try T.expect(parseMark("v=1\nboot=\n") == null);
}

// ------------------------------------------------------------ boot readers

/// What a boot sets up from files (and may still have set up from the
/// session's, when the boot started before the rollback put them back),
/// by path prefix; for the report's "a reboot completes it" line.
const readers = [_]struct { prefix: []const u8, what: []const u8 }{
    .{ .prefix = "/etc/sysctl.d/", .what = "kernel parameters" },
    .{ .prefix = "/etc/sysctl.conf", .what = "kernel parameters" },
    .{ .prefix = "/usr/lib/sysctl.d/", .what = "kernel parameters" },
    .{ .prefix = "/etc/netplan/", .what = "the network configuration" },
    .{ .prefix = "/etc/systemd/network/", .what = "the network configuration" },
    .{ .prefix = "/etc/network/", .what = "the network configuration" },
    .{ .prefix = "/etc/systemd/system/", .what = "units and their enablement" },
    .{ .prefix = "/usr/lib/systemd/system/", .what = "units and their enablement" },
    .{ .prefix = "/lib/systemd/system/", .what = "units and their enablement" },
    .{ .prefix = "/usr/local/lib/systemd/system/", .what = "units and their enablement" },
    .{ .prefix = "/etc/systemd/system-generators/", .what = "generated units" },
    .{ .prefix = "/usr/lib/systemd/system-generators/", .what = "generated units" },
    .{ .prefix = "/etc/fstab", .what = "mounts" },
    .{ .prefix = "/etc/crypttab", .what = "encrypted disks" },
    .{ .prefix = "/etc/ssh/", .what = "sshd's listening sockets" },
    .{ .prefix = "/etc/modprobe.d/", .what = "kernel modules" },
    .{ .prefix = "/etc/modules-load.d/", .what = "kernel modules" },
    .{ .prefix = "/etc/modules", .what = "kernel modules" },
    .{ .prefix = "/etc/tmpfiles.d/", .what = "tmpfiles" },
    .{ .prefix = "/usr/lib/tmpfiles.d/", .what = "tmpfiles" },
    .{ .prefix = "/etc/udev/", .what = "udev rules" },
    .{ .prefix = "/etc/default/", .what = "service defaults" },
    .{ .prefix = "/etc/ufw/", .what = "the firewall" },
    .{ .prefix = "/etc/nftables.conf", .what = "the firewall" },
    .{ .prefix = "/etc/iptables/", .what = "the firewall" },
};

/// The kinds of boot-time state the paths set, deduplicated, joined with
/// ", ". `services`: services started at boot count too (a boot part: no
/// restart happened); without, null when no prefix matches (a person's
/// rollback restarted the services the files affect).
pub fn bootReaders(a: std.mem.Allocator, paths: []const []const u8, services: bool) !?[]const u8 {
    var seen: std.ArrayList([]const u8) = .empty;
    for (paths) |p| for (readers) |x| {
        if (!std.mem.startsWith(u8, p, x.prefix)) continue;
        for (seen.items) |w| {
            if (std.mem.eql(u8, w, x.what)) break;
        } else try seen.append(a, x.what);
        break;
    };
    if (seen.items.len == 0) return if (services) "services started at boot" else null;
    var out: std.ArrayList(u8) = .empty;
    for (seen.items, 0..) |w, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, w);
    }
    if (services) try out.appendSlice(a, ", and services started at boot");
    return out.items;
}

test "bootReaders" {
    const T = std.testing;
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("services started at boot", (try bootReaders(a, &.{"/etc/hostgraph-test/x"}, true)).?);
    try T.expect(try bootReaders(a, &.{"/etc/hostgraph-test/x"}, false) == null);
    try T.expectEqualStrings("kernel parameters, the network configuration, and services started at boot", (try bootReaders(a, &.{ "/etc/sysctl.d/99-x.conf", "/etc/netplan/50.yaml", "/etc/sysctl.d/98-y.conf" }, true)).?);
    try T.expectEqualStrings("kernel parameters", (try bootReaders(a, &.{"/etc/sysctl.d/99-x.conf"}, false)).?);
}

// ------------------------------------------------------------ R5: crypttab

/// R5: does a disk wait for a typed passphrase at boot? From the
/// (restored) `/etc/crypttab` (null: there is none) and the kernel
/// command line; `exists` says whether a key file is there. Returns why
/// a passphrase may be needed, or null when no disk waits for one. When
/// in doubt it says one is needed: a reboot not made is recoverable, a
/// machine waiting at a prompt is not. Unattended only: an entry with
/// `noauto` (not unlocked at boot), or a key file that is an absolute
/// path to a file that exists (`/dev/urandom` for swap and tmp). Not
/// unattended: no key file (`-`, `none`), a key file on another device
/// (`file:device`), a missing key file, `keyscript=` (initramfs only),
/// tokens (`tpm2-device=`, `fido2-device=`, `pkcs11-uri=`: they can fall
/// back to a prompt), a line that does not parse, encrypted disks named on
/// the kernel command line (`luks.*`, `rd.luks.*`). Prompts this cannot
/// see (ZFS native encryption, a firmware password) are a documented
/// limit (docs/rollback.md -> The boot split).
pub fn needsPassphrase(crypttab: ?[]const u8, cmdline: []const u8, exists: *const fn ([]const u8) bool, buf: []u8) ?[]const u8 {
    var ci = std.mem.tokenizeAny(u8, cmdline, " \t\n");
    while (ci.next()) |tok| {
        if (std.mem.startsWith(u8, tok, "luks.") or std.mem.startsWith(u8, tok, "rd.luks.") or
            std.mem.startsWith(u8, tok, "luks=") or std.mem.startsWith(u8, tok, "rd.luks="))
        {
            if (std.mem.eql(u8, tok, "luks=no") or std.mem.eql(u8, tok, "rd.luks=no") or std.mem.eql(u8, tok, "luks=0") or std.mem.eql(u8, tok, "rd.luks=0")) continue;
            return std.fmt.bufPrint(buf, "the kernel command line names encrypted disks ({s})", .{tok}) catch "the kernel command line names encrypted disks";
        }
    }
    const text = crypttab orelse return null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |line0| {
        n += 1;
        const line = std.mem.trim(u8, line0, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var f: [4][]const u8 = .{ "", "", "", "" };
        var nf: usize = 0;
        var fi = std.mem.tokenizeAny(u8, line, " \t");
        while (fi.next()) |x| {
            if (nf == f.len) return std.fmt.bufPrint(buf, "/etc/crypttab line {d} does not parse", .{n}) catch "/etc/crypttab does not parse";
            f[nf] = x;
            nf += 1;
        }
        if (nf < 2) return std.fmt.bufPrint(buf, "/etc/crypttab line {d} does not parse", .{n}) catch "/etc/crypttab does not parse";
        const name = f[0];
        const key = f[2];
        const opts = f[3];
        var oi = std.mem.splitScalar(u8, opts, ',');
        var noauto = false;
        var token: ?[]const u8 = null;
        while (oi.next()) |o| {
            if (std.mem.eql(u8, o, "noauto")) noauto = true;
            if (std.mem.startsWith(u8, o, "keyscript=") or std.mem.startsWith(u8, o, "tpm2-device=") or
                std.mem.startsWith(u8, o, "fido2-device=") or std.mem.startsWith(u8, o, "pkcs11-uri=")) token = o;
        }
        if (noauto) continue;
        if (token) |o| return std.fmt.bufPrint(buf, "{s} in /etc/crypttab ({s}) may ask for a passphrase", .{ name, o }) catch "a disk in /etc/crypttab may ask for a passphrase";
        if (key.len == 0 or std.mem.eql(u8, key, "-") or std.mem.eql(u8, key, "none"))
            return std.fmt.bufPrint(buf, "{s} in /etc/crypttab has no key file: it asks for a passphrase", .{name}) catch "a disk in /etc/crypttab asks for a passphrase";
        if (key[0] != '/' or std.mem.indexOfScalar(u8, key, ':') != null)
            return std.fmt.bufPrint(buf, "{s} in /etc/crypttab: key file {s} is not a plain absolute path", .{ name, key }) catch "a disk in /etc/crypttab may ask for a passphrase";
        if (!exists(key))
            return std.fmt.bufPrint(buf, "{s} in /etc/crypttab: key file {s} is missing", .{ name, key }) catch "a disk in /etc/crypttab may ask for a passphrase";
    }
    return null;
}

/// The crypttab cases, shared with rollback.sh's `needs_passphrase`
/// (test/e2e/scenarios/rb-crypttab.sh runs both on them): one per line,
/// `EXPECT|CRYPTTAB|CMDLINE`, EXPECT `ok` or `ask`, `\n` in CRYPTTAB a
/// line break. Key files: /etc/hostname exists, /nonexistent-key does not.
pub const crypttab_cases = @embedFile("crypttab_cases.txt");

fn testExists(p: []const u8) bool {
    return std.mem.eql(u8, p, "/etc/hostname") or std.mem.eql(u8, p, "/dev/urandom");
}

test "needsPassphrase: the shared cases" {
    const T = std.testing;
    var buf: [256]u8 = undefined;
    var lines = std.mem.splitScalar(u8, crypttab_cases, '\n');
    var n: usize = 0;
    while (lines.next()) |l| {
        if (l.len == 0 or l[0] == '#') continue;
        var parts = std.mem.splitScalar(u8, l, '|');
        const want = parts.next().?;
        const ct_raw = parts.next().?;
        const cmd = parts.next() orelse "";
        var ctb: [512]u8 = undefined;
        const ct: ?[]const u8 = if (std.mem.eql(u8, ct_raw, "ABSENT")) null else blk: {
            const sz = std.mem.replace(u8, ct_raw, "\\n", "\n", &ctb);
            break :blk ctb[0 .. ct_raw.len - sz];
        };
        const got = needsPassphrase(ct, cmd, &testExists, &buf);
        if (std.mem.eql(u8, want, "ok")) {
            T.expect(got == null) catch |e| {
                std.debug.print("case {d} ({s}): got {s}\n", .{ n, l, got.? });
                return e;
            };
        } else {
            T.expect(got != null) catch |e| {
                std.debug.print("case {d} ({s}): no passphrase found\n", .{ n, l });
                return e;
            };
        }
        n += 1;
    }
    try T.expect(n >= 15);
}

