//! The boot split (phase 3 step 5, D14, R1-R5): a pending rollback at
//! boot runs in two parts of one rollback transaction. The early part
//! (`recover --boot`, before `sysinit.target`) runs the file plan, the
//! enablement links as files included (R1); the late part (`recover
//! --late`, after `basic.target`, nothing waits for it) finishes what the
//! early part left, the .deb reinstall, the dpkg checks and the report.
//! A boot in which a file step was done started from files that were not
//! all back: once the file plan is finished (the reinstalls too), the
//! machine reboots once (R2), if it is known to come back by itself (R5).
//!
//! Pure: the marks' format, the retry rule, the reboot rule. The marks
//! live in the rollback's transaction directory (docs/events.md ->
//! Rollback transactions):
//!   early        the early part's attempt: `v=1`, `boot`, `starts`
//!                (consecutive boots that started it without an outcome),
//!                `outcome` (`none`, `done`, `timeout`), `at`
//!   files_done   the early part's end: `v=1`, `boot`, `mono_ns`, `at`
//!   stepped      the last boot in which a run of the rollback changed a
//!                file (a plan step, an enablement link, a reinstall),
//!                written before that change: `v=1`, `boot`, `by`, `at`
//!   rebooted     the one reboot of R2, synced before it is requested:
//!                `v=1`, `boot` (the boot it was requested in), `by`
//!                (`hostgraph`, `rollback.sh`), `at`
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

pub const Reboot = enum {
    /// No file step in this boot: it started from the restored files.
    not_needed,
    /// R2: the one reboot (if R5 holds).
    reboot,
    /// The reboot was requested in this boot and it is still running.
    pending,
    /// A file step in this boot after the one reboot (an access object
    /// forced again): a second reboot would be needed, not made.
    second,
};

/// R2: once the file plan is finished, a boot in which a file step was
/// done reboots once per rollback (the `rebooted` mark).
pub fn rebootRule(mark: ?BootMark, boot: []const u8, stepped: bool) Reboot {
    if (mark) |m| {
        if (std.mem.eql(u8, m.boot, boot)) return .pending;
        return if (stepped) .second else .not_needed;
    }
    return if (stepped) .reboot else .not_needed;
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
    try T.expectEqual(Reboot.reboot, rebootRule(null, "b2", true));
    try T.expectEqual(Reboot.not_needed, rebootRule(null, "b2", false));
    try T.expectEqual(Reboot.pending, rebootRule(.{ .boot = "b2" }, "b2", false));
    try T.expectEqual(Reboot.pending, rebootRule(.{ .boot = "b2" }, "b2", true));
    try T.expectEqual(Reboot.not_needed, rebootRule(.{ .boot = "b1" }, "b2", false));
    try T.expectEqual(Reboot.second, rebootRule(.{ .boot = "b1" }, "b2", true));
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

/// A time as `stat -c %z` prints it with TZ=UTC0 (rollback.sh's format:
/// the `reinstalled` mark's window is shared with it):
/// "2026-12-19 18:11:19.123456789 +0000".
pub fn formatStatTime(out: *[40]u8, sec: i64, nsec: i64) []const u8 {
    const days = @divFloor(sec, 86400);
    const sod: u64 = @intCast(@mod(sec, 86400));
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp = (5 * doy + 2) / 153;
    const d = doy - (153 * mp + 2) / 5 + 1;
    const m = if (mp < 10) mp + 3 else mp - 9;
    const y = @as(i64, @intCast(yoe)) + era * 400 + @as(i64, if (m <= 2) 1 else 0);
    return std.fmt.bufPrint(out, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}.{d:0>9} +0000", .{
        @as(u64, @intCast(y)), m, d, sod / 3600, (sod / 60) % 60, sod % 60, @as(u64, @intCast(nsec)),
    }) catch unreachable;
}

/// formatStatTime's inverse (nanoseconds since the epoch); null if `s`
/// is not in that form.
pub fn parseStatTime(s: []const u8) ?i128 {
    if (s.len != 35 or s[4] != '-' or s[7] != '-' or s[10] != ' ' or s[13] != ':' or s[16] != ':' or s[19] != '.' or !std.mem.eql(u8, s[29..], " +0000")) return null;
    const num = struct {
        fn f(x: []const u8) ?i64 {
            return std.fmt.parseInt(i64, x, 10) catch null;
        }
    }.f;
    const y = num(s[0..4]) orelse return null;
    const mo = num(s[5..7]) orelse return null;
    const d = num(s[8..10]) orelse return null;
    const hh = num(s[11..13]) orelse return null;
    const mi = num(s[14..16]) orelse return null;
    const ss = num(s[17..19]) orelse return null;
    const ns = num(s[20..29]) orelse return null;
    if (mo < 1 or mo > 12 or d < 1 or d > 31 or hh > 23 or mi > 59 or ss > 60) return null;
    // Howard Hinnant's days_from_civil.
    const yy = if (mo <= 2) y - 1 else y;
    const era = @divFloor(yy, 400);
    const yoe = yy - era * 400;
    const mp = if (mo > 2) mo - 3 else mo + 9;
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    const days = era * 146097 + doe - 719468;
    const sec = days * 86400 + hh * 3600 + mi * 60 + ss;
    return @as(i128, sec) * 1_000_000_000 + ns;
}

test "stat time round trip" {
    const T = std.testing;
    var b: [40]u8 = undefined;
    const t = formatStatTime(&b, 1797703200, 392033889);
    try T.expectEqualStrings("2026-12-19 18:00:00.392033889 +0000", t);
    try T.expectEqual(@as(?i128, 1797703200 * 1_000_000_000 + 392033889), parseStatTime(t));
    try T.expectEqual(@as(?i128, 0), parseStatTime("1970-01-01 00:00:00.000000000 +0000"));
    try T.expect(parseStatTime("2026-12-19T18:40:00Z") == null);
    try T.expect(parseStatTime("2026-12-19 18:00:00.392033889 +0200") == null);
}
