//! `hostgraph rollback TX [--dry-run] [--skip-conflicts | --force] [--json]`
//! (docs/phases/phase-2.md, step 3): refusals, the rollback lock, earlier
//! runs of the same rollback, the rollback transaction's meta.json, output
//! and exit status. Planning is src/rollback/plan.zig, checking and running
//! src/rollback/exec.zig.
//!
//! Exit status: 0 done and verified (or nothing to do); 1 error, the
//! rollback stays pending (run it again to resume); 2 usage or refused;
//! 3 conflicts, nothing changed; 4 finished with skipped steps or a failed
//! verification.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const testhooks = @import("../testhooks.zig");
const json = @import("../events/json.zig");
const event = @import("../events/event.zig");
const writer_mod = @import("../events/writer.zig");
const stats_mod = @import("../tx/stats.zig");
const txmod = @import("../tx/tx.zig");
const fsmap = @import("../tx/fsmap.zig");
const undo = @import("../capture/undo.zig");
const control = @import("../supervisor/control.zig");
const session = @import("../supervisor/session.zig");
const view = @import("view.zig");
const own = @import("../own.zig");
const pending = @import("../pending.zig");
const pkgend = @import("../pkg/end.zig");
const pkgrb = @import("../pkg/rb.zig");
const txpkg = @import("../pkg/txpkg.zig");
const debs = @import("../pkg/debs.zig");
const dpkg = @import("../pkg/dpkg.zig");
const decision = @import("../try/decision.zig");
const vmodel = @import("../view/model.zig");
const sessend = @import("../rollback/sessend.zig");
const tz = @import("../view/tz.zig");
const endstate = @import("../rollback/endstate.zig");
const from_mod = @import("../rollback/from.zig");
const userinfo = @import("../userinfo.zig");
const model = @import("../rollback/model.zig");
const riskzone = @import("../risk/zone.zig");
const planmod = @import("../rollback/plan.zig");
const pathclass = @import("../pathclass.zig");
const exec = @import("../rollback/exec.zig");
const live = @import("../rollback/live.zig");
const BigArena = @import("../bigarena.zig").BigArena;
const script = @import("../rollback/script.zig");
const unitsrb = @import("../units/rb.zig");
const systemd = @import("../units/systemd.zig");
const sysctlrb = @import("../sysctl/rb.zig");
const netrb = @import("../net/rb.zig");
const versionmod = @import("../version.zig");
const leftovers = @import("../rollback/leftovers.zig");
const unattended = @import("../rollback/unattended.zig");
const bootsplit = @import("../rollback/bootsplit.zig");
const nettools = @import("../net/tools.zig");
const Value = model.Value;

pub const usage_rollback =
    \\  hostgraph rollback TX [--to N|LABEL] [--dry-run] [-v] [--skip-conflicts | --force] [--no-units] [--json]
    \\                                 undo a transaction (TX: id, prefix, 'last'),
    \\                                 or only back to checkpoint N;
    \\                                 -v and --dry-run print every step;
    \\                                 --no-units: no unit is stopped, started,
    \\                                 restarted, enabled or disabled (listed)
    \\  hostgraph rollback TX --script  write TX's rollback.sh (and rollback-to-N.sh) again
    \\                                 (sh, no hostgraph needed)
    \\
;

const EXIT_OK = 0;
const EXIT_ERROR = 1;
const EXIT_USAGE = 2;
const EXIT_CONFLICTS = 3;
const EXIT_INCOMPLETE = 4;
/// Unattended only: refused for now (another rollback holds the lock, the
/// session's supervisor did not end); the watcher retries (step 5).
const EXIT_RETRY = 5;
/// Unattended: how long one run waits, in all, for files it cannot read
/// before it takes them as unreadable.
const RETRY_MS: u32 = 30_000;
/// recover: no unfinished rollback of that transaction (internal).
const EXIT_NOTHING_PENDING = 250;
/// Internal (recover): a boot part finished the file plan in a boot that
/// started before the files were back, and wants the reboot (R2').
const EXIT_REBOOT = 251;

const Opts = struct {
    state_dir: []const u8 = "/var/lib/hostgraph",
    /// --state-dir was not absolute: refused with its reason (main).
    relative_state_dir: bool = false,
    tx: ?[]const u8 = null,
    dry_run: bool = false,
    mode: exec.Mode = .stop,
    /// --skip-conflicts or --force was given (else a resumed rollback
    /// keeps the choice it started with).
    mode_given: bool = false,
    json: bool = false,
    verbose: bool = false,
    to: ?[]const u8 = null,
    /// Hidden: crash tests (docs/phases/phase-2.md step 4).
    test_crash: ?exec.Crash = null,
    /// `recover`: only resume an unfinished rollback of `tx`.
    resume_only: bool = false,
    /// The session's processes were stopped, or could not be, by this
    /// run (stopThenResume): not tried again.
    stop_tried: bool = false,
    /// `--script`: (re)write the transaction's rollback.sh, nothing else.
    script: bool = false,
    /// `recover --boot` (the boot split's early part: files, calls to
    /// systemd that never wait) and `recover --late` (the late part).
    boot: Boot = .none,
    /// The early part's own deadline (CLOCK_MONOTONIC ns; 0: none).
    deadline_ns: u64 = 0,
    /// The early part: the rollback it runs (its attempt mark).
    early_rid: ?[]const u8 = null,
    /// Test only (`early-judged:N`).
    test_early_judged: usize = 0,
    /// Hidden, test only (failpoint `recover --test-crash-at early-steps:N`): the early
    /// part's time runs out at plan step N.
    test_early_steps: usize = 0,
    /// Hidden, test only (`--test-ssh-units SOCKET,SERVICE`,
    /// `--test-sshd-config PATH`): a test sshd stands for the host's in
    /// the access rules (pathclass.test_ssh). Recorded in meta.json
    /// `test`, adopted on resume.
    test_ssh_units: ?[]const u8 = null,
    /// Test only: APT_CONFIG for the rollback's end downloads (D24).
    test_apt_config: ?[]const u8 = null,
    test_sshd_config: ?[]const u8 = null,
    /// Hidden, test only (failpoints `--test-crash-at early-slow:MS`, `early-hang:N`):
    /// at boot the early part takes MS more per plan step (its deadline
    /// ends it), or hangs at plan step N until the unit's start timeout.
    /// Recorded in meta.json `test`, adopted on resume (so at boot).
    test_early_slow_ms: u64 = 0,
    test_early_hang: usize = 0,
    /// Failpoints `boot-crash:early-files:N`, `boot-crash:early-reboot`,
    /// `boot-crash:between`, `boot-crash:late:N` (the crash test, step 7):
    /// a crash (sysrq b) at that point of a boot part, once per rollback
    /// (`<rollback txdir>/test-boot-crash`, durable before it). Recorded
    /// in meta.json `test`, adopted on resume.
    test_boot_crash: ?[]const u8 = null,
    /// Failpoint `boot-passphrase`: R5's check answers that a disk waits
    /// for a passphrase (adopted on resume).
    test_passphrase: bool = false,
    /// Failpoints `boot-ext-eio`, `boot-ext-enospc`: an extraction step
    /// fails at boot with the machine's error (adopted on resume; acts
    /// only in a boot part, so a person's run after it finishes).
    test_ext_err: ?[]const u8 = null,
    /// `--no-units`: unit actions are listed, not done (docs/rollback.md -> Units).
    no_units: bool = false,
    /// `recover`: the state dir's rollback lock, already held by this
    /// process (`execute` takes it itself otherwise). While it is held, no
    /// rollback of that state dir can be alive: a recorded "running" with
    /// a live hostgraph pid is a reused pid.
    lock_fd: ?sys.fd_t = null,
    /// `--unattended REASON` (D17, phase 3 step 4): what the watcher, the
    /// backstop and the boot unit run. Conflicts are skipped, access
    /// objects forced; a resumed rollback keeps it (its meta.json).
    unattended: ?unattended.Reason = null,
    /// Its first line was announced (a run after a stop, step 3).
    announced: bool = false,
    /// A boot part: what `recover` needs for the reboot (R2, R5).
    boot_out: ?*BootOut = null,
    /// What this run has done, for its one end (runOne, settle).
    ran: ?*Ran = null,
};

/// What a run did that its end must know, whichever of its many returns
/// it takes (a run after a stop shares its caller's). Its strings are its
/// own: the arenas of the runs are gone by then.
const Ran = struct {
    id: Buf(128) = .{},
    /// The rollback transaction it made, or goes on with.
    rid: Buf(128) = .{},
    /// What went wrong on the machine, for a deferral.
    why: Buf(768) = .{},
    /// It stopped processes: of a session whose supervisor lived.
    stopped: ?bool = null,
    /// As resolved by the run (a resumed rollback stays unattended, D17).
    unattended: ?unattended.Reason = null,
    /// The state dir's rollback lock, kept until the marker is settled.
    lock: ?sys.fd_t = null,

    fn Buf(comptime n: usize) type {
        return struct {
            b: [n]u8 = undefined,
            len: usize = 0,

            fn set(x: *@This(), s: []const u8) void {
                x.len = @min(s.len, n);
                @memcpy(x.b[0..x.len], s[0..x.len]);
            }
            fn get(x: *const @This()) ?[]const u8 {
                return if (x.len > 0) x.b[0..x.len] else null;
            }
        };
    }
};

/// A boot part's answer to `recover`, which decides the reboot once
/// for all the rollbacks it ran (R2).
pub const BootOut = struct {
    /// The file plan is finished, everything is back (R5), a file changed
    /// in this boot: the boot did not start from the restored files.
    wants: bool = false,
    /// The `rebooted` mark is already this boot's (an earlier run's
    /// request): only the request again.
    requested: bool = false,
    /// A file changed in this boot and the rollback is not done with it
    /// (the late part's work in this boot: an early part must not reboot).
    needs_late: bool = false,
};

/// Pending rollbacks, whatever the state dir: what `hostgraph recover`
/// and the boot unit resume (invariant 5).
pub const Boot = enum {
    none,
    /// The boot split's early part (phase 3 step 5, R1): the file plan,
    /// the enablement links as files, before sysinit.target. No call to
    /// systemd but the reboot request (`recover`).
    early,
    /// The late part (R3), after basic.target: what the early part left of
    /// the files and the package files from kept .debs, the dpkg checks,
    /// the report. No unit,
    /// network or kernel-parameter step.
    late,
};
pub const PENDING_DIR = pending.DIR;

fn out(s: []const u8) void {
    // Ignore errors: the terminal may be gone (lost SSH is the core case).
    _ = sys.writeAll(1, s) catch {};
}

fn errOut(s: []const u8) void {
    _ = sys.writeAll(2, s) catch {};
}

/// Unattended (D17): a line for whoever may be watching. To every
/// terminal (`wall`, with `to_wall`), and, unless stdout already is the
/// journal (`JOURNAL_STREAM`: a unit with StandardOutput=journal+console,
/// as the watcher's and the boot unit's are), to the journal and the
/// console. Best effort: none of it may stop the rollback.
fn announce(a: std.mem.Allocator, envp: [*:null]const ?[*:0]const u8, line: []const u8, to_wall: bool) void {
    if (retry_out.on) {
        if (retry_out.n < retry_out.lines.len) {
            retry_out.lines[retry_out.n] = .{ .line = std.heap.page_allocator.dupe(u8, line) catch line, .to_wall = to_wall };
            retry_out.envp = envp;
            retry_out.n += 1;
        }
        return;
    }
    if (to_wall) if (a.alloc(u8, 4096)) |ob| {
        _ = nettools.runIn(a, "wall", &.{line}, ob, null, 5_000) catch {};
    } else |_| {};
    if (getenv(envp, "JOURNAL_STREAM") != null) return;
    journalLine(a, line);
    if (sys.open("/dev/console", sys.O_WRONLY | sys.O_NOCTTY | sys.O_NONBLOCK | sys.O_CLOEXEC, 0)) |fd| {
        defer sys.close(fd);
        _ = sys.writeAll(fd, std.fmt.allocPrint(a, "{s}\r\n", .{line}) catch line) catch {};
    } else |_| {}
}

/// How long a deferral's reason is not said again, and what the retry
/// that ends with it would say (docs/try.md -> The watcher).
const DEFERRED_SAY_S: i64 = @divExact(@import("../try/watch.zig").DEFERRED_WALL_MS, 1000);

/// The output of a retry of a deferred unattended rollback: kept back
/// until it has changed something or ends otherwise than with the same
/// reason, or the journal and every terminal would get it every 10 s.
var retry_out: struct {
    on: bool = false,
    /// Ended with a reason already said: dropped.
    drop: bool = false,
    file: sys.fd_t = -1,
    stdout: sys.fd_t = -1,
    stderr: sys.fd_t = -1,
    lines: [4]struct { line: []const u8, to_wall: bool } = undefined,
    envp: [*:null]const ?[*:0]const u8 = undefined,
    n: usize = 0,
} = .{};

fn holdOutput() void {
    retry_out = .{};
    retry_out.file = sys.memfdCreate("hostgraph-retry") catch return;
    retry_out.stdout = @intCast(sys.fcntl(1, sys.F_DUPFD_CLOEXEC, 10) catch return sys.close(retry_out.file));
    retry_out.stderr = @intCast(sys.fcntl(2, sys.F_DUPFD_CLOEXEC, 10) catch {
        sys.close(retry_out.stdout);
        return sys.close(retry_out.file);
    });
    sys.dup2(retry_out.file, 1) catch {};
    sys.dup2(retry_out.file, 2) catch {};
    retry_out.on = true;
}

/// The terminal and the journal again, with what was kept back (unless
/// dropped).
fn releaseOutput(a: std.mem.Allocator) void {
    if (!retry_out.on) return;
    retry_out.on = false;
    sys.dup2(retry_out.stdout, 1) catch {};
    sys.dup2(retry_out.stderr, 2) catch {};
    defer for ([_]sys.fd_t{ retry_out.file, retry_out.stdout, retry_out.stderr }) |fd| sys.close(fd);
    if (retry_out.drop) return;
    var buf: [4096]u8 = undefined;
    var off: u64 = 0;
    while (true) {
        const n = sys.pread(retry_out.file, &buf, off) catch break;
        if (n == 0) break;
        errOut(buf[0..n]);
        off += n;
    }
    for (retry_out.lines[0..retry_out.n]) |x| announce(a, retry_out.envp, x.line, x.to_wall);
}

/// The reason the session's last deferral gave, while it need not be said
/// again (`deferred`'s mtime: when it was said).
fn saidLately(a: std.mem.Allocator, state_dir: []const u8, id: []const u8) ?[]const u8 {
    const p = std.fmt.allocPrintSentinel(a, "{s}/tx/{s}/deferred", .{ state_dir, id }, 0) catch return null;
    var stx: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, p, sys.AT_SYMLINK_NOFOLLOW, &stx) catch return null;
    const age = sys.clockRealtime().sec - event.Time.of(&stx.mtime).sec;
    if (age < 0 or age >= DEFERRED_SAY_S) return null;
    return view.readAll(a, p, 4096) catch null;
}

/// One line to the journal (its native protocol: a datagram of
/// KEY=value lines), identifier `hostgraph`.
fn journalLine(a: std.mem.Allocator, line: []const u8) void {
    const fd = sys.socket(sys.AF_UNIX, sys.SOCK_DGRAM | sys.SOCK_CLOEXEC, 0) catch return;
    defer sys.close(fd);
    var addr = sys.SockaddrUn{};
    const path = "/run/systemd/journal/socket";
    @memcpy(addr.path[0..path.len], path);
    sys.connect(fd, &addr, @intCast(@sizeOf(u16) + path.len + 1)) catch return;
    const one = a.dupe(u8, line) catch return;
    for (one) |*c| if (c.* == '\n') {
        c.* = ' ';
    };
    const msg = std.fmt.allocPrint(a, "PRIORITY=5\nSYSLOG_IDENTIFIER=hostgraph\nMESSAGE={s}\n", .{one}) catch return;
    _ = sys.write(fd, msg) catch {};
}

fn getenv(envp: [*:null]const ?[*:0]const u8, name: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (envp[i]) |e| : (i += 1) {
        const x = std.mem.span(e);
        if (x.len > name.len and x[name.len] == '=' and std.mem.eql(u8, x[0..name.len], name)) return x[name.len + 1 ..];
    }
    return null;
}

/// A rollback records its state dir (its meta.json, the pending marker
/// when the kernel cannot name the directory); `recover` and the boot
/// unit read them from another working directory.
const relative_state_dir_msg = "--state-dir must be an absolute path, not {s}: the rollback records it for `hostgraph recover`, which resumes an interrupted rollback from another directory (at boot from /)";

/// Unattended, refused for now: said on stderr and in the journal; exit 5
/// (the watcher retries on the backstop's run, step 5). Not unattended:
/// a refusal (exit 2).
fn retryLater(a: std.mem.Allocator, o: Opts, envp: [*:null]const ?[*:0]const u8, id: []const u8, why: []const u8) u8 {
    if (o.unattended == null) return refuse("{s}", .{why});
    // The same reason: once, then every 5 minutes.
    if (saidLately(a, o.state_dir, id)) |last| if (std.mem.eql(u8, last, why)) {
        retry_out.drop = true;
        return EXIT_RETRY;
    };
    retry_out.drop = false;
    const line = std.fmt.allocPrint(a, "hostgraph: {s}: unattended rollback deferred: {s}; it is retried", .{ control.shortId(id), why }) catch why;
    sys.stderrPrint("{s}\n", .{line});
    if (getenv(envp, "JOURNAL_STREAM") == null) journalLine(a, line);
    // For the watcher's and the backstop's wall line: why it waits (a
    // message, not synced; `deferred` in the session's directory). Written
    // only when it is said: its mtime is that time.
    if (std.fmt.allocPrintSentinel(a, "{s}/tx/{s}", .{ o.state_dir, id }, 0)) |dz| {
        if (sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0)) |dfd| {
            defer sys.close(dfd);
            const tmp = std.fmt.allocPrintSentinel(a, ".deferred.{d}.tmp", .{sys.getpid()}, 0) catch return EXIT_RETRY;
            if (sys.openat(dfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o644)) |fd| {
                sys.writeAll(fd, why) catch {};
                sys.close(fd);
                sys.renameat(dfd, tmp, dfd, "deferred") catch {};
            } else |_| {}
        } else |_| {}
    } else |_| {}
    return EXIT_RETRY;
}

/// The rollback's own record cannot be written, and nothing was done.
fn unwritten(a: std.mem.Allocator, o: Opts, envp: [*:null]const ?[*:0]const u8, id: []const u8, comptime fmt: []const u8, args: anytype) u8 {
    return retryLater(a, o, envp, id, std.fmt.allocPrint(a, fmt, args) catch "no memory");
}

/// Unattended (D17): dpkg or apt running outside the session leaves the
/// package part for later instead of refusing; null if the lock is free
/// (or held by the session itself, which the stop ends).
fn dpkgBusy(a: std.mem.Allocator, id: []const u8) ?[]const u8 {
    switch (pkgrb.lock()) {
        .ok => |lk| {
            var l2 = lk;
            l2.deinit();
            return null;
        },
        .held => |h| {
            if (h.pid > 0 and control.inSession(h.pid, id)) return null;
            return if (h.pid > 0)
                std.fmt.allocPrint(a, "dpkg or apt is running (pid {d} holds {s})", .{ h.pid, h.path }) catch "dpkg or apt is running"
            else
                std.fmt.allocPrint(a, "dpkg or apt is running ({s} is locked)", .{h.path}) catch "dpkg or apt is running";
        },
        .failed => return null,
    }
}

/// Unattended: the other sessions open in the state dir (their ids and
/// pids), which no longer refuse it; "" if none.
fn otherSessions(a: std.mem.Allocator, state_dir: []const u8, ids: []const []const u8, id: []const u8) []const u8 {
    var running: std.ArrayList(u8) = .empty;
    for (ids) |x| {
        if (std.mem.eql(u8, x, id)) continue;
        if (openSession(a, state_dir, x)) |pid| running.print(a, "{s}{s} (pid {d})", .{ if (running.items.len > 0) ", " else "", control.shortId(x), pid }) catch {};
    }
    return running.items;
}

fn refuse(comptime fmt: []const u8, args: anytype) u8 {
    sys.stderrPrint("hostgraph: " ++ fmt ++ "\n", args);
    return EXIT_USAGE;
}

fn parse(args: []const [*:0]const u8) ?Opts {
    var o = Opts{};
    var i: usize = 0;
    var modes: usize = 0;
    var crash_at: ?[]const u8 = null;
    var crash_mode: []const u8 = "kill";
    var crash_wait: ?[*:0]const u8 = null;
    while (i < args.len) : (i += 1) {
        const a = std.mem.span(args[i]);
        if (testhooks.isOption(a)) testhooks.check(a);
        if (std.mem.eql(u8, a, "--dry-run")) {
            o.dry_run = true;
        } else if (std.mem.eql(u8, a, "--skip-conflicts")) {
            o.mode = .skip_conflicts;
            modes += 1;
        } else if (std.mem.eql(u8, a, "--force")) {
            o.mode = .force;
            modes += 1;
        } else if (std.mem.eql(u8, a, "--json")) {
            o.json = true;
        } else if (std.mem.eql(u8, a, "--no-units")) {
            o.no_units = true;
        } else if (std.mem.eql(u8, a, "--script")) {
            o.script = true;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--verbose")) {
            o.verbose = true;
        } else if (std.mem.eql(u8, a, "--to")) {
            i += 1;
            if (i >= args.len) return null;
            o.to = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--state-dir")) {
            i += 1;
            if (i >= args.len) return null;
            o.state_dir = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--test-crash-at")) {
            i += 1;
            if (i >= args.len) return null;
            // The boot split's failpoints act in the early part (adopted
            // on resume); given next to a crash point (docs/rollback.md ->
            // Failpoints).
            const v = std.mem.span(args[i]);
            if (std.mem.eql(u8, v, "boot-passphrase")) {
                o.test_passphrase = true;
            } else if (std.mem.eql(u8, v, "boot-ext-eio") or std.mem.eql(u8, v, "boot-ext-enospc")) {
                o.test_ext_err = v["boot-ext-".len..];
            } else if (std.mem.startsWith(u8, v, "boot-crash:")) {
                o.test_boot_crash = v["boot-crash:".len..];
                _ = bootCrashOf(o.test_boot_crash.?) orelse return null;
            } else if (std.mem.startsWith(u8, v, "early-slow:") or std.mem.startsWith(u8, v, "early-hang:")) {
                const n = std.fmt.parseInt(u64, v["early-slow:".len..], 10) catch return null;
                if (n == 0) return null;
                if (v[6] == 's') o.test_early_slow_ms = n else o.test_early_hang = @intCast(n);
            } else crash_at = v;
        } else if (std.mem.eql(u8, a, "--test-crash-mode")) {
            i += 1;
            if (i >= args.len) return null;
            crash_mode = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--unattended")) {
            i += 1;
            if (i >= args.len) return null;
            o.unattended = unattended.Reason.parse(std.mem.span(args[i])) orelse return null;
        } else if (std.mem.eql(u8, a, "--test-ssh-units")) {
            i += 1;
            if (i >= args.len) return null;
            o.test_ssh_units = std.mem.span(args[i]);
            _ = parseTestSsh(o.test_ssh_units.?) orelse return null;
        } else if (std.mem.eql(u8, a, "--test-sshd-config")) {
            i += 1;
            if (i >= args.len) return null;
            o.test_sshd_config = std.mem.span(args[i]);
            if (o.test_sshd_config.?.len < 2 or o.test_sshd_config.?[0] != '/') return null;
        } else if (std.mem.eql(u8, a, "--test-apt-config")) {
            i += 1;
            if (i >= args.len) return null;
            o.test_apt_config = std.mem.span(args[i]);
        } else if (std.mem.eql(u8, a, "--test-crash-wait")) {
            i += 1;
            if (i >= args.len) return null;
            crash_wait = args[i];
        } else if (o.tx == null and !std.mem.startsWith(u8, a, "-")) {
            o.tx = a;
        } else return null;
    }
    if (modes > 1 or o.tx == null) return null;
    if (o.script and (modes > 0 or o.dry_run or o.json or o.to != null or crash_at != null or o.unattended != null)) return null;
    o.mode_given = modes == 1;
    // Unattended: its own policy, not a mode to combine.
    if (o.unattended != null) {
        if (modes > 0) return null;
        o.mode = .skip_conflicts;
        o.mode_given = true;
    }
    if (crash_at) |c| o.test_crash = exec.Crash.parse(c, crash_mode) orelse return null;
    if (crash_wait) |w| {
        if (o.test_crash == null) return null;
        o.test_crash.?.wait = w;
    }
    if (o.state_dir.len == 0 or o.state_dir[0] != '/') o.relative_state_dir = true;
    while (o.state_dir.len > 1 and o.state_dir[o.state_dir.len - 1] == '/') o.state_dir = o.state_dir[0 .. o.state_dir.len - 1];
    return o;
}

/// The state dir as the kernel names it: the transaction dir's link in
/// /proc/self/fd without its last two components (`tx/<txid>`).
fn canonicalStateDir(a: std.mem.Allocator, rtx: anytype) ?[]const u8 {
    var pb: [48]u8 = undefined;
    const buf = a.alloc(u8, 4096) catch return null;
    const l = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{rtx.dirfd}), buf) catch return null;
    const x = std.mem.findScalarLast(u8, l, '/') orelse return null;
    const y = std.mem.findScalarLast(u8, l[0..x], '/') orelse return null;
    return if (y == 0) "/" else l[0..y];
}

/// A session that did not end has no rescan of its risk zone: compare
/// the zone with the pre-copy it left (`risk/<n>.tar` stays) and report
/// what differs and no event of the session explains. Reported only,
/// never rolled back: without the session's end nothing says when it
/// changed (phase 2 step 14).
fn crashedRiskNotes(a: std.mem.Allocator, m: *model.Model, txdir: []const u8) void {
    const rz = m.meta.get("risk_zone") orelse return;
    if (!rz.isArray()) return;
    var zones: std.ArrayList([]const u8) = .empty;
    for (rz.array) |z| zones.append(a, Value.str(z.get("zone")) orelse return) catch return;
    if (zones.items.len == 0) return;
    const dz = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ txdir, riskzone.DIR }, 0) catch return;
    const dfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(dfd);
    var start = riskzone.nowTime();
    if (Value.str(m.meta.get("start"))) |st| if (riskzone.parseRfc3339(st)) |sec| {
        start = .{ .sec = sec, .nsec = 0 };
    };
    const sd = Value.str(m.meta.get("state_dir_canonical")) orelse "";
    var man = riskzone.load(a, dfd, zones.items, start, sd);
    defer man.deinit();
    var ctx = CrashedOwned{ .a = a };
    for (m.events) |*e| {
        if (e.path) |p| ctx.paths.put(a, p, {}) catch return;
        if (e.to) |p| ctx.paths.put(a, p, {}) catch return;
        if (e.eff == .rename or e.eff == .rmdir) {
            if (e.path) |p| ctx.dirs.put(a, p, {}) catch return;
            if (e.to) |p| ctx.dirs.put(a, p, {}) catch return;
        }
    }
    const res: u64 = @intCast(@max(1, sys.coarseResolutionNs()));
    var unread: riskzone.Unread = .{};
    const diffs = riskzone.rescan(&man, a, .{ .ctx = &ctx, .f = CrashedOwned.owns }, res, &unread) catch return;
    if (unread.n > 0) m.notes.append(m.alloc(), .{
        .kind = .outside,
        .seq = m.last_seq,
        .step = 0,
        .path = m.alloc().dupe(u8, unread.first) catch return,
        .text = std.fmt.allocPrint(m.alloc(), "not looked at (errno {d}; {d} such in the risk zone): what changed there is not known", .{ unread.errno, unread.n }) catch return,
    }) catch return;
    for (diffs) |d| {
        const link = systemd.isUnitLinkPath(d.path) and (if (d.stx) |x| event.kindFromMode(x.mode) == .symlink else true) and (if (d.entry) |x| x.kind == .symlink else true);
        const what = if (d.change == .replaced) "replaced" else @tagName(d.change);
        m.notes.append(m.alloc(), .{
            .kind = if (link) .unit_link else .outside,
            .seq = m.last_seq,
            .step = 0,
            .path = m.alloc().dupe(u8, d.path) catch return,
            .text = std.fmt.allocPrint(m.alloc(), "{s} in the risk zone since the session started; the session did not end, so nothing says who changed it", .{what}) catch return,
        }) catch return;
    }
}

const CrashedOwned = struct {
    a: std.mem.Allocator,
    paths: std.StringHashMapUnmanaged(void) = .empty,
    dirs: std.StringHashMapUnmanaged(void) = .empty,

    fn owns(ctx: *anyopaque, path: []const u8, _: @import("../events/event.zig").Id) bool {
        const c: *CrashedOwned = @ptrCast(@alignCast(ctx));
        if (c.paths.contains(path)) return true;
        var p = path;
        while (std.fs.path.dirname(p)) |d| {
            if (d.len <= 1) break;
            if (c.dirs.contains(d)) return true;
            p = d;
        }
        return false;
    }
};

/// The process `pid` from a meta.json runs a hostgraph binary.
pub fn hostgraphAlive(pid: i64) bool {
    if (pid <= 0) return false;
    var pb: [64]u8 = undefined;
    var lb: [4096]u8 = undefined;
    const target = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/{d}/exe", .{pid}), &lb) catch return false;
    return std.mem.startsWith(u8, std.fs.path.basename(target), "hostgraph");
}

/// A session whose root has ended but whose supervisor is still in its
/// session end (fetching .debs, writing rollback.sh): the rollback does
/// not wait for that. `<txdir>/rollback-started` makes its downloads
/// stop (debs.KeepOpts.cancel_dir); the rollback then waits 10 s at
/// most for the supervisor to finish the record, and goes on either way.
/// A session still running is the stop's (stopThenResume, `stopped`).
fn endSessionEnd(a: std.mem.Allocator, txdir: []const u8) void {
    // A rollback's end still keeping .debs, its locks released: the same
    // (its downloads stop, its local work gets the grace).
    if (keepingPid(a, txdir)) |pid| {
        markRollbackStarted(txdir);
        _ = leftovers.waitExit(@intCast(pid), 10_000);
        return;
    }
    const mb = view.readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return, 64 << 20) catch return;
    const meta = @import("../view/jsonread.zig").parse(a, mb) catch return;
    if (txmod.Tx.openStatus(Value.str(meta.get("status")) orelse "")) return;
    const sup = meta.get("supervisor") orelse return;
    const pid = Value.int(sup.get("pid")) orelse return;
    if (!hostgraphAlive(pid)) return;
    markRollbackStarted(txdir);
    _ = leftovers.waitExit(@intCast(pid), 10_000);
}

/// How long an unattended rollback lets a stopped session's supervisor
/// finish its record before it kills it (docs/try.md -> How late a
/// deadline rollback can be).
const SESSION_END_MS: i32 = 30_000;
/// How long it then waits for the killed supervisor to be gone.
const KILL_WAIT_MS: i32 = 5_000;

/// The supervisor (`pidfd`) has exited, or meta.json no longer says
/// `running` (its record is complete: `finished`, with its `final`
/// events), within `ms`.
fn waitFinished(a: std.mem.Allocator, txdir: []const u8, pidfd: sys.fd_t, ms: i32) bool {
    const mp = std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return false;
    var left = ms;
    while (true) {
        if (view.readAll(a, mp, 64 << 20)) |mb| {
            if (@import("../view/jsonread.zig").parse(a, mb)) |meta| {
                if (Value.str(meta.get("status"))) |st| if (!txmod.Tx.openStatus(st)) return true;
            } else |_| {} // read during a rewrite: next round
        } else |_| {}
        if (left <= 0) return false;
        var fds = [_]sys.pollfd{.{ .fd = pidfd, .events = sys.POLLIN, .revents = 0 }};
        const n = sys.poll(&fds, @min(left, 100)) catch return false;
        if (n > 0) return true;
        left -= 100;
    }
}

fn bootId(buf: *[64]u8) []const u8 {
    return std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", buf) catch "", "\n");
}

fn tsNs(t: sys.timespec) i64 {
    return @as(i64, t.sec) * 1_000_000_000 + t.nsec;
}

/// The session's end E as of now (cases `stopped`), or this boot's start
/// (case `boot`).
fn endNow(a: std.mem.Allocator, c: sessend.Case) sessend.Rec {
    var bb: [64]u8 = undefined;
    const rt = tsNs(sys.clockRealtime());
    const bt = tsNs(sys.clockBoottime());
    const boot = a.dupe(u8, bootId(&bb)) catch "";
    return if (c == .boot) .{ .case = .boot, .rt_ns = rt - bt, .bt_ns = 0, .boot = boot } else .{ .case = c, .rt_ns = rt, .bt_ns = bt, .boot = boot };
}

/// What the session's file (`end_state`) says of its end, completed with
/// what this run finds out, into the run (docs/rollback.md -> The
/// session's end, the table). One place for every run of the binary.
const EndJudge = struct {
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    txdir: []const u8,
    /// The session's meta.json and log, for the model of all of it.
    meta: []const u8,
    events: []const u8,
    r: *exec.Run,
    lo: ?Leftover = null,
    stop_failed: bool = false,
    /// An earlier rollback judged the session and left no file
    /// (v0.1.0-alpha.1): by the session's last event, so E stays that.
    judged_before: bool = false,
    /// Add to the file (not a dry run: it judges the same, and writes
    /// nothing).
    record: bool,
    zone: *const tz.Zone,
    /// The directory times an unfinished alpha.1 rollback decided.
    alpha_times: ?Value = null,
    /// An earlier run of this rollback acted without the file (why): this
    /// one goes on the same way, or it would take that run's changes for
    /// somebody's after the session.
    without: ?[]const u8 = null,
    /// Run unattended, or a person's run that goes on with (or stands
    /// for) an unattended one: its policy, whoever started it.
    unattended: bool = false,

    objects: usize = 0,
    /// Out of time: of how many.
    of: usize = 0,
    ms: u64 = 0,

    fn run(j: *EndJudge) !void {
        // Kept: what goes in `j.a`. The file's text, read and read again,
        // and the lists of the pass are this function's.
        var work = @import("../bigarena.zig").BigArena.init(j.gpa);
        defer work.deinit();
        const a = work.allocator();
        var kp = endstate.Keeper{ .a = j.a };
        const r = j.r;
        const m = r.m;
        const t0 = tsNs(sys.clockMonotonic());
        if (j.without) |why| return j.goWithout(why);
        var f = while (true) {
            break endstate.read(a, j.txdir) catch |e| {
                if (!j.unattended or (e != error.Unreadable and e != error.Malformed)) return e;
                const why = if (e == error.Malformed) "damaged" else own.errnoText(a);
                if (if (own.unattended) own.again() else r.host.again()) continue;
                return j.goWithout(try std.fmt.allocPrint(j.a, "{s}/" ++ endstate.NAME ++ " cannot be read: {s}", .{ j.txdir, why }));
            };
        };
        var bb: [64]u8 = undefined;
        const boot = try a.dupe(u8, bootId(&bb));
        const clk = endstate.Clock{ .rt = tsNs(sys.clockRealtime()), .bt = tsNs(sys.clockBoottime()), .boot = boot };
        var lines: std.ArrayList(u8) = .empty;
        const mine = m.range.after == null and m.range.until == null and m.from == null;
        const all = if (mine) m else try model.load(j.gpa, j.meta, j.events);
        defer if (!mine) all.deinit();
        const when: endstate.Judge.When = if (j.stop_failed) .stop_failed else if (j.lo) |l| (if (all.left == null and l.sup != 0) .no_left_yet else .before_stop) else .ended;
        const ending = when == .ended or when == .stop_failed;
        var left: std.ArrayList([]const u8) = .empty;
        var jd = try endstate.Judge.init(a, all, &r.host, r.ctime_window_ns, clk, when);
        if (!all.has_final) {
            if (ending) {
                const e = f.e orelse blk: {
                    const e = endOf(a, all, clk, j.judged_before, !j.unattended);
                    try endstate.lineE(&lines, a, e);
                    // Durable before anything is judged by it, and what
                    // stands (another run may have been first).
                    if (j.record) {
                        f = try endstate.append(a, j.txdir, lines.items, &.{});
                        lines.clearRetainingCapacity();
                    }
                    break :blk f.e orelse e;
                };
                r.end_rec = e;
                r.end_rec.?.boot = try j.a.dupe(u8, e.boot);
                const thr = sessend.threshold(e, clk.rt, clk.bt, clk.boot);
                if (e.case == .last_event) jd.last_ns = thr else {
                    jd.end_ns = thr;
                    var fb: [24]u8 = undefined;
                    var lb: [64]u8 = undefined;
                    const w = try a.dupe(u8, planmod.localTs(&lb, j.zone, json.formatTs(&fb, @divFloor(thr, 1_000_000_000), @mod(thr, 1_000_000_000))));
                    m.end_note = try std.fmt.allocPrint(j.a, "{s} ({s})", .{ w, sessend.why(e.case) });
                    r.end_conflict = try std.fmt.allocPrint(j.a, "changed after the session's end ({s}: {s})", .{ w, sessend.why(e.case) });
                }
                m.snap_note = snapNote(j.a, j.txdir, j.zone);
            }
            if (all.left == null) if (j.lo) |l| {
                const x = leftovers.heldForWrite(a, l.procs);
                jd.held = x.held;
                jd.held_all = !x.whole;
            };
            // Every object of the log at once, not only those of this plan.
            var pass: live.Pass = undefined;
            try pass.begin(&r.host, try jd.hashed(&f));
            defer pass.end();
            for (all.objs.items, 0..) |*ob, i| {
                if (f.verdict(ob) != null) continue;
                pass.next();
                if (r.outOfTime()) {
                    // What is judged stands; the late part goes on from it.
                    j.of = all.objs.items.len;
                    if (j.record and lines.items.len > 0) _ = try endstate.append(a, j.txdir, lines.items, left.items);
                    return error.Deadline;
                }
                const v: ?endstate.Verdict = while (true) {
                    break jd.one(@intCast(i)) catch |e| {
                        if (e != error.Unreadable) return e;
                        if (r.host.again()) continue;
                        try r.unread.put(j.a, try j.a.dupe(u8, ob.id.?), r.host.errno);
                        break null;
                    };
                };
                const x = v orelse continue;
                try endstate.lineO(&lines, a, ob.id.?, x);
                if (x == .state) try left.append(a, jd.paths[i].?);
                j.objects += 1;
            }
        }
        if (j.record and lines.items.len > 0) {
            f = try endstate.append(a, j.txdir, lines.items, left.items);
        } else try f.add(a, lines.items);
        lines.clearAndFree(a);
        // Directories with a `final` event, the session's or an earlier
        // rollback's: whether their times go back.
        if (j.lo == null or j.stop_failed) {
            for (m.objs.items, r.dir_times) |*ob, *t| t.* = try f.times(a, ob);
            if (j.alpha_times) |x| try alphaTimes(r, a, x, &lines);
            try r.judgeTimes(a, &lines);
            if (lines.items.len > 0) {
                if (j.record) {
                    f = try endstate.append(a, j.txdir, lines.items, &.{});
                } else try f.add(a, lines.items);
                for (m.objs.items, r.dir_times) |*ob, *t| t.* = try f.times(a, ob);
            }
        }
        for (m.objs.items, r.verdict) |*ob, *v| v.* = try kp.keep(f.verdict(ob));
        if (!ending) try j.undecided(all, &jd);
        j.ms = @intCast(@max(0, @divFloor(tsNs(sys.clockMonotonic()) - t0, 1_000_000)));
        r.judged = j.objects;
        r.judged_ms = j.ms;
        m.endstate_note = try j.note(all);
    }

    /// Unattended and the file cannot be read: nothing is judged and
    /// nothing written to it. A session with `final` events that left
    /// nothing running: the file can hold only directory times (what the
    /// supervisor adds needs L, what a rollback adds a missing `final`),
    /// so the objects go by those events. Else what it left is not known.
    fn goWithout(j: *EndJudge, why: []const u8) !void {
        const r = j.r;
        const m = r.m;
        const mine = m.range.after == null and m.range.until == null and m.from == null;
        const all = if (mine) m else try model.load(j.gpa, j.meta, j.events);
        defer if (!mine) all.deinit();
        r.end_unread = why;
        r.end_unknown = !all.has_final or all.left != null;
        // Before the stop: whatever is found is judged again after it.
        if (j.lo != null and !j.stop_failed) {
            const run_ = try j.a.alloc(bool, m.objs.items.len);
            @memset(run_, true);
            const since = try j.a.alloc(bool, m.objs.items.len);
            @memset(since, false);
            r.running = run_;
            r.changed_since = since;
        }
    }

    /// Before the stop: what may still change, and what did since the last
    /// event (its conflicts are provisional), per object of the plan.
    fn undecided(j: *EndJudge, all: *const model.Model, jd: *const endstate.Judge) !void {
        const r = j.r;
        var by_id: std.StringHashMapUnmanaged(u32) = .empty;
        for (all.objs.items, 0..) |*ob, i| if (ob.id) |k| try by_id.put(j.a, k, @intCast(i));
        const run_ = try j.a.alloc(bool, r.m.objs.items.len);
        const since = try j.a.alloc(bool, r.m.objs.items.len);
        for (r.m.objs.items, run_, since) |*ob, *x, *y| {
            const i = by_id.get(ob.id orelse "");
            x.* = if (i) |k| jd.mayChange(k) else jd.when == .no_left_yet;
            y.* = if (i) |k| x.* and try jd.changedSinceLast(k) else false;
        }
        r.running = run_;
        r.changed_since = since;
    }

    fn note(j: *EndJudge, all: *const model.Model) !?[]const u8 {
        const a = j.a;
        const r = j.r;
        const m = r.m;
        var o: std.ArrayList(u8) = .empty;
        const cmp = try r.compared();
        var judged: usize = 0;
        var changed: usize = 0;
        var missing: usize = 0;
        for (r.verdict, cmp) |v, c| if (c) if (v) |x| {
            judged += 1;
            switch (x) {
                .changed => changed += 1,
                .missing => missing += 1,
                .state => {},
            }
        };
        if (!m.has_final and j.lo == null) try o.print(a, "the session's end state, not recorded by the session ({s}/" ++ endstate.NAME ++ "): {d} object{s} judged, {d} changed after its end, {d} not found where it left them", .{ j.txdir, judged, plural(judged), changed, missing });
        // What nobody can tell from the session's own: said, never silent.
        // With `final` events only for a session that left processes (its
        // files were open to others for as long as those ran).
        if (j.lo == null and (!m.has_final or all.left != null)) {
            var late: std.ArrayList([]const u8) = .empty;
            const lasts = try endstate.ownLast(a, m);
            const paths = try model.endPaths(a, m);
            for (m.objs.items, r.verdict, cmp, 0..) |*ob, v, c, i| {
                if (!c or ob.final_of != null) continue;
                const is = if (v) |x| x == .state and x.state.late else if (ob.final) |f| lateFinal(f, lasts[i], r.ctime_window_ns) else false;
                if (is) try late.append(a, paths[i] orelse "?");
            }
            if (late.items.len > 0) {
                std.mem.sort([]const u8, late.items, {}, struct {
                    fn lt(_: void, x: []const u8, y: []const u8) bool {
                        return std.mem.order(u8, x, y) == .lt;
                    }
                }.lt);
                try o.print(a, "{s}counted as the session's, though changed after its last event on them (through a file it held open, or by somebody else before its end):", .{if (o.items.len > 0) "\n" else ""});
                for (late.items) |p| try o.print(a, "\n  {s}", .{p});
            }
        }
        return if (o.items.len > 0) o.items else null;
    }
};

fn lateFinal(f: Value, own_ns: i64, window_ns: i64) bool {
    const t = exec.parseTime(Value.str(f.get("ctime")) orelse return false) orelse return false;
    return @as(i64, t.sec) * std.time.ns_per_s + t.nsec > own_ns + window_ns;
}

/// E for a session without `final` events that has none recorded: a later
/// boot, its start; else the session's last event. By hand also that when
/// boots between are not excluded: what was changed in them is a conflict.
fn endOf(a: std.mem.Allocator, m: *const model.Model, clk: endstate.Clock, judged_before: bool, by_hand: bool) sessend.Rec {
    const sboot = if (m.meta.get("host")) |h| Value.str(h.get("boot_id")) orelse "" else "";
    const later = sboot.len > 0 and clk.boot.len > 0 and !std.mem.eql(u8, sboot, clk.boot);
    if (later and !judged_before and (!by_hand or bootBefore(a, sboot))) return endNow(a, .boot);
    const rt = @max(1, (vmodel.parseTsMs(m.last_ts) orelse 0) * 1_000_000);
    // The last event on this boot's BOOTTIME, so a clock step from now on
    // is seen; in a later boot it has none.
    return .{ .case = .last_event, .rt_ns = rt, .bt_ns = if (later) 0 else @max(0, rt - (clk.rt - clk.bt)), .boot = if (later) sboot else clk.boot };
}

/// Whether the journal says that `boot` was the boot before this one.
fn bootBefore(a: std.mem.Allocator, boot: []const u8) bool {
    var ob: [4096]u8 = undefined;
    const r = nettools.run(a, "journalctl", &.{ "-b", "-1", "-n", "1", "-o", "export", "--output-fields=_BOOT_ID", "--no-pager" }, &ob, false) catch return false;
    const id = std.mem.replaceOwned(u8, a, boot, "-", "") catch return false;
    return r.status == 0 and std.mem.indexOf(u8, r.out, std.fmt.allocPrint(a, "\n_BOOT_ID={s}\n", .{id}) catch return false) != null;
}

/// The directory times an alpha.1 rollback decided before its first change
/// (its meta.json `dir_times`: the `times` steps to run), as lines: its
/// own steps have changed those directories since.
fn alphaTimes(r: *exec.Run, a: std.mem.Allocator, dt: Value, lines: *std.ArrayList(u8)) !void {
    for (r.p.steps, 0..) |s, i| {
        if (s.kind != .times or r.dir_times[s.obj] != null or r.m.obj(s.obj).final == null) continue;
        const goes = if (dt.isArray()) for (dt.array) |x| {
            if (Value.int(x)) |n| if (n == i) break true;
        } else false else false;
        const at: ?event.Time = if (goes) null else blk: {
            const st = r.host.lookup(r.m.obj(s.obj).final_path orelse s.path, false) catch null;
            break :blk if (st) |x| x.ctime else .{ .sec = 0, .nsec = 0 };
        };
        try endstate.lineT(lines, a, r.m.obj(s.obj), .{ .kept = at });
    }
}

/// The refusal of a rollback that has changed something but has no end
/// recorded (a session without `final` events): only the version that
/// started it can go on, by its own rules. Null: `u` is not that case.
fn noRecordWhy(a: std.mem.Allocator, o: Opts, id: []const u8, u: Unfinished, wal: []const u8) ?[]const u8 {
    if (!endstate.holdsAction(a, wal)) return null;
    const by = if (u.meta.get("supervisor")) |s| Value.str(s.get("version")) orelse "?" else "?";
    const head = std.fmt.allocPrint(a, "rollback {s} of {s}, started by hostgraph {s}, changed something and has no record of the session's end state ({s}/tx/{s}/" ++ endstate.NAME ++ "): hostgraph {s} cannot tell its changes from later ones; nothing was changed", .{ control.shortId(u.id), control.shortId(id), by, o.state_dir, id, session.VERSION }) catch return "no end record";
    if (std.mem.eql(u8, by, session.VERSION))
        return std.fmt.allocPrint(a, "{s}. This version writes that file before its first change: it was removed since; put it back to go on", .{head}) catch head;
    const sd = if (std.mem.eql(u8, o.state_dir, "/var/lib/hostgraph")) "" else std.fmt.allocPrint(a, " --state-dir {s}", .{o.state_dir}) catch "";
    // Its target too: another one is refused ("resume it first").
    const to = if (checkpointIn(u.meta)) |c| std.fmt.allocPrint(a, " --to {d}", .{c.n}) catch "" else "";
    return std.fmt.allocPrint(a, "{s}.\n  Finish it with hostgraph {s} (HOSTGRAPH below: the path of that version's binary, from its release):\n    HOSTGRAPH rollback{s} {s}{s} --dry-run    shows what is left\n    HOSTGRAPH rollback{s} {s}{s} --force      finishes it; what changed after the session is overwritten too", .{
        head, by, sd, control.shortId(id), to, sd, control.shortId(id), to,
    }) catch head;
}

/// Who took the end snapshots of a session whose supervisor died
/// (`end_snapshots`: its watcher, or the rollback that established E),
/// when, and whether they were taken again at E, for the report.
fn snapNote(a: std.mem.Allocator, txdir: []const u8, zone: anytype) ?[]const u8 {
    const e = @import("../try/watch.zig").readEndSnaps(a, txdir) orelse return null;
    if (e.parts.len == 0) return null;
    var lb: [64]u8 = undefined;
    const when = a.dupe(u8, planmod.localTs(&lb, zone, e.at)) catch e.at;
    if (std.mem.eql(u8, e.taken_by, "rollback")) {
        const by = if (e.rollback.len > 0) std.fmt.allocPrint(a, "rollback {s}", .{control.shortId(e.rollback)}) catch "this rollback" else "this rollback";
        if (e.replaced.len > 0) {
            var lb2: [64]u8 = undefined;
            const was = a.dupe(u8, planmod.localTs(&lb2, zone, e.replaced_at)) catch e.replaced_at;
            return std.fmt.allocPrint(a, "its end snapshots ({s}) were taken again by {s} at {s}, its end (it emptied the session's cgroup); its {s}'s, at {s}, came while processes of the session still ran", .{ e.parts, by, when, e.replaced, was }) catch null;
        }
        if (std.mem.eql(u8, e.after, "stop"))
            return std.fmt.allocPrint(a, "its end snapshots ({s}) were taken by {s} at {s}, its end (it emptied the session's cgroup; the supervisor was gone)", .{ e.parts, by, when }) catch null;
        return std.fmt.allocPrint(a, "its end snapshots ({s}) were taken by {s} at {s}, after it stopped the session and killed its supervisor", .{ e.parts, by, when }) catch null;
    }
    if (e.cgroup_empty == false)
        return std.fmt.allocPrint(a, "its end snapshots ({s}) were taken by its watcher at {s}, after its supervisor died, while processes of the session still ran; no rollback emptied its cgroup, so they were not taken again{s}", .{
            e.parts, when,
            if (e.late) " (late: the watcher was restarted; changes by others since the supervisor died count as the session's)" else "",
        }) catch null;
    return std.fmt.allocPrint(a, "its end snapshots ({s}) were taken by its watcher at {s}, after its supervisor died{s}", .{
        e.parts, when,
        if (e.late) " (late: the watcher was restarted; changes by others since the supervisor died count as the session's)" else "",
    }) catch null;
}

/// Is something of the session's left as it is (exit 4)? The one answer,
/// for a run that acted and for one that had nothing to do.
fn leaves(r: *const exec.Run, up: *const unitsrb.Prep, sp: *const sysctlrb.Prep, np: *const netrb.Prep) bool {
    for (r.status) |s| if (s.tag == .skipped or s.tag == .conflict) return true;
    return !up.ok or !sp.ok or netrb.exceptions(np) or r.end_unknown or r.p.stays;
}

fn markRollbackStarted(txdir: []const u8) void {
    var b: [4200]u8 = undefined;
    const dz = sys.bufPrintZ(&b, "{s}", .{txdir});
    const dfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(dfd);
    const fd = sys.openat(dfd, "rollback-started", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return;
    sys.close(fd);
}

/// meta.json says `arming` and its supervisor runs.
fn armingLive(a: std.mem.Allocator, txdir: []const u8) bool {
    const mb = view.readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return false, 64 << 20) catch return false;
    const meta = @import("../view/jsonread.zig").parse(a, mb) catch return false;
    if (!std.mem.eql(u8, Value.str(meta.get("status")) orelse "", "arming")) return false;
    return runningPid(meta) != null;
}

pub fn runningPid(meta: Value) ?i64 {
    if (!txmod.Tx.openStatus(Value.str(meta.get("status")) orelse "")) return null;
    const sup = meta.get("supervisor") orelse return null;
    const pid = Value.int(sup.get("pid")) orelse return null;
    return if (hostgraphAlive(pid)) pid else null;
}

/// recover: for every armed `try` of an earlier boot, the decision
/// (`expired`, by the boot; a `confirmed` one is followed), the `expired`
/// record, then a rollback that has not acted yet with its pending
/// marker (`--unattended boot`): the loop over the pending markers runs it
/// like any interrupted one. The armed marker goes once that marker is
/// durable.
/// False: something could not be read, and nothing covers for it.
fn armedOfEarlierBoots(gpa: std.mem.Allocator, a: std.mem.Allocator, this_boot: []const u8) bool {
    const tryarm = @import("../try/arm.zig");
    const tryrec = @import("../try/record.zig");
    const arming = @import("../try/arming.zig");
    const names = while (true) break tryarm.list(a, tryarm.ARMED_DIR) catch {
        if (own.again()) continue;
        sys.stderrPrint("hostgraph: recover: cannot read {s} (errno {d}): whether a try waits is not known\n", .{ tryarm.ARMED_DIR, sys.last_errno });
        return false;
    };
    var ok = true;
    for (names) |name| {
        const mk = switch (tryarm.load(a, name)) {
            .there => |x| x,
            .absent => continue,
            .err => |e| {
                sys.stderrPrint("hostgraph: recover: {s}/{s} cannot be read ({s}), and no session of that name is in " ++ own.DEFAULT_STATE_DIR ++ "\n", .{ tryarm.ARMED_DIR, name, e });
                ok = false;
                continue;
            },
        };
        // A boot not known (neither the marker nor meta.json): rolled back.
        if (std.mem.eql(u8, mk.boot, this_boot)) continue; // this boot's: its watcher's
        const short = control.shortId(mk.tx);
        if (!dirExists(a, mk.state_dir, mk.tx)) {
            sys.stderrPrint("hostgraph: recover: try {s}: {s}/tx/{s} not found; marker kept\n", .{ short, mk.state_dir, mk.tx });
            continue;
        }
        const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ mk.state_dir, mk.tx }) catch continue;
        const lockfd = switch (tryLock(a, mk.state_dir)) {
            .held => |fd| fd,
            else => {
                out(std.fmt.allocPrint(a, "hostgraph: recover: try {s}: another rollback is running in {s}; left for later\n", .{ short, mk.state_dir }) catch "");
                continue;
            },
        };
        defer sys.close(lockfd);
        const d = switch (decision.take(a, txdir, .expired, "recover (boot)") catch |e| {
            sys.stderrPrint("hostgraph: recover: try {s}: cannot write its decision ({s}, errno {d}); left for later\n", .{ short, @errorName(e), sys.last_errno });
            continue;
        }) {
            .won => |x| x,
            .lost => |x| x,
        };
        if (d.kind == .confirmed) {
            _ = arming.followConfirmed(a, mk.tx, txdir, d, "recover (boot)");
            out(std.fmt.allocPrint(a, "hostgraph: recover: try {s} was confirmed at {s} ({s}); nothing to roll back\n", .{ short, d.ts, d.by }) catch "");
            continue;
        }
        const recs = tryrec.load(a, txdir).orNull() orelse &.{};
        if (tryrec.last(recs, .rolled_back) != null) {
            _ = tryarm.remove(a, tryarm.ARMED_DIR, mk.tx) catch {};
            continue;
        }
        if (d.kind == .expired and tryrec.last(recs, .expired) == null) {
            const f = tryrec.Fields.init(a);
            f.w.fieldStr("by", "recover (boot)") catch {};
            f.w.fieldStr("why", "armed in an earlier boot, not confirmed") catch {};
            _ = tryrec.append(a, txdir, .expired, f, true) catch {};
        }
        if (pending.of(a, mk.tx).orNull()) |rid| {
            out(std.fmt.allocPrint(a, "hostgraph: recover: try {s}: rollback {s} is pending\n", .{ short, control.shortId(rid) }) catch "");
        } else {
            const rid = beginPending(gpa, a, mk.state_dir, mk.tx, .boot, null) catch |e| {
                sys.stderrPrint("hostgraph: recover: try {s}: cannot start its rollback ({s}, errno {d}); marker kept\n", .{ short, @errorName(e), sys.last_errno });
                continue;
            };
            out(std.fmt.allocPrint(a, "hostgraph: recover: try {s} was armed in an earlier boot and not confirmed: rollback {s}\n", .{ short, control.shortId(rid) }) catch "");
        }
        _ = tryarm.remove(a, tryarm.ARMED_DIR, mk.tx) catch {};
    }
    return ok;
}

/// A rollback of transaction `id` that has not acted (`planned: false`),
/// unattended for `ur`, with its pending marker, durable; its own
/// rollback.sh written first (the marker names it).
/// Its first run (the loop over the pending markers) plans it.
/// `script`: the marker names this one instead (lost).
fn beginPending(gpa: std.mem.Allocator, a: std.mem.Allocator, state_dir: []const u8, id: []const u8, ur: unattended.Reason, script_in: ?[]const u8) ![]const u8 {
    var rtx = txmod.Tx{};
    try rtx.create(state_dir);
    var uts: sys.Utsname = undefined;
    sys.uname(&uts);
    var bb: [64]u8 = undefined;
    var mw = MetaW{
        .a = a,
        .rtx = &rtx,
        .rolls_back = id,
        // Unattended: conflicts skipped (access objects forced), as
        // `--unattended` sets it; the marker says so for rollback.sh.
        .mode = .skip_conflicts,
        .state_dir = state_dir,
        .start = sys.clockRealtime(),
        .hostname = a.dupe(u8, cstr(&uts.nodename)) catch "",
        .kernel = a.dupe(u8, cstr(&uts.release)) catch "",
        .boot_id = a.dupe(u8, bootId(&bb)) catch "",
        .os = session.readOsName(a.alloc(u8, 256) catch &.{}),
        .state_canon = canonicalStateDir(a, &rtx) orelse state_dir,
        .to = null,
        .planned = false,
    };
    mw.unattended = ur;
    mw.write();
    var sh = script_in orelse try ownScriptPath(a, mw.state_canon, rtx.id);
    if (script_in == null) while (true) break writePlanScript(gpa, a, rtx.dirfd, state_dir, id) catch |e| {
        if (own.again()) continue;
        // The session's log cannot be read: the script its end wrote.
        const theirs = try std.fmt.allocPrint(a, "{s}/tx/{s}/rollback.sh", .{ mw.state_canon, id });
        if (own.exists(theirs)) {
            sh = theirs;
        } else sys.stderrPrint("hostgraph: recover: cannot write {s}/rollback.sh ({s}); without the binary this rollback cannot be resumed\n", .{ rtx.dir, @errorName(e) });
    };
    try writeMarker(a, rtx.id, id, mw.state_canon, .skip_conflicts, sh, null, ur);
    return a.dupe(u8, rtx.id);
}

/// recover: a rollback of a `try` that has finished: `rolled_back` in
/// try.jsonl (once), the armed marker gone.
fn tryRolledBack(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, id: []const u8, code: u8) void {
    const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ state_dir, id }) catch return;
    if (!isTry(a, txdir)) return;
    const rm = readMeta(a, state_dir, rid) orelse return;
    const st = Value.str(rm.get("status")) orelse "";
    var cb: [1024]u8 = undefined;
    if (!std.mem.eql(u8, st, "finished") and !std.mem.eql(u8, st, "incomplete") and view.completedStatus(state_dir, rid, &cb) == null) return;
    const tryrec = @import("../try/record.zig");
    const f = tryrec.Fields.init(a);
    f.w.fieldInt("exit_code", code) catch {};
    f.w.fieldStr("by", "recover") catch {};
    f.w.fieldStr("rollback", rid) catch {};
    _ = tryrec.appendUnless(a, txdir, .rolled_back, f, true, &.{.rolled_back}) catch {};
    const tryarm = @import("../try/arm.zig");
    _ = tryarm.remove(a, tryarm.ARMED_DIR, id) catch {};
}

/// The state dir's rollback lock (`<state dir>/rollback.lock`, flock),
/// without waiting: one rollback at a time per state dir. Its records are
/// what this process writes from here on (sys.room).
const Lock = union(enum) { held: sys.fd_t, busy, failed: []const u8 };
fn tryLock(a: std.mem.Allocator, state_dir: []const u8) Lock {
    sys.state_dir = state_dir;
    const lockp = std.fmt.allocPrintSentinel(a, "{s}/rollback.lock", .{state_dir}, 0) catch return .{ .failed = state_dir };
    const fd = sys.open(lockp, sys.O_RDWR | sys.O_CREAT | sys.O_CLOEXEC, 0o600) catch return .{ .failed = lockp };
    sys.flock(fd, sys.LOCK_EX | sys.LOCK_NB) catch {
        sys.close(fd);
        return .busy;
    };
    return .{ .held = fd };
}

/// Whether `state_dir` (or its transaction `id`) is a directory.
fn dirExists(a: std.mem.Allocator, state_dir: []const u8, id: ?[]const u8) bool {
    const p = (if (id) |x| std.fmt.allocPrintSentinel(a, "{s}/tx/{s}", .{ state_dir, x }, 0) else a.dupeSentinel(u8, state_dir, 0)) catch return true;
    const fd = sys.open(p, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return sys.last_errno != 2; // ENOENT
    sys.close(fd);
    return true;
}

/// A `try`'s transaction (it has try.jsonl).
fn isTry(a: std.mem.Allocator, txdir: []const u8) bool {
    return own.exists(std.fmt.allocPrint(a, "{s}/try.jsonl", .{txdir}) catch return false);
}

/// A transaction's meta.json, with three answers (own.zig).
fn metaOf(a: std.mem.Allocator, state_dir: []const u8, id: []const u8) own.Answer(Value) {
    const p = std.fmt.allocPrint(a, "{s}/tx/{s}/meta.json", .{ state_dir, id }) catch return .{ .err = "out of memory" };
    return switch (own.read(a, p, 64 << 20)) {
        .absent => .absent,
        .err => |e| .{ .err = e },
        .there => |b| blk: {
            const v = @import("../view/jsonread.zig").parse(a, b) catch break :blk .{ .err = "damaged" };
            break :blk if (v.isObject()) .{ .there = v } else .{ .err = "damaged" };
        },
    };
}

/// Where nothing is decided from its absence.
fn readMeta(a: std.mem.Allocator, state_dir: []const u8, id: []const u8) ?Value {
    return metaOf(a, state_dir, id).orNull();
}

/// The pid of a session (not a rollback) that runs, 0 when its meta.json
/// cannot be read and its cgroup has processes; null: none.
fn openSession(a: std.mem.Allocator, state_dir: []const u8, x: []const u8) ?i64 {
    return switch (metaOf(a, state_dir, x)) {
        .there => |mm| if (std.mem.eql(u8, Value.str(mm.get("kind")) orelse "", "rollback")) null else runningPid(mm),
        .absent => null,
        .err => if (leftovers.populated(a, x) orelse false) 0 else null,
    };
}

/// A file of the session that is rolled back, or of its own rollback,
/// that cannot be read: no plan can be made without it.
const Bad = struct { path: []const u8, why: []const u8 };

/// The files a plan is made from that are there and cannot be read:
/// meta.json; of a session its end_state, end_snapshots and snapshots; of
/// its rollback the log and from.jsonl. (The session's log is read by the
/// caller, once.)
fn badOwn(a: std.mem.Allocator, state_dir: []const u8, id: []const u8, its_rollback: bool) ?Bad {
    const dir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ state_dir, id }) catch return .{ .path = id, .why = "out of memory" };
    var names: std.ArrayList([]const u8) = .empty;
    const oom = Bad{ .path = dir, .why = "out of memory" };
    switch (metaOf(a, state_dir, id)) {
        .there => {},
        .absent => return .{ .path = std.fmt.allocPrint(a, "{s}/meta.json", .{dir}) catch dir, .why = "it is gone" },
        .err => |e| return .{ .path = std.fmt.allocPrint(a, "{s}/meta.json", .{dir}) catch dir, .why = e },
    }
    if (its_rollback) {
        names.appendSlice(a, &.{ "events.jsonl", from_mod.NAME }) catch return oom;
    } else {
        // Not `end_state`: the script needs it as much. EndJudge reads it:
        // by hand the run stops, unattended it goes on without it.
        names.appendSlice(a, &.{@import("../try/watch.zig").END_SNAPSHOTS}) catch return oom;
        for ([_][]const u8{ "", "net/" }) |sub| {
            const dz = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, sub }, 0) catch return oom;
            const fd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch {
                if (sys.last_errno == sys.ENOENT) continue;
                return .{ .path = dz, .why = own.errnoText(a) };
            };
            defer sys.close(fd);
            var buf: [4096]u8 align(8) = undefined;
            var it = sys.DirIter{ .buf = &buf, .fd = fd };
            while (it.next() catch return .{ .path = dz, .why = own.errnoText(a) }) |e| {
                if (!std.mem.endsWith(u8, e.name, ".txt") or std.mem.startsWith(u8, e.name, "rollback")) continue;
                names.append(a, std.fmt.allocPrint(a, "{s}{s}", .{ sub, e.name }) catch return oom) catch return oom;
            }
        }
    }
    for (names.items) |n| {
        const pth = std.fmt.allocPrint(a, "{s}/{s}", .{ dir, n }) catch return oom;
        switch (own.readThrough(a, pth)) {
            .there, .absent => {},
            .err => |e| return .{ .path = pth, .why = e },
        }
    }
    return null;
}

/// Files of other transactions that cannot be read. They never stop an
/// unattended rollback: an object whose state one of them would have
/// explained differs from what the session left, which is a conflict
/// (D17); the files are named. By hand they stop it.
const Unread = struct {
    list: std.ArrayList(Bad) = .empty,

    fn add(u: *Unread, a: std.mem.Allocator, path: []const u8, why: []const u8) void {
        for (u.list.items) |b| if (std.mem.eql(u8, b.path, path)) return;
        u.list.append(a, .{ .path = path, .why = why }) catch {};
        if (own.unattended) out(std.fmt.allocPrint(a, "  {s} cannot be read ({s}): another transaction's; what it would say about an object is not known (one that is not as the session left it is a conflict)\n", .{ path, why }) catch "");
    }

    fn refusal(u: *const Unread, state_dir: []const u8) ?u8 {
        if (own.unattended or u.list.items.len == 0) return null;
        const b = u.list.items[0];
        return refuse("cannot read {s} ({s}): a later transaction's; whether it changed the same files is not known. Repair it, or move its directory out of {s}/tx; nothing was changed", .{ b.path, b.why, state_dir });
    }
};

/// A file of this session, or of its own rollback, cannot be read
/// (`b`; unattended: not within own.RETRY_MS). By hand it stops.
/// Unattended the session's rollback.sh, which holds the plan and needs
/// none of these files, goes on, as when the binary is missing; the early
/// boot part leaves that to the late one. No script: a person is needed.
fn lost(gpa: std.mem.Allocator, a: std.mem.Allocator, o: Opts, envp: [*:null]const ?[*:0]const u8, id: []const u8, b: Bad) u8 {
    if (!own.unattended or o.dry_run or o.script) return refuse("cannot read {s} ({s}); nothing was changed", .{ b.path, b.why });
    const short = control.shortId(id);
    if (o.boot == .early) {
        out(std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: cannot read {s} ({s}); left to {s}\n", .{ short, b.path, b.why, LATE_UNIT }) catch "");
        return EXIT_ERROR;
    }
    const mine: ?sys.fd_t = if (o.lock_fd != null) null else switch (tryLock(a, o.state_dir)) {
        .held => |fd| fd,
        .busy => return retryLater(a, o, envp, id, "another rollback is running on this host"),
        .failed => |lockp| return refuse("cannot open {s}", .{lockp}),
    };
    defer if (mine) |fd| sys.close(fd);
    const person = struct {
        fn f(al: std.mem.Allocator, ev: [*:null]const ?[*:0]const u8, sh: []const u8, bad: Bad) u8 {
            const l = std.fmt.allocPrint(al, "hostgraph: rollback of {s}: cannot read {s} ({s}), and it has no rollback.sh: a person is needed", .{ sh, bad.path, bad.why }) catch "hostgraph: a person is needed";
            out(std.fmt.allocPrint(al, "{s}\n", .{l}) catch "");
            announce(al, ev, l, true);
            return EXIT_USAGE;
        }
    }.f;
    const of_session = std.fmt.allocPrint(a, "{s}/tx/{s}/rollback.sh", .{ o.state_dir, id }) catch return EXIT_ERROR;
    const rid = pending.of(a, id).orNull() orelse blk: {
        // Its script is the session's, written at its end when all of it
        // could be read; a rollback that stopped (its marker removed) goes on.
        if (!own.exists(of_session)) return person(a, envp, short, b);
        const ur = o.unattended orelse .boot;
        if (unfinishedOf(a, o.state_dir, id)) |r| {
            const sd = if (tryDir(a, o.state_dir, r)) |c| c else o.state_dir;
            if (writeMarker(a, r, id, sd, .skip_conflicts, of_session, null, ur)) |_| break :blk r else |_| {}
        }
        break :blk beginPending(gpa, a, o.state_dir, id, ur, of_session) catch |e|
            return refuse("cannot read {s} ({s}), and a rollback by rollback.sh cannot be started ({s}, errno {d}); nothing was changed", .{ b.path, b.why, @errorName(e), sys.last_errno });
    };
    const mk = pending.read(a, rid).orNull() orelse return person(a, envp, short, b);
    if (mk.rollback_sh.len == 0 or !own.exists(mk.rollback_sh)) return person(a, envp, short, b);
    o.ran.?.rid.set(rid);
    const line = std.fmt.allocPrint(a, "hostgraph: rollback of {s}: cannot read {s} ({s}): {s} goes on with it", .{ short, b.path, b.why, mk.rollback_sh }) catch "hostgraph: rollback.sh goes on";
    out(std.fmt.allocPrint(a, "{s}\n", .{line}) catch "");
    announce(a, envp, line, false);
    // The script takes the lock itself, and waits for it.
    const lk = mine orelse o.lock_fd.?;
    sys.flock(lk, sys.LOCK_UN) catch {};
    defer sys.flock(lk, sys.LOCK_EX) catch {};
    const sh = a.dupeSentinel(u8, mk.rollback_sh, 0) catch return EXIT_ERROR;
    const mp = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ PENDING_DIR, rid }, 0) catch return EXIT_ERROR;
    const argv = [_:null]?[*:0]const u8{ "/bin/sh", sh.ptr, "--pending", mp.ptr, if (o.boot == .late) "--at-boot" else null };
    const env = [_:null]?[*:0]const u8{"PATH=/usr/sbin:/usr/bin:/sbin:/bin"};
    const code = sys.runWait(&argv, &env) catch 127;
    return switch (code) {
        EXIT_OK, EXIT_CONFLICTS, EXIT_INCOMPLETE => code,
        // It asks for the reboot of the boot split, its mark written.
        6 => {
            if (o.boot_out) |bo| {
                bo.wants = true;
                bo.requested = true;
            }
            return EXIT_REBOOT;
        },
        else => EXIT_USAGE,
    };
}

fn tryDir(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8) ?[]const u8 {
    const rm = readMeta(a, state_dir, rid) orelse return null;
    return Value.str(rm.get("state_dir"));
}

/// The newest rollback of `id` (all of it) that did not finish.
fn unfinishedOf(a: std.mem.Allocator, state_dir: []const u8, id: []const u8) ?[]const u8 {
    const priors = priorRollbacks(a, state_dir, view.txids(a, state_dir) catch return null, id, true);
    const u = newestUnfinished(priors) orelse return null;
    return if (u.target == 0) u.id else null;
}

pub fn main(gpa: std.mem.Allocator, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    const o = parse(args) orelse {
        sys.stderrPrint("usage:\n{s}", .{usage_rollback});
        return EXIT_USAGE;
    };
    if (o.relative_state_dir) return refuse(relative_state_dir_msg, .{o.state_dir});
    const code = runOne(gpa, o, envp);
    if (requested_here) finishRequested(gpa, o.state_dir, requested_tx, code);
    return code;
}

/// This process took a `try`'s decision as `requested` (a person's
/// rollback before the deadline, Q2): it ends it as the watcher would.
var requested_here = false;
var requested_tx: []const u8 = "";
var requested_buf: [128]u8 = undefined;

/// Who asked: the login account (the person behind sudo), else the
/// effective user.
fn personBy(a: std.mem.Allocator) []const u8 {
    var lb: [32]u8 = undefined;
    const uid = userinfo.parseLoginUid(sys.readFile("/proc/self/loginuid", &lb) catch "") orelse sys.geteuid();
    var name: []const u8 = "?";
    if (a.alloc(u8, 1 << 20)) |pw| {
        if (sys.readFile("/etc/passwd", pw)) |b| name = userinfo.nameForUid(b, uid) orelse "?" else |_| {}
    } else |_| {}
    return std.fmt.allocPrint(a, "hostgraph rollback ({s}, uid {d})", .{ name, uid }) catch "hostgraph rollback";
}

/// A person's rollback of a `try` (decision `requested`) ended: as the
/// watcher after its rollback (exit 0, 3, 4: `rolled_back`, the marker
/// and, with the last one, the backstop's timer gone). Any other end
/// leaves the marker: the watcher finishes it once this process is gone.
fn finishRequested(gpa: std.mem.Allocator, state_dir: []const u8, id: []const u8, code: u8) void {
    if (code != EXIT_OK and code != EXIT_CONFLICTS and code != EXIT_INCOMPLETE) {
        sys.stderrPrint("hostgraph: the rollback of {s} did not finish (exit {d}): its watcher finishes it\n", .{ control.shortId(id), code });
        return;
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ state_dir, id }) catch return;
    const tryrec = @import("../try/record.zig");
    const f = tryrec.Fields.init(a);
    f.w.fieldInt("exit_code", code) catch {};
    f.w.fieldStr("by", "hostgraph rollback") catch {};
    if (newestRollbackOf(a, state_dir, id)) |rid| f.w.fieldStr("rollback", rid) catch {};
    _ = tryrec.appendUnless(a, txdir, .rolled_back, f, true, &.{.rolled_back}) catch {};
    const tryarm = @import("../try/arm.zig");
    _ = tryarm.remove(a, tryarm.ARMED_DIR, id) catch {};
    const left = tryarm.list(a, tryarm.ARMED_DIR) catch return;
    if (left.len == 0) {
        var ob: [256]u8 = undefined;
        _ = @import("../net/tools.zig").run(a, "systemctl", &.{ "stop", "--no-block", @import("../try/units.zig").TIMER }, &ob, false) catch {};
    }
}

/// The newest rollback transaction of `id` (by its txid's order).
fn newestRollbackOf(a: std.mem.Allocator, state_dir: []const u8, id: []const u8) ?[]const u8 {
    const ids = view.txids(a, state_dir) catch return null;
    var best: ?[]const u8 = null;
    for (ids) |t| {
        const m = readMeta(a, state_dir, t) orelse continue;
        if (!std.mem.eql(u8, Value.str(m.get("rolls_back")) orelse "", id)) continue;
        if (best == null or std.mem.order(u8, t, best.?) == .gt) best = t;
    }
    return best;
}

/// An earlier run of a rollback of TX that did not finish.
const Unfinished = struct {
    id: []const u8,
    meta: Value,
};

/// An earlier rollback of the transaction. Rollbacks to checkpoints
/// chain (docs/phases/phase-2.md step 7): each goes further back than the
/// one before, from the state it left.
const Prior = struct {
    id: []const u8,
    meta: Value,
    /// Its checkpoint's seq; 0: the session's start (a full rollback).
    target: u64,
    state: State,

    /// script_*: finished by `rollback.sh --pending` (its `completed`
    /// record), which appends nothing to the rollback's log.
    const State = enum { finished, incomplete, script_finished, script_incomplete, unfinished, alive };

    fn byScript(pr: Prior) bool {
        return pr.state == .script_finished or pr.state == .script_incomplete;
    }

    /// "fully" or `to checkpoint 2 "label"`.
    fn what(pr: Prior, a: std.mem.Allocator) []const u8 {
        const c = checkpointIn(pr.meta) orelse return "fully";
        return script.checkpointText(a, c) catch "to a checkpoint";
    }

    /// " --to 2" (or "") for a command line that resumes it.
    fn toArg(pr: Prior, a: std.mem.Allocator) []const u8 {
        const c = checkpointIn(pr.meta) orelse return "";
        return std.fmt.allocPrint(a, " --to {d}", .{c.n}) catch "";
    }
};

/// A rollback's meta.json `to_checkpoint`, null for a full rollback.
fn checkpointIn(rm: Value) ?model.Checkpoint {
    const tc = rm.get("to_checkpoint") orelse return null;
    if (!tc.isObject()) return null;
    const n = Value.int(tc.get("n")) orelse return null;
    const seq = Value.int(tc.get("seq")) orelse return null;
    if (n < 1 or seq < 0) return null;
    return .{ .n = @intCast(n), .label = Value.str(tc.get("label")) orelse "", .seq = @intCast(seq), .step = 0 };
}

/// The rollbacks of `id`, oldest first.
fn priorRollbacks(a: std.mem.Allocator, state_dir: []const u8, ids: []const []const u8, id: []const u8, locked: bool) []Prior {
    var out_l: std.ArrayList(Prior) = .empty;
    var i = ids.len; // newest first
    while (i > 0) {
        i -= 1;
        const rid = ids[i];
        if (std.mem.order(u8, rid, id) != .gt) continue;
        const rm = readMeta(a, state_dir, rid) orelse continue;
        if (!std.mem.eql(u8, Value.str(rm.get("kind")) orelse "", "rollback")) continue;
        if (!std.mem.eql(u8, Value.str(rm.get("rolls_back")) orelse "", id)) continue;
        const st = Value.str(rm.get("status")) orelse "";
        var cb: [1024]u8 = undefined;
        const cst = view.completedStatus(state_dir, rid, &cb);
        const state: Prior.State = if (cst) |c|
            (if (std.mem.eql(u8, c, "finished")) .script_finished else .script_incomplete)
        else if (std.mem.eql(u8, st, "finished"))
            .finished
        else if (std.mem.eql(u8, st, "incomplete"))
            .incomplete
        else if (!locked and std.mem.eql(u8, st, "running") and runningPid(rm) != null)
            .alive
        else
            .unfinished; // a crash (running, no process), or interrupted
        const tgt: u64 = if (checkpointIn(rm)) |c| c.seq else 0;
        out_l.append(a, .{ .id = rid, .meta = rm, .target = tgt, .state = state }) catch {};
    }
    return out_l.items;
}

/// The newest rollback of the transaction, if it did not finish.
fn newestUnfinished(priors: []const Prior) ?Prior {
    if (priors.len == 0) return null;
    const last = priors[priors.len - 1];
    return if (last.state == .unfinished) last else null;
}

/// What a rollback to `target` starts from (docs/rollback.md -> Chains).
const Chain = struct {
    /// What the newest earlier rollback left in effect of the session's
    /// events, those before it included (from.zig, `from.jsonl`).
    from: ?[]const u8 = null,
    /// Rollbacks by a Hostgraph without `from.jsonl`: the checkpoint (seq)
    /// the newest went back to, and their logs, oldest first.
    until: ?u64 = null,
    later: []const []const u8 = &.{},
    later_ids: []const []const u8 = &.{},
    /// Earlier rollbacks to the same target with the same plan: earlier
    /// runs of this one.
    same: []const []const u8 = &.{},
    /// A line on the rollback it starts from, for the header.
    note: []const u8 = "",
};

/// What an earlier rollback left: its log (`final` events), or why a
/// rollback further back cannot know.
const Left = union(enum) { ok: []const u8, refused: []const u8 };

const ChainOr = union(enum) { ok: Chain, refused: []const u8 };

/// `src.from(a, pr)`: the text of `from.jsonl` of rollback `pr`, if it
/// has one; `src.reduce(a, pr, base)`: what `pr`, which started from
/// `base`, left in effect; `src.left(a, pr, until, later, ids)`: the state
/// `pr` left as a log with `final` events (ChainSource; tests pass a stub).
fn chainFor(a: std.mem.Allocator, src: anytype, priors_in: []const Prior, target: u64, id: []const u8) ChainOr {
    const short = control.shortId(id);
    var priors = priors_in;
    // The newest rollback that went further back than `target`.
    var past: ?Prior = null;
    for (priors) |pr| {
        const rs = control.shortId(pr.id);
        if (pr.state == .alive) return .{ .refused = std.fmt.allocPrint(a, "another rollback of {s} is running ({s})", .{ short, rs }) catch "another rollback is running" };
        if (pr.state == .unfinished and pr.target != target)
            return .{ .refused = std.fmt.allocPrint(a, "rollback {s} of {s} ({s}) did not finish: resume it first ('hostgraph recover', or 'hostgraph rollback {s}{s}')", .{ rs, short, pr.what(a), short, pr.toArg(a) }) catch "an earlier rollback did not finish" };
        if (pr.target < target) past = pr;
    }
    if (past) |pr|
        return .{ .refused = std.fmt.allocPrint(a, "{s} was already rolled back {s} (rollback {s}); going to a later checkpoint would redo changes, which rollback does not do", .{ short, pr.what(a), control.shortId(pr.id) }) catch "already rolled back further" };
    var resumed: ?Prior = null;
    if (newestUnfinished(priors)) |u| {
        if (planned(u.meta)) return startOf(a, src, priors, target);
        // It only stopped the session's processes: it has no plan yet.
        resumed = u;
        priors = priors[0 .. priors.len - 1];
    }
    if (priors.len == 0) return .{ .ok = .{ .same = if (resumed) |u| a.dupe([]const u8, &.{u.id}) catch &.{} else &.{} } };
    const last = priors[priors.len - 1];
    if (last.target == target and (last.state == .finished or last.state == .script_finished)) return startOf(a, src, priors, target);
    const began = switch (startOf(a, src, priors, last.target)) {
        .ok => |c| c,
        .refused => |why| return .{ .refused = why },
    };
    return src.reduce(a, last, began);
}

/// What the newest of `priors` (to `target`) started from.
fn startOf(a: std.mem.Allocator, src: anytype, priors: []const Prior, target: u64) ChainOr {
    const last = priors[priors.len - 1];
    const his = src.from(a, last);
    var c = Chain{ .from = his };
    var same: std.ArrayList([]const u8) = .empty;
    for (priors) |pr| if (pr.target == target) {
        const f = src.from(a, pr);
        if ((f == null) != (his == null)) continue;
        if (his) |x| if (!std.mem.eql(u8, x, f.?)) continue;
        same.append(a, pr.id) catch {};
    };
    c.same = same.items;
    if (his != null) return .{ .ok = c };
    // Older versions: the state each one left, from its log.
    var later: std.ArrayList([]const u8) = .empty;
    var later_ids: std.ArrayList([]const u8) = .empty;
    for (priors) |pr| {
        if (pr.target == target) continue;
        const evs = switch (src.left(a, pr, c.until, later.items, later_ids.items)) {
            .ok => |b| b,
            .refused => |why| return .{ .refused = why },
        };
        later.append(a, evs) catch {};
        later_ids.append(a, pr.id) catch {};
        c.until = pr.target;
    }
    c.later = later.items;
    c.later_ids = later_ids.items;
    return .{ .ok = c };
}

/// Where chainFor finds the state earlier rollbacks of a session left.
const ChainSource = struct {
    state_dir: []const u8,
    ids: []const []const u8,
    /// The session: its id, directory, meta.json and events.
    id: []const u8,
    txdir: []const u8,
    meta: []const u8,
    events: []const u8,
    unread: *Unread,

    fn left(s: *const ChainSource, a: std.mem.Allocator, pr: Prior, until: ?u64, later: []const []const u8, later_ids: []const []const u8) Left {
        if (pr.byScript()) return s.scriptLeft(a, pr, until, later, later_ids);
        const rs = control.shortId(pr.id);
        const evp = std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ s.state_dir, pr.id }) catch return .{ .refused = "out of memory" };
        const evs = view.mapLog(a, evp) catch
            return .{ .refused = std.fmt.allocPrint(a, "cannot read {s}: a rollback further back needs the state rollback {s} left", .{ evp, rs }) catch "cannot read an earlier rollback" };
        return .{ .ok = evs };
    }

    fn from(s: *const ChainSource, a: std.mem.Allocator, pr: Prior) ?[]const u8 {
        const p = std.fmt.allocPrint(a, "{s}/tx/{s}/" ++ from_mod.NAME, .{ s.state_dir, pr.id }) catch return null;
        return view.mapLog(a, p) catch null;
    }

    const Checked = struct { r: exec.Run, m: *model.Model };

    /// The plan of rollback `pr`, made again as it made it, checked
    /// against the host: which of its steps are done.
    fn again(s: *const ChainSource, a: std.mem.Allocator, pr: Prior, began: Chain) union(enum) { ok: *Checked, refused: []const u8 } {
        const cp = checkpointIn(pr.meta);
        const m = model.loadRange(a, s.meta, s.events, .{ .after = if (cp) |c| c.seq else null, .until = began.until, .later = began.later, .later_ids = began.later_ids, .from = began.from }) catch return .{ .refused = "the session's log cannot be replayed" };
        const p = planmod.plan(m, .{ .ext = debs.readExt(a, m.meta) }) catch return .{ .refused = "out of memory" };
        if (p.refused) |x| return .{ .refused = x };
        const c = a.create(Checked) catch return .{ .refused = "out of memory" };
        c.* = .{ .m = m, .r = exec.Run.init(a, m, p, s.txdir, .stop, maxHash(m)) catch return .{ .refused = "out of memory" } };
        var bb: [64]u8 = undefined;
        const boot = if (m.meta.get("host")) |h| Value.str(h.get("boot_id")) orelse "" else "";
        c.r.boot_changed = !std.mem.eql(u8, boot, bootId(&bb));
        loadEarlierRuns(a, &c.r, s.state_dir, if (began.same.len > 0) began.same else &.{pr.id});
        loadSuccessors(a, &c.r, s.state_dir, s.ids, s.id, s.unread);
        var ej = EndJudge{ .a = a, .gpa = a, .txdir = s.txdir, .meta = s.meta, .events = s.events, .r = &c.r, .record = false, .zone = &tz.Zone.utc, .judged_before = true, .alpha_times = pr.meta.get("dir_times") };
        ej.run() catch |e| return .{ .refused = std.fmt.allocPrint(a, "the session's end state: {s}", .{@errorName(e)}) catch "the session's end state" };
        _ = c.r.checkOnce() catch |e| return .{ .refused = std.fmt.allocPrint(a, "checking its plan failed: {s}", .{@errorName(e)}) catch "checking its plan failed" };
        return .{ .ok = c };
    }

    /// The state a rollback finished by `rollback.sh` left, as `final`
    /// events (exec.Run.endState).
    fn scriptFinals(s: *const ChainSource, a: std.mem.Allocator, pr: Prior, c: *Checked) Left {
        const end_ns = view.completedEndNs(s.state_dir, pr.id) orelse return .{ .refused = "its completed record has no end time" };
        // The coarser of the ticks that may have stamped the files: the
        // session's, the rollback's (its binary run) and this kernel's.
        var res = sys.coarseResolutionNs();
        if (exec.recordedResolution(c.m)) |x| res = @max(res, x);
        if (pr.meta.get("clock")) |k| if (Value.int(k.get("coarse_res_ns"))) |x| {
            res = @max(res, x);
        };
        return .{ .ok = c.r.endState(end_ns, exec.ctimeWindow(res)) catch |e| return .{ .refused = std.fmt.allocPrint(a, "reading its paths failed: {s}", .{@errorName(e)}) catch "reading its paths failed" } };
    }

    fn unknown(a: std.mem.Allocator, pr: Prior, what: []const u8) []const u8 {
        return std.fmt.allocPrint(a, "the state rollback {s} left cannot be rebuilt: {s}", .{ control.shortId(pr.id), what }) catch "the state an earlier rollback left cannot be rebuilt";
    }

    /// A rollback of an older version that `rollback.sh --pending`
    /// finished (its log has no `final` events).
    fn scriptLeft(s: *const ChainSource, a: std.mem.Allocator, pr: Prior, until: ?u64, later: []const []const u8, later_ids: []const []const u8) Left {
        const c = switch (s.again(a, pr, .{ .until = until, .later = later, .later_ids = later_ids })) {
            .ok => |c| c,
            .refused => |x| return .{ .refused = unknown(a, pr, x) },
        };
        return switch (s.scriptFinals(a, pr, c)) {
            .ok => |b| .{ .ok = b },
            .refused => |x| .{ .refused = unknown(a, pr, x) },
        };
    }

    fn reduce(s: *const ChainSource, a: std.mem.Allocator, pr: Prior, began: Chain) ChainOr {
        const c = switch (s.again(a, pr, began)) {
            .ok => |c| c,
            .refused => |x| return .{ .refused = unknown(a, pr, x) },
        };
        const finals = switch (if (pr.byScript()) s.scriptFinals(a, pr, c) else s.left(a, pr, null, &.{}, &.{})) {
            .ok => |b| b,
            .refused => |x| return .{ .refused = unknown(a, pr, x) },
        };
        const res = from_mod.reduce(a, &c.r, pr.target, pr.id, finals) catch |e| return .{ .refused = unknown(a, pr, @errorName(e)) };
        var note: std.ArrayList(u8) = .empty;
        if (res.undone > 0 or pr.byScript()) {
            note.print(a, "  from the state rollback {s} ({s}) left", .{ control.shortId(pr.id), pr.what(a) }) catch {};
            if (pr.byScript()) note.appendSlice(a, ", finished by rollback.sh") catch {};
            if (res.undone > 0) note.print(a, ": {d} of its steps {s} not done, part of this plan where they still are to do", .{ res.undone, if (res.undone == 1) "is" else "are" }) catch {};
            note.append(a, '\n') catch {};
        }
        return .{ .ok = .{ .from = res.text, .note = note.items } };
    }
};

/// The largest file a rollback of the session hashes (its max copy size).
fn maxHash(m: *const model.Model) u64 {
    return if (m.meta.get("supervisor")) |sv| @intCast(@max(0, Value.int(sv.get("max_copy_size")) orelse 256 << 20)) else 256 << 20;
}

/// The checkpoint `arg` names: its number (digits), else its label.
fn findCheckpoint(cps: []const model.Checkpoint, arg: []const u8) union(enum) { one: model.Checkpoint, none, many: usize } {
    const digits = arg.len > 0 and for (arg) |c| {
        if (c < '0' or c > '9') break false;
    } else true;
    if (digits) {
        const n = std.fmt.parseInt(u64, arg, 10) catch return .none;
        for (cps) |c| if (c.n == n) return .{ .one = c };
        return .none;
    }
    var hit: ?model.Checkpoint = null;
    var k: usize = 0;
    for (cps) |c| if (std.mem.eql(u8, c.label, arg)) {
        hit = c;
        k += 1;
    };
    if (k == 0) return .none;
    if (k > 1) return .{ .many = k };
    return .{ .one = hit.? };
}

fn runOne(gpa: std.mem.Allocator, o_in: Opts, envp: [*:null]const ?[*:0]const u8) u8 {
    // The run after a stop: its caller's end is its end.
    if (o_in.ran != null) return runPlan(gpa, o_in, envp);
    var ran = Ran{};
    defer if (ran.lock) |fd| sys.close(fd);
    var o = o_in;
    o.ran = &ran;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (o.unattended != null and !o.dry_run and !o.json and o.boot == .none) {
        if (saidLately(a, o.state_dir, o.tx.?) != null) holdOutput();
    }
    defer releaseOutput(a);
    const code = runPlan(gpa, o, envp);
    if (o.dry_run or o.script) return code;
    return settle(a, o, envp, &ran, code);
}

/// The one end of every run that may leave a pending marker (docs/
/// rollback.md -> A pending run that stops): a rollback that changed
/// nothing, and says so, leaves none, or the next boot would roll back
/// what nobody asked for again. The rollback's log decides, not the
/// return the run took. Unattended, nobody is there to run it again: the
/// marker stays, and a machine's error is retried (exit 5). At boot
/// `recover` decides (the same section's table).
fn settle(a: std.mem.Allocator, o: Opts, envp: [*:null]const ?[*:0]const u8, ran: *const Ran, code: u8) u8 {
    var o2 = o;
    o2.unattended = ran.unattended;
    const id = ran.id.get() orelse return code;
    const ended = code == EXIT_OK or code == EXIT_INCOMPLETE or code == EXIT_REBOOT;
    if (ran.rid.get()) |rid| {
        if (ended) if (readMeta(a, o.state_dir, rid)) |rm| if (planned(rm)) return code;
        // A run that refused early took no lock: with it, no other run
        // can be going on with this rollback.
        const lock: ?sys.fd_t = if (ran.lock != null or o.lock_fd != null) null else switch (tryLock(a, o.state_dir)) {
            .held => |fd| fd,
            else => return code,
        };
        defer if (lock) |fd| sys.close(fd);
        if (changedSomething(a, o.state_dir, rid)) return code;
        if (ran.stopped) |sup| (if (o.json) &errOut else &out)(std.fmt.allocPrint(a, "  the processes {s} {s} were stopped{s}; nothing else was changed (rollback {s} continues it)\n", .{
            if (sup) "left running by" else "still in the cgroup of", control.shortId(id), if (sup) " and the session ended" else "", control.shortId(rid),
        }) catch "");
        if (o.boot == .none and o2.unattended == null) removeMarker(a, rid);
    } else if (ended) return code;
    if (o.boot == .none and o2.unattended != null and code == EXIT_ERROR)
        return retryLater(a, o2, envp, id, std.fmt.allocPrint(a, "{s}; nothing was rolled back", .{ran.why.get() orelse "an error of the machine before its first change"}) catch "an error of the machine before its first change");
    return code;
}

/// Whether rollback `rid` has changed something, in any of its runs: its
/// log holds an action, or (`rollback.sh --pending` keeps no log) a run
/// marked a boot in which it changed a file. A log that cannot be read:
/// yes, it may have.
fn changedSomething(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8) bool {
    const wal = view.mapLog(a, std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ state_dir, rid }) catch return true) catch return true;
    if (endstate.holdsAction(a, wal)) return true;
    return own.exists(std.fmt.allocPrint(a, "{s}/tx/{s}/stepped", .{ state_dir, rid }) catch return true);
}

fn runPlan(gpa: std.mem.Allocator, o_in: Opts, envp: [*:null]const ?[*:0]const u8) u8 {
    var o = o_in;
    sys.state_dir = o.state_dir;
    defer o.ran.?.unattended = o.unattended;
    var arena = BigArena.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cb: [512]u8 = undefined;
    if (control.sessionOf(0, &cb)) |t| return refuse("inside session {s}: rollback must run outside any session", .{control.shortId(t)});

    if (o.unattended != null) own.unattended = true;
    const ids = while (true) break view.txids(a, o.state_dir) catch {
        if (own.again()) continue;
        const why = own.errnoText(a);
        return lost(gpa, a, o, envp, o.tx.?, .{ .path = std.fmt.allocPrint(a, "{s}/tx", .{o.state_dir}) catch return EXIT_ERROR, .why = why });
    };
    const id = switch (view.resolve(a, o.state_dir, ids, o.tx.?) catch return EXIT_ERROR) {
        .one => |x| x,
        .none, .unreadable => |why| return refuse("{s}", .{why}),
        .many => |xs| return refuse("{s} is ambiguous ({d} transactions match)", .{ o.tx.?, xs.len }),
    };
    o.ran.?.id.set(id);
    const txdir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ o.state_dir, id }) catch return EXIT_ERROR;
    // A `try`: the decision first (decision.zig), durable before any
    // action, before session end is told a rollback started (its .deb
    // downloads stop). The watcher has taken it (`expired`) before it runs this;
    // the backstop and the boot take it here. One that `confirm` took
    // first is followed: nothing is rolled back, and the marker that a
    // confirm killed after its decision left goes.
    // A person's rollback of a `try` still waiting (armed, undecided) is
    // the deadline's rollback started early (Q2): it takes the decision
    // (`requested`) through the same link as `confirm`, then runs as the
    // unattended rollback (D17) on the person's terminal. Lost to
    // `confirm`: nothing is rolled back. Once decided otherwise, it
    // continues that rollback (the watcher's "a person is needed").
    // While the marker is there (confirm finishing), a confirmed try is
    // kept: refused. Once it is gone, a confirmed session is rolled back
    // like any other.
    // A `try` still arming (meta.json `arming`, its supervisor alive):
    // its watcher is starting and nothing has run; a person waits.
    if (o.unattended == null and armingLive(a, txdir))
        return refuse("{s} is a try still arming (its watcher is starting; its command has not run): try again in a few seconds; nothing was changed", .{control.shortId(id)});
    if (o.unattended == null and !o.dry_run and !o.script and isTry(a, txdir)) {
        const tryarm = @import("../try/arm.zig");
        const armed = tryarm.load(a, id);
        if (armed == .err) return refuse("cannot read {s}/{s} ({s}): whether {s} waits for confirmation is not known; nothing was changed", .{ tryarm.ARMED_DIR, id, armed.err, control.shortId(id) });
        const had = decision.read(a, txdir);
        if (armed == .there) switch (had) {
            .err => |e| return refuse("{s} is a try that is decided, and {s}/" ++ decision.NAME ++ " cannot be read ({s}): its watcher goes by its record and its marker; nothing was changed", .{ control.shortId(id), txdir, e }),
            .there => |d| if (d.kind == .confirmed)
                return refuse("{s} was confirmed at {s} ({s}) first: it is kept; nothing was rolled back (once its confirmation has finished, 'hostgraph rollback {s}' rolls it back as any session)", .{ control.shortId(id), d.ts, d.by, control.shortId(id) }),
            .absent => {},
        };
        if (armed == .there and had == .absent) {
            // The decision is irrevocable: every refusal known before it
            // comes first. It is the deadline's rollback: whole, with its
            // policy (D17).
            if (o.to != null or o.mode_given or o.no_units)
                return refuse("{s} is a try waiting for confirmation: a rollback before its deadline is the deadline's, whole and with its policy; {s} is not accepted here (nothing was changed)", .{ control.shortId(id), if (o.to != null) "--to" else if (o.no_units) "--no-units" else "--force or --skip-conflicts" });
            const by = personBy(a);
            switch (decision.take(a, txdir, .requested, by) catch |e| return refuse("cannot write {s}/" ++ decision.NAME ++ " ({s}, errno {d}); nothing was rolled back", .{ txdir, @errorName(e), sys.last_errno })) {
                .won => |d| {
                    const tryrec = @import("../try/record.zig");
                    const f = tryrec.Fields.init(a);
                    f.w.fieldStr("by", by) catch {};
                    f.w.fieldInt("pid", d.pid) catch {};
                    _ = tryrec.append(a, txdir, .requested, f, true) catch {};
                    // Test only: the decision and its record durable, no
                    // pending marker yet (the boot picks it up).
                    if (o.test_crash) |c| if (c.point == .after_decision) c.now();
                    requested_here = true;
                    const nn = @min(id.len, requested_buf.len);
                    @memcpy(requested_buf[0..nn], id[0..nn]);
                    requested_tx = requested_buf[0..nn];
                    o.unattended = .requested;
                    o.mode = .skip_conflicts;
                    o.mode_given = true;
                    out(std.fmt.allocPrint(a, "hostgraph: {s} is a try waiting for confirmation: rolled back now, as at its deadline (access objects forced, the rest of the conflicts skipped)\n", .{control.shortId(id)}) catch "");
                },
                .lost => |d| if (d.kind == .confirmed)
                    return refuse("{s} was confirmed at {s} ({s}) first: it is kept; nothing was rolled back", .{ control.shortId(id), d.ts, d.by }),
            }
        }
    }
    if (o.unattended) |ur| if (isTry(a, txdir)) {
        const by = std.fmt.allocPrint(a, "rollback --unattended {s}", .{@tagName(ur)}) catch "rollback --unattended";
        // A dry run only reads it.
        const out_: decision.Outcome = if (o.dry_run)
            (if (decision.read(a, txdir).orNull()) |d| .{ .lost = d } else .{ .won = .{ .kind = .expired, .ts = "", .by = by } })
        else
            decision.take(a, txdir, .expired, by) catch |e| return if (e == error.DecisionUnknown) refuse("{s}/" ++ decision.NAME ++ " cannot be read, and {s} is not armed any more: nothing runs unattended", .{ txdir, control.shortId(id) }) else refuse("cannot write {s}/" ++ decision.NAME ++ " ({s}, errno {d}); nothing was rolled back", .{ txdir, @errorName(e), sys.last_errno });
        switch (out_) {
            .won => {},
            .lost => |d| if (d.kind == .confirmed) {
                if (!o.dry_run) _ = @import("../try/arming.zig").followConfirmed(a, id, txdir, d, "rollback --unattended");
                out(std.fmt.allocPrint(a, "hostgraph: {s} was confirmed at {s} ({s}); nothing to roll back\n", .{ id, d.ts, d.by }) catch "");
                return EXIT_OK;
            } else {
                // A person's request: the record says so (meta.json's
                // reason), the policy is the same.
                if (d.kind == .requested) o.unattended = .requested;
                if (d.kind == .check_failed) o.unattended = .check_failed;
                // Expired and already rolled back (the watcher and the
                // backstop both ran it): nothing more.
                const rec = @import("../try/record.zig");
                const recs = rec.load(a, txdir).orNull() orelse &.{};
                if (rec.last(recs, .rolled_back)) |r| {
                    out(std.fmt.allocPrint(a, "hostgraph: {s} was decided at {s} ({s}) and rolled back ({s}); nothing more to do\n", .{ id, d.ts, @tagName(d.kind), Value.str(r.get("ts")) orelse "?" }) catch "");
                    return EXIT_OK;
                }
            },
        }
    };
    if (!o.script and !o.dry_run) endSessionEnd(a, txdir);
    // A page of the log that the disk does not give back: tried again.
    if (own.unattended) view.map_exit = EXIT_RETRY;
    // What the plan is made from (docs/notes.md -> Hostgraph's own files).
    while (badOwn(a, o.state_dir, id, false)) |b| if (!own.again()) return lost(gpa, a, o, envp, id, b);
    const meta_bytes = view.readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}) catch return EXIT_ERROR, 64 << 20) catch
        return refuse("cannot read {s}/meta.json", .{txdir});
    const evp = std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}) catch return EXIT_ERROR;
    const ev_bytes = while (true) break view.mapLog(a, evp) catch {
        if (own.again()) continue;
        return lost(gpa, a, o, envp, id, .{ .path = evp, .why = own.errnoText(a) });
    };
    // A rollback that rollback.sh finished (`completed`): the script keeps
    // no log, so its own changes are in no event a plan could reverse.
    {
        var ccb: [1024]u8 = undefined;
        if (readMeta(a, o.state_dir, id)) |m0| if (std.mem.eql(u8, Value.str(m0.get("kind")) orelse "", "rollback") and view.completedStatus(o.state_dir, id, &ccb) != null)
            return refuse("{s} is a rollback finished by rollback.sh, which keeps no log: it cannot be rolled back (what the script changed is in no event)", .{control.shortId(id)});
    }
    if (o.script) {
        // The hidden ssh test options, as given: the script's access
        // steps (ACCSTEPS) follow them (tests only).
        if (o.test_ssh_units) |x| pathclass.test_ssh = parseTestSsh(x);
        if (o.test_sshd_config) |x| pathclass.test_sshd_config = x;
        const meta0 = readMeta(a, o.state_dir, id) orelse return refuse("{s}/meta.json is damaged", .{txdir});
        // An unfinished rollback's rollback.sh is the one that finishes it
        // (its marker names it): never replaced by one that undoes it.
        if (std.mem.eql(u8, Value.str(meta0.get("kind")) orelse "", "rollback")) {
            const st = Value.str(meta0.get("status")) orelse "";
            if (!std.mem.eql(u8, st, "finished") and !std.mem.eql(u8, st, "incomplete"))
                return refuse("{s} is a rollback that has not finished: its rollback.sh is the one that finishes it ('hostgraph recover' does too)", .{control.shortId(id)});
        }
        if (runningPid(meta0)) |pid| return refuse("{s} is still running (pid {d}); end it first", .{ id, pid });
        if (keepingPid(a, txdir)) |pid| return refuse("{s} is still keeping .debs at its end (pid {d}); run --script when it has ended", .{ id, pid });
        const path = writeScript(gpa, o.state_dir, id) catch |e| {
            sys.stderrPrint("hostgraph: cannot write {s}/rollback.sh: {s}\n", .{ txdir, @errorName(e) });
            return EXIT_ERROR;
        };
        out(std.fmt.allocPrint(a, "wrote {s}\n  run it as root: sh {s} [--dry-run] [--skip-conflicts | --force] [--to N|LABEL]\n", .{ path, path }) catch "");
        return EXIT_OK;
    }

    // Where to go back to: a checkpoint (`--to`), the one an unfinished
    // rollback was going to (`recover`), else the session's start.
    const cps = model.checkpoints(a, ev_bytes) catch return EXIT_ERROR;
    // Later transactions: this session's own rollbacks must be readable,
    // the others' files are named.
    var unread = Unread{};
    for (ids) |rid| {
        if (std.mem.order(u8, rid, id) != .gt) continue;
        const its = while (true) switch (metaOf(a, o.state_dir, rid)) {
            .there => |rm| break std.mem.eql(u8, Value.str(rm.get("rolls_back")) orelse "", id),
            .absent => break false,
            .err => |e| {
                const mp = std.fmt.allocPrint(a, "{s}/tx/{s}/meta.json", .{ o.state_dir, rid }) catch return EXIT_ERROR;
                // Whose it is, by its pending marker.
                const mk = pending.read(a, rid).orNull();
                if (mk != null and std.mem.eql(u8, mk.?.rolls_back, id)) {
                    if (own.again()) continue;
                    return lost(gpa, a, o, envp, id, .{ .path = mp, .why = e });
                }
                unread.add(a, mp, e);
                break false;
            },
        };
        if (its) while (badOwn(a, o.state_dir, rid, true)) |b| if (!own.again()) return lost(gpa, a, o, envp, id, b);
    }
    if (unread.refusal(o.state_dir)) |code| return code;
    const priors = priorRollbacks(a, o.state_dir, ids, id, o.lock_fd != null);
    // A resumed unattended rollback stays unattended (D17), decided before
    // anything else: a session still running is ended only unattended. A
    // person who names a mode (`--force` after needs_person) runs it as a
    // person's rollback.
    if (newestUnfinished(priors)) |u| if (o.unattended == null and !o.mode_given) if (u.meta.get("unattended")) |ua| {
        if (unattended.Reason.parse(Value.str(ua.get("reason")) orelse "")) |ur| {
            o.unattended = ur;
            o.mode = .skip_conflicts;
            o.mode_given = true;
        }
    };
    // Hidden ssh test options: as the rollback started (resume), else as
    // given; in force for the whole process.
    if (newestUnfinished(priors)) |u| if (u.meta.get("test")) |t| {
        if (o.test_ssh_units == null) o.test_ssh_units = Value.str(t.get("ssh_units"));
        if (o.test_sshd_config == null) o.test_sshd_config = Value.str(t.get("sshd_config"));
        if (o.test_early_slow_ms == 0) o.test_early_slow_ms = @intCast(@max(0, Value.int(t.get("early_slow_ms")) orelse 0));
        if (o.test_early_hang == 0) o.test_early_hang = @intCast(@max(0, Value.int(t.get("early_hang")) orelse 0));
        if (o.test_boot_crash == null) o.test_boot_crash = Value.str(t.get("boot_crash"));
        if (Value.boolean(t.get("passphrase"))) o.test_passphrase = true;
        if (o.test_ext_err == null) o.test_ext_err = Value.str(t.get("ext_err"));
    };
    if (o.test_ssh_units) |x| pathclass.test_ssh = parseTestSsh(x);
    if (o.test_sshd_config) |x| pathclass.test_sshd_config = x;
    var cp: ?model.Checkpoint = null;
    if (o.to) |arg| {
        cp = switch (findCheckpoint(cps, arg)) {
            .one => |c| c,
            .none => {
                var have: std.ArrayList(u8) = .empty;
                for (cps) |c| have.print(a, "{s}{d}", .{ if (have.items.len > 0) ", " else "", c.n }) catch {};
                if (have.items.len == 0) return refuse("{s} has no checkpoints", .{control.shortId(id)});
                return refuse("{s} has no checkpoint {s}{s} (checkpoints: {s})", .{ control.shortId(id), if (std.fmt.parseInt(u64, arg, 10)) |_| "" else |_| "labelled ", arg, have.items });
            },
            .many => |k| return refuse("{d} checkpoints of {s} are labelled '{s}': give its number", .{ k, control.shortId(id), arg }),
        };
    } else if (o.resume_only) {
        const u = newestUnfinished(priors) orelse return EXIT_NOTHING_PENDING;
        cp = checkpointIn(u.meta);
    }
    const src = ChainSource{ .state_dir = o.state_dir, .ids = ids, .id = id, .txdir = txdir, .meta = meta_bytes, .events = ev_bytes, .unread = &unread };
    const chain = switch (chainFor(a, &src, priors, if (cp) |c| c.seq else 0, id)) {
        .ok => |c| c,
        .refused => |why| return if (std.mem.indexOf(u8, why, "another rollback") != null) retryLater(a, o, envp, id, why) else refuse("{s}", .{why}),
    };

    const m = model.loadRange(gpa, meta_bytes, ev_bytes, .{ .after = if (cp) |c| c.seq else null, .until = chain.until, .later = chain.later, .later_ids = chain.later_ids, .from = chain.from }) catch |e| return switch (e) {
        error.BadFrom => refuse("the rollback's " ++ from_mod.NAME ++ " is damaged", .{}),
        error.NoRollbackData => refuse("{s} was recorded by a Hostgraph without rollback data (before phase 2); it cannot be rolled back", .{id}),
        error.UnknownRollbackData => refuse("{s} has rollback data of a newer Hostgraph; use that version to roll it back", .{id}),
        error.BadMeta => refuse("{s}/meta.json is damaged", .{txdir}),
        error.OutOfMemory => EXIT_ERROR,
    };
    defer m.deinit();
    // A complete line that does not parse: what it said is lost. (A
    // rollback's log may hold one: a crash cut it, the next run went on.)
    if (m.bad_lines > 0 and !std.mem.eql(u8, Value.str(m.meta.get("kind")) orelse "", "rollback"))
        return lost(gpa, a, o, envp, id, .{ .path = evp, .why = std.fmt.allocPrint(a, "damaged: {d} line{s}", .{ m.bad_lines, plural(m.bad_lines) }) catch "damaged" });
    // A session whose root has exited but whose cgroup still holds
    // processes (step 3): they are stopped first, then the plan is made
    // from the finished log (stopThenResume). Its root still running: refused.
    var lo: ?Leftover = null;
    if (runningPid(m.meta)) |pid| {
        // Unattended (expiry, a failed check): the whole session is ended,
        // SIGHUP to its root first (step 3).
        lo = leftoversOf(a, m, id, pid) orelse (if (o.unattended != null) wholeSession(a, m, id, pid) else null) orelse
            return refuse("{s} is still running (pid {d}); end it first", .{ id, pid });
    } else if (txmod.Tx.openStatus(Value.str(m.meta.get("status")) orelse "")) {
        // Crashed (its supervisor died) with processes still in its cgroup:
        // stopped first too, then planned (no supervisor ends the log).
        lo = leftoversOf(a, m, id, null);
    }
    if (!m.has_final and lo == null) crashedRiskNotes(a, m, txdir);

    const p = planmod.plan(m, .{ .ext = debs.readExt(a, m.meta) }) catch return EXIT_ERROR;
    if (p.refused) |why| {
        if (o.json) {
            emitJson(a, m, p, null, id, null, 0, null, &.{}, null, null, null, null, EXIT_USAGE);
        } else sys.stderrPrint("hostgraph: rollback of {s} refused: {s}\n", .{ id, why });
        return EXIT_USAGE;
    }
    var r = exec.Run.init(a, m, p, txdir, o.mode, maxHash(m)) catch |e| {
        if (e == error.Unreadable) sys.stderrPrint("hostgraph: cannot read /proc/self/mountinfo (errno {d}); nothing was changed\n", .{sys.last_errno});
        return EXIT_ERROR;
    };
    r.zone = view.loadZone(a, envp);
    // Packages: what changed (from the saved status files), the paths of
    // the changed packages (one unit with the database), and the .debs.
    var pk = pkgend.analyze(a, m, txdir) catch null;
    // A rollback after another one: the database is back, but a package
    // file that no rollback can put back is still not, and is said again.
    if (pk == null and m.from != null and pkgrb.items(a, txdir, m.meta, &.{}).len > 0) pk = .{ .before = null, .changes = &.{}, .need = &.{} };
    if (pk) |x| if (x.changes) |ch| {
        const at = pkgrb.stepPaths(a, p) catch return EXIT_ERROR;
        r.pkg_paths = pkgrb.ownedPaths(a, m, txdir, ch, &at);
    };
    const pk_items: []pkgrb.Item = if (pk) |x| pkgrb.items(a, txdir, m.meta, x.need) else &.{};
    // Units: the session's start and end snapshots against the live state.
    // The units the newest finished rollback left, whatever its target.
    var prev_dir: ?[]const u8 = null;
    for (priors) |pr| switch (pr.state) {
        .finished, .incomplete => prev_dir = std.fmt.allocPrint(a, "{s}/tx/{s}", .{ o.state_dir, pr.id }) catch null,
        else => {},
    };
    var up = unitsrb.prepare(a, m, p, txdir, .{
        .no_units = o.no_units,
        .at_boot = o.boot != .none,
        .prev_dir = prev_dir,
    });
    unitsrb.leftLinks(&up);
    r.boot_changed = !up.same_boot;
    // (At boot the links go after the file steps: docs/rollback.md -> Limits.)
    if (!o.no_units and o.boot == .none) for (up.plan.disable) |x| for (x.had) |l| r.leaving.put(a, l.path, {}) catch return EXIT_ERROR;
    r.crash = o.test_crash;
    if (o.boot != .none) if (o.test_ext_err) |x| {
        r.test_ext_err = if (std.mem.eql(u8, x, "eio")) .eio else if (std.mem.eql(u8, x, "enospc")) .enospc else .none;
    };
    if (o.resume_only) {
        // `recover`, also at boot (console): show that it is working.
        r.progress_s = 5;
        r.progress_label = std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: ", .{control.shortId(id)}) catch "";
    }
    loadEarlierRuns(a, &r, o.state_dir, chain.same);
    loadSuccessors(a, &r, o.state_dir, ids, id, &unread);
    if (unread.refusal(o.state_dir)) |code| return code;
    var unfinished: ?Unfinished = null;
    // It has planned and acted, or may have: else it only stopped the
    // session's processes, or was killed before its first change.
    // `rollback.sh --pending` may have gone on with it: it keeps no log,
    // only the `stepped` mark.
    var started = false;
    if (newestUnfinished(priors)) |u| {
        unfinished = .{ .id = u.id, .meta = u.meta };
        o.ran.?.rid.set(u.id);
        started = planned(u.meta) or changedSomething(a, o.state_dir, u.id);
    }
    if (o.resume_only and unfinished == null) return EXIT_NOTHING_PENDING;
    r.access = o.unattended != null;
    if (o.unattended != null) up.o.stop_limit_ms = 30_000;
    if (o.unattended != null) up.o.unattended = true;
    // Network: the session's snapshots against the live state (the
    // interrupted run's own actions are not conflicts).
    const earlier_ev: []const u8 = if (unfinished) |u|
        view.mapLog(a, std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ o.state_dir, u.id }) catch "") catch ""
    else
        "";
    // Unattended: every network object the session changed is an access
    // object (D17), forced.
    const stop_failed = lo != null and (o.stop_tried or started);
    const running = lo != null and !stop_failed;
    var without: ?[]const u8 = null;
    if (unfinished) |u| {
        // A resumed rollback keeps the conflict choice it started with,
        // unless this run names one.
        if (!o.mode_given) if (std.meta.stringToEnum(exec.Mode, Value.str(u.meta.get("conflicts")) orelse "")) |md| {
            o.mode = md;
        };
        r.mode = o.mode;
        // Only a run that acted has changed what this one would judge (its
        // mark comes before its first action; `rollback.sh` always goes by
        // the file).
        if (u.meta.get("end_state")) |x| if (Value.str(x.get("unread"))) |w| {
            if (endstate.holdsAction(a, earlier_ev) or switch (txFile(a, o.state_dir, u.id, "stepped")) {
                .there => |b| !std.mem.eql(u8, (bootsplit.parseMark(b) orelse bootsplit.BootMark{ .boot = "" }).by, "rollback.sh"),
                .absent => false,
                .err => true,
            }) without = w;
        };
        if (!m.has_final and without == null) {
            const f = endstate.read(a, txdir) catch endstate.File{ .e = .{ .case = .last_event, .rt_ns = 1, .bt_ns = 0, .boot = "" } }; // said below
            if (f.e == null) {
                if (noRecordWhy(a, o, id, u, earlier_ev)) |why| return refuse("{s}", .{why});
                started = false;
            }
        }
    }
    var np = netrb.prepare(a, m, txdir, ev_bytes, if (o.unattended != null) .force else o.mode, earlier_ev, if (unfinished) |u| std.fmt.allocPrint(a, "{s}/tx/{s}", .{ o.state_dir, u.id }) catch null else null, o.boot != .none, running);
    // Kernel parameters: what the range wrote, and changes outside it.
    var sp = sysctlrb.prepare(a, m, txdir, running);

    // The state dir's lock before anything is judged and recorded (a run
    // deferred for another rollback announces nothing), until the marker
    // is settled.
    if (!o.dry_run and o.lock_fd == null) switch (tryLock(a, o.state_dir)) {
        .held => |fd| {
            o.ran.?.lock = fd;
            o.lock_fd = fd;
        },
        .busy => return retryLater(a, o, envp, id, "another rollback is running on this host"),
        .failed => |lockp| return refuse("cannot open {s}", .{lockp}),
    };

    // What the session left, and what somebody changed since: the
    // session's file, completed by this run before it refuses, stops or
    // changes anything. Before the stop (step 3) only what the stop cannot
    // change is judged; the conflicts of the rest are provisional, judged
    // again after it. The stop could not end them: what they may still
    // change is a conflict, and the rollback goes on without it.
    var ej = EndJudge{
        .a = a,
        .gpa = gpa,
        .txdir = txdir,
        .meta = meta_bytes,
        .events = ev_bytes,
        .r = &r,
        .lo = lo,
        .stop_failed = stop_failed,
        .judged_before = for (priors) |pr| {
            if (planned(pr.meta)) break true;
        } else false,
        .record = !o.dry_run,
        .zone = r.zone,
        .alpha_times = if (started) unfinished.?.meta.get("dir_times") else null,
        .without = without,
        .unattended = own.unattended or o.unattended != null,
    };
    // The early part's deadline counts here too, and unattended a file
    // that cannot be read is tried again before it is a conflict.
    r.deadline_ns = o.deadline_ns;
    r.test_judge_left = o.test_early_judged;
    // (At boot a rollback a person started has no reason of `unattended`.)
    if (ej.unattended) r.host.retry_ms = RETRY_MS;
    var seen = @import("../rollback/hashpool.zig").Seen{};
    r.host.seen = &seen;
    ej.run() catch |e| {
        if (e == error.Deadline) return earlyOutOfTime(a, o, id, std.fmt.allocPrint(a, "while it judged what the session left ({d} of {d} objects done)", .{ ej.objects, ej.of }) catch "while it judged what the session left");
        const what: []const u8 = switch (e) {
            error.Malformed => "read (malformed)",
            error.Unreadable => "read",
            error.OutOfMemory => "judged (out of memory)",
            else => "written",
        };
        o.ran.?.why.set(std.fmt.allocPrint(a, "{s}/" ++ endstate.NAME ++ " cannot be {s} (errno {d})", .{ txdir, what, sys.last_errno }) catch "");
        const errno = sys.last_errno;
        const next = if (e != error.Unreadable and e != error.Malformed) "" else if (unfinished) |u| (if (u.meta.get("unattended") != null)
            std.fmt.allocPrint(a, "; 'hostgraph rollback {s}' without a mode goes on without the file", .{control.shortId(id)}) catch ""
        else if (changedSomething(a, o.state_dir, u.id) and pending.read(a, u.id) != .absent) "; the next boot goes on, without the file if it still cannot be read" else "") else "";
        sys.stderrPrint("hostgraph: {s}/" ++ endstate.NAME ++ " cannot be {s} (errno {d}): what the session left, which every step is judged by; this run changed nothing{s}\n", .{ txdir, what, errno, next });
        return EXIT_ERROR;
    };
    if (r.end_unread) |why| {
        if (o.boot == .early) {
            out(std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: {s}; left to {s}\n", .{ control.shortId(id), why, LATE_UNIT }) catch "");
            return EXIT_ERROR;
        }
        (if (o.json) &errOut else &out)(std.fmt.allocPrint(a, "  {s}: {s}; directory times are kept; nothing is written to it\n", .{
            why, if (r.end_unknown) "what the session left is not known (an object that is not its original is a conflict)" else "judged by the session's final events",
        }) catch "");
    }
    if (ej.stop_failed) lo = null;
    // Unattended, dpkg or apt running outside the session: the package
    // part is left (D17), not a refusal.
    if (o.unattended != null and (pk != null or touchesDpkgDb(p))) r.pkg_busy = dpkgBusy(a, id);
    r.finished = loggedSteps(a, p.steps.len, earlier_ev, if (o.boot == .none) .finished else .finished_boot) catch &.{};
    r.wrote = loggedSteps(a, p.steps.len, earlier_ev, .wrote) catch &.{};
    seen.fill = false;
    const file_conflicts = r.check() catch |e| {
        if (e == error.Deadline) return earlyOutOfTime(a, o, id, "while it compared the plan with the host");
        sys.stderrPrint("hostgraph: checking the plan failed: {s}\n", .{@errorName(e)});
        return EXIT_ERROR;
    };
    // Only for that check: every step looks at its file itself.
    r.host.seen = null;
    seen.deinit();
    if (file_conflicts > 0) nameLaterTransactions(a, &r, o.state_dir, ids, id, &unread);
    if (unread.refusal(o.state_dir)) |code| return code;
    // A kernel parameter changed after the session is a conflict too
    // (forceable).
    // (forced, it is something to do).
    const net_forced = o.unattended != null or o.mode == .force;
    const sp_conf = if (o.unattended != null) sysctlrb.conflictsExceptNet(&sp) else if (o.mode == .force) 0 else sp.conflicts;
    const net_conf = if (net_forced) 0 else np.conflicts();
    const sc_conf = sp_conf + net_conf;
    // What this run writes of the two kinds, forced conflicts included:
    // the one count of what is to do (rollback.sh: _m_todo).
    const writes = sp.ready() + (sp.conflicts - sp_conf) + np.todo() + (np.conflicts() - net_conf);
    const conflicts = file_conflicts + sc_conf;
    var todo: usize = 0;
    for (r.status) |s| if (s.tag == .todo or s.tag == .forced) {
        todo += 1;
    };
    // A resumed rollback is finished even when nothing is left to do.
    // So are unit actions without any file step (`systemctl enable x`).
    const units_todo = unitsrb.pending(&up);
    const sysctl_todo = writes > 0 or sp.todo() > 0;
    // --skip-conflicts and --force run whatever they can, of any kind (a
    // network object outside a conflict's table): only conflicts that
    // stay, and nothing else, is a stop.
    const other_todo = units_todo or writes > 0;
    // An earlier run to the same point left steps out, and nothing is left
    // to do now: this run finishes it, on record (a rollback further back
    // waits for that, chainFor).
    const finishes = conflicts == 0 and priors.len > 0 and switch (priors[priors.len - 1].state) {
        .incomplete, .script_incomplete => true,
        else => false,
    } and
        priors[priors.len - 1].target == (if (cp) |c| c.seq else 0);
    const nothing = lo == null and todo == 0 and unfinished == null and !finishes and (if (conflicts > 0)
        o.mode == .stop or !other_todo
    else
        !units_todo and !sysctl_todo and pkgrb.notSaved(a, pk_items, p, m.range.after != null).len == 0);
    // With leftovers (step 3) conflicts are judged twice. Before the stop
    // (now), provisionally: one that no process still running can have
    // caused stops the rollback with nothing stopped; one that such a
    // process may have caused (`provisional`: it changed the object or
    // holds it open for writing) is judged again after the stop, from the
    // finished log. Unattended, a package database conflict does not stop
    // it: the package steps are skipped, access files forced (D17).
    // Provisional ones do not stop it.
    const prov = r.provisional;
    const pkg_stop = if (r.pkg_conflict) |j| o.unattended == null and !r.status[j].provisional else false;
    const stop_now = (o.mode == .stop and conflicts > prov) or pkg_stop;
    if (o.dry_run or nothing or stop_now) {
        const code: u8 = if (conflicts > prov) EXIT_CONFLICTS else if (!o.dry_run and leaves(&r, &up, &sp, &np)) EXIT_INCOMPLETE else EXIT_OK;
        if (o.json) {
            emitJson(a, m, p, r.status, id, null, conflicts, null, &.{}, null, unitsJson(a, &up), sysctlJson(a, &sp), netJson(a, &np), code);
            return code;
        }
        var txt: std.ArrayList(u8) = .empty;
        header(&txt, a, m, p, id, r.zone, o.dry_run, sp.plan.actions.len + np.plan.actions.len) catch return EXIT_ERROR;
        if (lo) |l| stopText(&txt, a, l, true);
        txt.appendSlice(a, chain.note) catch {};
        packagesHeader(&txt, a, m, p, pk, pk_items);
        if (o.dry_run) unitsrb.preview(&up, p, r.status, loggedSteps(a, p.steps.len, earlier_ev, .acted) catch &.{});
        unitsrb.planText(&up, &txt, false);
        sysctlrb.planText(&sp, &txt);
        netrb.planText(&np, &txt);
        if (o.dry_run or o.verbose) {
            planmod.body(&txt, a, m, p, r.status, r.zone) catch return EXIT_ERROR;
            if (o.dry_run) txt.appendSlice(a, planmod.limits_text) catch {};
        } else planmod.problems(&txt, a, m, p, r.status, r.zone) catch return EXIT_ERROR;
        const done = p.steps.len - todo - file_conflicts;
        var forceable: usize = sc_conf;
        for (r.status) |st| if (st.tag == .conflict and !st.unforceable) {
            forceable += 1;
        };
        const can = if (conflicts == 0) "" else if (forceable == conflicts)
            (if (conflicts == 1) ", it can be forced" else ", all can be forced")
        else if (forceable == 0)
            (if (conflicts == 1) ", it cannot be forced" else ", none can be forced")
        else
            std.fmt.allocPrint(a, ", {d} can be forced", .{forceable}) catch "";
        if (conflicts > 0 and !o.dry_run) {
            const stopped_first = if (unfinished) |u| !started and !planned(u.meta) and lo == null else false;
            if (unfinished) |u| if (started)
                txt.print(a, "the interrupted rollback {s} did part of it; ", .{control.shortId(u.id)}) catch {};
            if (stopped_first) if (unfinished) |u|
                txt.print(a, "the processes the session left running were stopped (rollback {s}); ", .{control.shortId(u.id)}) catch {};
            txt.print(a, "stopped before changing anything{s}: {d} conflict{s}{s}.\n", .{ if (stopped_first) " else" else "", conflicts, plural(conflicts), can }) catch {};
            if (lo != null)
                txt.appendSlice(a, "  nothing was stopped: a conflict above is at a path no process the session left running changed or holds open for writing\n") catch {};
            if (r.pkg_conflict) |j| {
                txt.print(a, "  the package database changed after the session ({s}): roll that change back first; no mode splits packages from files\n", .{p.steps[j].path}) catch {};
            } else {
                txt.appendSlice(a, "  --skip-conflicts runs every step that does not depend on a conflict") catch {};
                if (forceable > 0) txt.print(a, "; --force also overwrites {s}", .{if (forceable == 1) "the one that can be forced" else "those that can be forced"}) catch {};
                txt.append(a, '\n') catch {};
            }
        } else if (todo == 0 and !sysctl_todo and !o.dry_run) {
            txt.print(a, "nothing to do: {s}\n", .{if (code == EXIT_INCOMPLETE) "what is named above is left as it is" else if (done == p.steps.len) "every step is already done" else "no step can run"}) catch {};
        } else {
            txt.print(a, "dry run: {d} to do, {d} already done, {d} conflict{s}{s}; nothing changed\n", .{ todo + (sp.todo() - sp_conf) + np.todo() + (if (net_forced) np.conflicts() else 0), done + sp.plan.actions.len - sp.todo(), conflicts, plural(conflicts), can }) catch {};
            if (r.provisional > 0) txt.print(a, "  {d} of the conflicts may be the doing of a process the session left running: judged again after the stop\n", .{r.provisional}) catch {};
        }
        out(txt.items);
        return code;
    }
    if (lo) |l| {
        // What would refuse the run after the stop refuses now, before
        // anything is stopped: another session of the chain running, dpkg
        // or apt running.
        var others: std.ArrayList(u8) = .empty;
        for (ids) |x| {
            if (std.mem.eql(u8, x, id)) continue;
            if (openSession(a, o.state_dir, x)) |pid| others.print(a, "\n  {s} (pid {d})", .{ x, pid }) catch {};
        }
        if (others.items.len > 0 and o.unattended == null) return refuse("sessions are running; end them before a rollback (nothing was stopped):{s}", .{others.items});
        if ((pk != null or touchesDpkgDb(p)) and o.unattended == null) switch (pkgrb.lock()) {
            .ok => |lk| {
                var l2 = lk;
                l2.deinit();
            },
            // Held by the session itself (a dpkg it runs, ended by the
            // stop): the run after the stop takes the lock.
            .held => |h| if (!(h.pid > 0 and control.inSession(h.pid, id))) return if (h.pid > 0)
                refuse("dpkg or apt is running (pid {d} holds {s}); roll back when it is done (nothing was stopped)", .{ h.pid, h.path })
            else
                refuse("dpkg or apt is running ({s} is locked); roll back when it is done (nothing was stopped)", .{h.path}),
            .failed => |path| return refuse("cannot open {s} (errno {d})", .{ path, sys.last_errno }),
        };
        // An earlier run of this rollback that only stopped (or was
        // killed before stopping): continued, never a second one.
        // (One that has started stopped them before: `lo` is null then.)
        announceStart(a, envp, &o, id);
        return stopThenResume(gpa, a, o, envp, m, p, id, txdir, l, unfinished);
    }
    announceStart(a, envp, &o, id);
    return execute(gpa, a, o, envp, m, p, &r, id, unfinished, without, started, chain, pk, pk_items, &up, &sp, &np);
}

/// Unattended: the first line, once, before anything is changed.
fn announceStart(a: std.mem.Allocator, envp: [*:null]const ?[*:0]const u8, o: *Opts, id: []const u8) void {
    const ur = o.unattended orelse return;
    // The late part continues what the early part announced.
    if (o.announced or o.dry_run or o.boot == .late) return;
    o.announced = true;
    const line = unattended.firstLine(a, ur, control.shortId(id)) catch return;
    if (o.json) errOut(std.fmt.allocPrint(a, "{s}\n", .{line}) catch "") else out(std.fmt.allocPrint(a, "{s}\n", .{line}) catch "");
    announce(a, envp, line, true);
}

/// What a session left running (step 3): its supervisor, alive, waits for
/// these processes after the root exited.
/// A forced account file (D17) and the accounts or groups whose lines
/// it overwrote.
const AccountReport = struct {
    path: []const u8,
    names: []const []const u8,
    /// What was there could not be read: no names, and no copy of it.
    unread: bool = false,
};

/// The forced account files of a checked plan: what each overwrites,
/// by name only.
fn accountReports(a: std.mem.Allocator, p: planmod.Plan, r: *exec.Run) []const AccountReport {
    var outl: std.ArrayList(AccountReport) = .empty;
    for (p.steps, 0..) |s, i| {
        if (r.status[i].tag != .forced or !pathclass.isAccount(s.path)) continue;
        const orig = r.originalContent(i, 16 << 20) orelse continue;
        const buf = a.alloc(u8, 16 << 20) catch continue;
        defer a.free(buf);
        const pz = a.dupeSentinel(u8, s.path, 0) catch continue;
        // The names are parts of it.
        const got = sys.readFile(pz, buf) catch if (sys.last_errno == sys.ENOENT) "" else {
            outl.append(a, .{ .path = s.path, .names = &.{}, .unread = true }) catch {};
            continue;
        };
        const now = a.dupe(u8, got) catch continue;
        const names = unattended.accountNames(a, orig, now) catch continue;
        outl.append(a, .{ .path = s.path, .names = names }) catch {};
    }
    return outl.items;
}

fn accountsText(txt: *std.ArrayList(u8), a: std.mem.Allocator, xs: []const AccountReport) void {
    for (xs) |x| {
        txt.print(a, "  forced back {s}: ", .{x.path}) catch {};
        if (x.unread) {
            txt.appendSlice(a, "what was there cannot be read: which accounts differed is not known, and no copy of it is kept\n") catch {};
            continue;
        }
        if (x.names.len == 0) {
            txt.appendSlice(a, "no account's line differs\n") catch {};
            continue;
        }
        txt.print(a, "the line{s} of ", .{if (x.names.len == 1) "" else "s"}) catch {};
        for (x.names, 0..) |n, k| txt.print(a, "{s}{s}", .{ if (k == 0) "" else ", ", n }) catch {};
        txt.appendSlice(a, " differed (what was there is saved in the rollback's undo/)\n") catch {};
    }
}

const Leftover = struct {
    /// The supervisor; 0 when it crashed.
    sup: i32,
    /// Unattended, the root still running: it gets SIGHUP first (the
    /// whole session is ended, step 3); else 0.
    root: i32 = 0,
    procs: []const leftovers.Proc,
    /// The step each process belongs to (its last event), if known.
    steps: []const ?u32,
};

/// The session's leftovers: with a live supervisor (`sup`), if its root
/// has exited (`leftover_pids` in its meta.json), else null (the root
/// runs); with a crashed one (`sup` null), what is still in its cgroup,
/// null if nothing.
fn leftoversOf(a: std.mem.Allocator, m: *model.Model, id: []const u8, sup: ?i64) ?Leftover {
    if (sup != null and m.meta.get("leftover_pids") == null) return null;
    const procs = leftovers.list(a, id);
    if (sup == null and procs.len == 0) return null;
    const steps = a.alloc(?u32, procs.len) catch return null;
    for (procs, steps) |pr, *st| {
        st.* = null;
        for (m.events) |e| if (Value.int(e.raw.get("pid")) == pr.pid) {
            st.* = e.step;
        };
    }
    return .{ .sup = if (sup) |x| @intCast(x) else 0, .procs = procs, .steps = steps };
}

/// Unattended, the session still running (its root too): everything in
/// its cgroup, the root first.
fn wholeSession(a: std.mem.Allocator, m: *model.Model, id: []const u8, sup: i64) ?Leftover {
    const sv = m.meta.get("supervisor") orelse return null;
    const root = Value.int(sv.get("root_pid")) orelse return null;
    if (root <= 0) return null;
    const procs = leftovers.list(a, id);
    const steps = a.alloc(?u32, procs.len) catch return null;
    for (procs, steps) |pr, *st| {
        st.* = null;
        for (m.events) |e| if (Value.int(e.raw.get("pid")) == pr.pid) {
            st.* = e.step;
        };
    }
    return .{ .sup = @intCast(sup), .root = @intCast(root), .procs = procs, .steps = steps };
}

fn stopText(txt: *std.ArrayList(u8), a: std.mem.Allocator, l: Leftover, dry: bool) void {
    if (l.root != 0) {
        txt.print(a, "  the session is still running; it {s} ended first (SIGHUP to its root, pid {d}; then SIGTERM to the {d} process{s} in its cgroup, cgroup.kill after 10 s):\n", .{
            if (dry) "would be" else "is", l.root, l.procs.len, if (l.procs.len == 1) "" else "es",
        }) catch {};
        for (l.procs) |pr| txt.print(a, "    stop pid {d} `{s}`{s}\n", .{ pr.pid, pr.comm, if (pr.pid == l.root) " (its root)" else "" }) catch {};
        return;
    }
    txt.print(a, "  {s}; {d} process{s} {s} {s} stopped first (SIGTERM, cgroup.kill after 10 s):\n", .{
        if (l.sup == 0) "the session's supervisor died" else "the session's command has exited",
        l.procs.len,                                                  if (l.procs.len == 1) "" else "es",
        if (l.sup == 0) "still in its cgroup" else "it left running", if (dry) "would be" else "are",
    }) catch {};
    for (l.procs, l.steps) |pr, st| {
        txt.print(a, "    stop pid {d} `{s}`", .{ pr.pid, pr.comm }) catch {};
        if (st) |n| txt.print(a, " (left running by step {d})", .{n}) catch {};
        txt.append(a, '\n') catch {};
    }
    if (dry) txt.appendSlice(a, "  the plan below is from the log as it is now; it is made again, and its conflicts judged again, from the finished log after the stop\n") catch {};
}

/// Stop what the session left running, logged in a rollback transaction
/// of its own before any signal (with its pending marker), wait until the
/// supervisor has ended the session, then run the rollback again from the
/// finished log as a resume of that transaction (docs/phases/phase-3.md
/// step 3).
fn stopThenResume(gpa: std.mem.Allocator, a: std.mem.Allocator, o: Opts, envp: [*:null]const ?[*:0]const u8, m: *model.Model, p: planmod.Plan, id: []const u8, txdir: []const u8, l: Leftover, again: ?Unfinished) u8 {
    // --json: stdout is the JSON document of the run after the stop.
    const say = if (o.json) &errOut else &out;
    if (installUnit(a)) |msg| say(std.fmt.allocPrint(a, "{s}\n", .{msg}) catch "");
    for ([_]u32{ sys.SIGHUP, sys.SIGINT, sys.SIGQUIT, sys.SIGTSTP, sys.SIGTTIN, sys.SIGTTOU, sys.SIGPIPE }) |sg| sys.setSignal(sg, sys.SIG_IGN) catch {};

    var rtx = txmod.Tx{};
    var log_bytes: []const u8 = "";
    if (again) |u| {
        log_bytes = rtx.open(a, o.state_dir, u.id) catch return unwritten(a, o, envp, id, "cannot reopen rollback {s} (errno {d})", .{ u.id, sys.last_errno });
    } else rtx.create(o.state_dir) catch return unwritten(a, o, envp, id, "cannot create a transaction in {s}/tx (errno {d})", .{ o.state_dir, sys.last_errno });
    o.ran.?.rid.set(rtx.id);
    var uts: sys.Utsname = undefined;
    sys.uname(&uts);
    var bb: [64]u8 = undefined;
    const boot = std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &bb) catch "", "\n");
    var mw = MetaW{
        .a = a,
        .rtx = &rtx,
        .rolls_back = id,
        .mode = o.mode,
        .state_dir = o.state_dir,
        .start = sys.clockRealtime(),
        .hostname = a.dupe(u8, cstr(&uts.nodename)) catch "",
        .kernel = a.dupe(u8, cstr(&uts.release)) catch "",
        .boot_id = a.dupe(u8, boot) catch "",
        .os = session.readOsName(a.alloc(u8, 256) catch &.{}),
        .state_canon = canonicalStateDir(a, &rtx) orelse o.state_dir,
        .to = script.checkpointOf(m),
        .planned = false,
    };
    if (again) |u| {
        mw.start_str = Value.str(u.meta.get("start"));
        if (u.meta.get("unattended")) |ua| mw.unattended_at = Value.str(ua.get("at"));
    }
    // A resume (recover) must stay unattended: a session still running is
    // ended only then, and access objects are forced only then.
    mw.unattended = o.unattended;
    mw.write();

    // The stop, durable before any signal.
    const cg = leftovers.cgPath(a, id) catch return EXIT_ERROR;
    var argv: std.ArrayList([]const u8) = .empty;
    argv.append(a, "stop") catch return EXIT_ERROR;
    if (l.root != 0) {
        argv.append(a, "--root") catch return EXIT_ERROR;
        argv.append(a, std.fmt.allocPrint(a, "{d}", .{l.root}) catch return EXIT_ERROR) catch return EXIT_ERROR;
    }
    for (l.procs) |pr| argv.append(a, std.fmt.allocPrint(a, "{d}", .{pr.pid}) catch return EXIT_ERROR) catch return EXIT_ERROR;
    var stats = stats_mod.Stats{};
    var w = writer_mod.Writer{ .fd = rtx.eventsfd, .gpa = gpa, .stats = &stats };
    defer w.buf.deinit(gpa);
    // Reopened: its log goes on after its last event.
    var lines = std.mem.splitScalar(u8, log_bytes, '\n');
    while (lines.next()) |ln| {
        const v = @import("../view/jsonread.zig").parse(a, ln) catch continue;
        if (Value.int(v.get("seq"))) |sq| w.next_seq = @as(u64, @intCast(sq)) + 1;
    }
    var e = event.Event{ .seq = 0, .ts_sec = 0, .ts_nsec = 0, .step = 0, .pid = sys.getpid(), .chain = &.{}, .op = .exec, .path = cg };
    e.argv = argv.items;
    _ = w.append(e, true) catch {
        mw.status = "interrupted";
        mw.exit_code = EXIT_ERROR;
        mw.write();
        return unwritten(a, o, envp, id, "cannot write {s}/events.jsonl (errno {d}); nothing was stopped", .{ rtx.dir, sys.last_errno });
    };
    // Its own rollback.sh, before the marker names it. With the supervisor
    // alive the log is not finished and there is no plan yet: written
    // after the session's end (execute); until then the marker names a
    // script that is not there, and a boot without the binary says so.
    if (l.sup == 0) writeOwnScript(gpa, a, rtx.dirfd, m, p, id) catch
        sys.stderrPrint("hostgraph: cannot write {s}/rollback.sh (errno {d}); without the binary, this rollback cannot be resumed\n", .{ rtx.dir, sys.last_errno });
    const sh_path = ownScriptPath(a, mw.state_canon, rtx.id) catch return EXIT_ERROR;
    writeMarker(a, rtx.id, id, mw.state_canon, o.mode, sh_path, mw.to, o.unattended) catch {
        mw.status = "interrupted";
        mw.exit_code = EXIT_ERROR;
        mw.write();
        return unwritten(a, o, envp, id, "cannot write the pending marker in {s} (errno {d}); nothing was stopped", .{ PENDING_DIR, sys.last_errno });
    };
    // Why the session ends, for its supervisor (its control socket admits
    // only processes in the session's cgroup).
    if (l.sup != 0) writeStopped(a, txdir, rtx.id, if (l.root != 0) "session" else "leftovers");
    if (o.test_crash) |c| if (c.point == .before_stop) c.now();

    var txt: std.ArrayList(u8) = .empty;
    txt.print(a, "rollback {s} of {s}:\n", .{ control.shortId(rtx.id), control.shortId(id) }) catch {};
    stopText(&txt, a, l, false);
    say(txt.items);
    o.ran.?.stopped = l.sup != 0;
    // The root first, as a hangup would end it (its shell hangs up its jobs).
    if (l.root != 0) _ = leftovers.hangupRoot(id, l.root, 5_000);
    const res = leftovers.stop(a, id, 10_000);
    say(std.fmt.allocPrint(a, "  {d} sent SIGTERM{s}{s}\n", .{
        res.termed,
        if (res.killed) "; the rest killed after 10 s (cgroup.kill)" else "",
        if (!res.empty) "; processes are still in the cgroup" else "",
    }) catch "");
    // The session's end E (sessend.zig, case 2): the cgroup emptied by
    // this stop, durable before anything else, the supervisor's kill
    // included. Not emptied: no case 2; E is case 3 or 4, and what the
    // processes still there hold open is judged as theirs (conflicts,
    // `running`).
    if (res.empty) {
        // Any instant from here to the first change is one after which no
        // process of the session can write. The ctime window past the
        // last one's exit: what it wrote on SIGTERM is before E.
        sys.sleepMs(@intCast(@divFloor(exec.ctimeWindow(sys.coarseResolutionNs()), 1_000_000) + 1));
        var el: std.ArrayList(u8) = .empty;
        if (endstate.lineE(&el, a, endNow(a, .stopped))) |_| {
            if (endstate.append(a, txdir, el.items, &.{})) |f| {
                mw.session_end = f.e;
            } else |err| sys.stderrPrint("hostgraph: cannot write {s}/" ++ endstate.NAME ++ " ({s}, errno {d})\n", .{ txdir, @errorName(err), sys.last_errno });
        } else |_| {}
        mw.write();
        // Its supervisor gone: this stop established E, so it takes the
        // end snapshots at E (a watcher's, taken while these processes
        // ran, again), before anything acts.
        if (l.sup == 0) _ = @import("../try/watch.zig").takeEndSnapshotsOf(a, txdir, "rollback", false, .{ .rollback = rtx.id, .after = "stop" });
    } else say("  the cgroup did not empty: the session's end is not this stop (its last event, or the end of its boot); what the processes still there may change is left as it is\n");
    // Unattended (a deadline, a failed check, the boot): bounded. The
    // supervisor gets SESSION_END_MS to finish the record (`finished`:
    // its `final` events are durable; what comes after, the .debs and
    // rollback.sh, does not hold the rollback up); then it is killed and
    // the session is rolled back as a crashed one (identities, no `final`).
    if (o.unattended != null and l.sup != 0) if (sys.pidfdOpen(l.sup)) |pfd| {
        defer sys.close(pfd);
        if (!waitFinished(a, txdir, pfd, SESSION_END_MS)) {
            sys.pidfdSendSignal(pfd, sys.SIGKILL) catch {};
            var fds = [_]sys.pollfd{.{ .fd = pfd, .events = sys.POLLIN, .revents = 0 }};
            const gone = (sys.poll(&fds, KILL_WAIT_MS) catch 0) > 0;
            if (!gone) {
                // SIGKILL not taken (uninterruptible sleep: a hung disk):
                // outside the bound, retried like a deferral.
                mw.status = "interrupted";
                mw.exit_code = EXIT_ERROR;
                mw.end = sys.clockRealtime();
                mw.write();
                return retryLater(a, o, envp, id, std.fmt.allocPrint(a, "the supervisor (pid {d}) of session {s} did not exit {d} s after SIGKILL (it did not finish its end within {d} s); nothing was rolled back", .{ l.sup, control.shortId(id), KILL_WAIT_MS / 1000, SESSION_END_MS / 1000 }) catch "the supervisor did not exit after SIGKILL");
            }
            say(std.fmt.allocPrint(a, "  the supervisor (pid {d}) did not finish session {s}'s end within {d} s: killed; rolled back without its end state, judged by its end (this stop)\n", .{
                l.sup, control.shortId(id), SESSION_END_MS / 1000,
            }) catch "");
            mw.supervisor_killed = true;
            mw.write();
            // Its end snapshots, which it could not take, by the rollback
            // that killed it (the watcher is in this rollback): after the
            // stop (the cgroup empty) and the kill, at E.
            if (res.empty) _ = @import("../try/watch.zig").takeEndSnapshotsOf(a, txdir, "rollback", false, .{ .rollback = rtx.id, .after = "kill" });
        }
    } else |_| {};
    if (o.unattended == null and l.sup != 0 and !leftovers.waitExit(l.sup, 120_000)) {
        mw.status = "interrupted";
        mw.exit_code = EXIT_ERROR;
        mw.end = sys.clockRealtime();
        mw.write();
        return retryLater(a, o, envp, id, std.fmt.allocPrint(a, "the supervisor (pid {d}) did not end session {s} within 120 s after its processes were stopped; nothing was rolled back", .{ l.sup, control.shortId(id) }) catch "the supervisor did not end the session");
    }
    if (o.test_crash) |c| if (c.point == .after_stop) c.now();

    var o2 = o;
    o2.stop_tried = true;
    const code = runOne(gpa, o2, envp);
    // That run refused before acting (conflicts, dpkg running, ...): this
    // rollback ends with the stop (its marker: settle); `hostgraph
    // rollback` again resumes it.
    if (readMeta(a, o.state_dir, rtx.id)) |rm| if (!planned(rm)) {
        mw.status = "interrupted";
        mw.exit_code = code;
        mw.end = sys.clockRealtime();
        mw.write();
    };
    return code;
}

/// Whether a rollback transaction has planned (false: it has only stopped
/// what its session left running, step 3).
fn planned(rm: Value) bool {
    const v = rm.get("planned") orelse return true;
    return !(v == .bool and !v.bool);
}

/// `<session txdir>/stopped`: the rollback that stops the session's
/// leftovers, read by the supervisor at the end (`end_reason`).
/// `<session txdir>/stopped`: the rollback's txid, then what it stops
/// (`leftovers`: what the exited root left; `session`: the whole running
/// session, unattended), for the supervisor's `end_reason`.
fn writeStopped(a: std.mem.Allocator, txdir: []const u8, rid: []const u8, what: []const u8) void {
    const dz = a.dupeSentinel(u8, txdir, 0) catch return;
    const dfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(dfd);
    const fd = sys.openat(dfd, "stopped", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return;
    {
        defer sys.close(fd);
        sys.writeAll(fd, rid) catch {};
        sys.writeAll(fd, "\n") catch {};
        sys.writeAll(fd, what) catch {};
        sys.writeAll(fd, "\n") catch {};
        sys.fsync(fd) catch {};
    }
    sys.fsync(dfd) catch {};
}

fn netJson(a: std.mem.Allocator, np: *const netrb.Prep) ?[]const u8 {
    if (!np.any()) return null;
    var jb: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &jb, .gpa = a };
    netrb.writeJson(np, &w) catch return null;
    return jb.items;
}

fn sysctlJson(a: std.mem.Allocator, sp: *const sysctlrb.Prep) ?[]const u8 {
    if (!sp.any()) return null;
    var jb: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &jb, .gpa = a };
    sysctlrb.writeJson(sp, &w) catch return null;
    return jb.items;
}

fn unitsJson(a: std.mem.Allocator, up: *const unitsrb.Prep) ?[]const u8 {
    var jb: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &jb, .gpa = a };
    unitsrb.writeJson(up, &w) catch return null;
    return jb.items;
}

/// "before the session", or "at checkpoint 1" (`--to`).
fn base(a: std.mem.Allocator, m: *const model.Model) []const u8 {
    const c = script.checkpointOf(m) orelse return "before the session";
    return std.fmt.allocPrint(a, "at checkpoint {d}", .{c.n}) catch "at the checkpoint";
}

fn touchesDpkgDb(p: planmod.Plan) bool {
    for (p.steps) |s| {
        if (pathclass.classify(s.path) == .dpkg_db) return true;
        if (s.from) |f| if (pathclass.classify(f) == .dpkg_db) return true;
    }
    return false;
}

/// After the file steps of a package rollback: name the package files
/// not put back (with the repair), check the database against the saved one, name
/// app-data writes and processes using replaced files. Appends the report
/// to `txt`, the JSON to `mw.packages`. False: not as before the session.
fn packagesAfter(a: std.mem.Allocator, txt: *std.ArrayList(u8), mw: *MetaW, m: *model.Model, p: planmod.Plan, r: *exec.Run, x: txpkg.Result, its: []const pkgrb.Item, mism: []const exec.Run.Mismatch) bool {
    var ok = true;
    // A conflict on the package database (only an unattended rollback
    // gets here with one, D17): the package steps were skipped, the
    // database is not checked against the saved one;
    // access files the packages cover were forced back anyway.
    var forced_access: std.ArrayList([]const u8) = .empty;
    const skipped_pkgs = r.pkg_conflict != null or r.pkg_busy != null;
    if (skipped_pkgs) {
        ok = false;
        for (p.steps, 0..) |s, i| if (s.kind != .times and r.isPackageStep(s) and r.isAccessStep(s) and (r.status[i].tag == .forced or r.status[i].tag == .ran)) {
            forced_access.append(a, s.path) catch {};
        };
        if (r.pkg_busy) |b|
            txt.print(a, "packages: {s}: the package steps and the files they cover were left; `hostgraph rollback {s}` finishes the package part once it is done\n", .{ b, control.shortId(mw.rolls_back) }) catch {}
        else if (r.pkg_conflict) |j|
            txt.print(a, "packages: the package database changed after the session ({s}): the package steps and the files they cover were skipped\n", .{p.steps[j].path}) catch {};
        if (forced_access.items.len > 0) {
            txt.appendSlice(a, "packages: put back anyway (access objects): ") catch {};
            for (forced_access.items, 0..) |fa, k| txt.print(a, "{s}{s}", .{ if (k == 0) "" else ", ", fa }) catch {};
            txt.appendSlice(a, "; the package database and these files now disagree\n") catch {};
        }
    }
    // Paths whose original is not back: what dpkg --verify may report.
    var not_back: std.StringHashMapUnmanaged(void) = .empty;
    for (p.left) |l| not_back.put(a, l.path, {}) catch {};
    for (p.steps, 0..) |s, i| switch (r.status[i].tag) {
        .skipped, .conflict, .failed, .todo => not_back.put(a, s.path, {}) catch {},
        else => {},
    };
    for (mism) |mm| not_back.put(a, mm.path, {}) catch {};
    // Skipped package files: left as they are, with the repair command.
    var skipped: std.ArrayList([]const u8) = .empty;
    for (p.steps, 0..) |s, i| switch (r.status[i].tag) {
        .skipped, .conflict, .failed => skipped.append(a, s.path) catch {},
        else => {},
    };
    const sk = pkgrb.skippedFiles(a, x.changes orelse &.{}, skipped.items);
    for (sk) |q| {
        ok = false;
        txt.print(a, "packages: {s} {s}: {d} file{s} skipped, not put back ({s}{s}); to repair: {s}\n", .{
            q.pkg.name, q.pkg.version, q.paths.len, plural(q.paths.len), q.paths[0],
            if (q.paths.len > 1) (std.fmt.allocPrint(a, ", +{d}", .{q.paths.len - 1}) catch "") else "", q.command(a),
        }) catch {};
    }
    // Package files whose original was not saved and that no step took
    // from a kept .deb (D24: no member recorded): left as they are, with
    // the command that repairs them. A step that could not take one is
    // among the skipped files above.
    const ns: []pkgrb.NotSaved = if (skipped_pkgs) &.{} else pkgrb.notSaved(a, its, p, m.range.after != null);
    for (ns) |q| {
        ok = false;
        txt.print(a, "packages: {s} {s}: {s} not put back (its original was not saved{s}{s}); to repair: {s}\n", .{ q.item.pkg.name, q.item.pkg.version, q.pathsText(a), if (q.detail.len > 0) "; " else "", q.detail, q.command(a) }) catch {};
    }
    const ck = if (skipped_pkgs) pkgrb.Check{} else pkgrb.check(a, x.before, x.changes orelse &.{}, &not_back);
    if (ck.query) |q| {
        if (q.len > 0) {
            ok = false;
            txt.print(a, "packages: dpkg-query -W differs from the state {s}:\n{s}", .{ base(a, m), q }) catch {};
        } else txt.print(a, "packages: dpkg-query -W: as {s}\n", .{base(a, m)}) catch {};
    }
    if (ck.audit) |au| if (au.len > 0) {
        ok = false;
        txt.print(a, "packages: dpkg --audit:\n{s}\n", .{au}) catch {};
    };
    for (ck.verify_problems) |l| txt.print(a, "packages: dpkg --verify: {s}\n", .{l}) catch {};
    if (ck.verify_problems.len > 0) ok = false;
    if (ck.verify_as_before > 0) txt.print(a, "packages: dpkg --verify: {d} difference{s} on paths put back as they were {s}\n", .{ ck.verify_as_before, plural(ck.verify_as_before), base(a, m) }) catch {};
    const procs = pkgrb.processesUsing(a, r.gone.items, 20);
    if (procs.len > 0) {
        txt.appendSlice(a, "packages: processes still using files the rollback replaced or removed (restart them):\n") catch {};
        for (procs) |l| txt.print(a, "  {s}\n", .{l}) catch {};
    }

    var jb: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &jb, .gpa = a };
    blk: {
        w.beginObject() catch break :blk;
        if (x.changes) |ch| txpkg.writeChanges(&w, ch) catch break :blk;
        w.key("not_saved") catch break :blk;
        w.beginArray() catch break :blk;
        for (ns) |q| {
            w.beginObject() catch break :blk;
            w.fieldStr("name", q.item.pkg.name) catch break :blk;
            w.fieldStr("arch", q.item.pkg.arch) catch break :blk;
            w.fieldStr("version", q.item.pkg.version) catch break :blk;
            w.key("paths") catch break :blk;
            w.beginArray() catch break :blk;
            for (q.paths) |qp| w.str(qp) catch break :blk;
            w.endArray() catch break :blk;
            w.fieldStr("detail", q.detail) catch break :blk;
            w.fieldStr("command", q.command(a)) catch break :blk;
            w.endObject() catch break :blk;
        }
        w.endArray() catch break :blk;
        w.key("skipped") catch break :blk;
        w.beginArray() catch break :blk;
        for (sk) |q| {
            w.beginObject() catch break :blk;
            w.fieldStr("name", q.pkg.name) catch break :blk;
            w.fieldStr("arch", q.pkg.arch) catch break :blk;
            w.fieldStr("version", q.pkg.version) catch break :blk;
            w.key("paths") catch break :blk;
            w.beginArray() catch break :blk;
            for (q.paths) |sp| w.str(sp) catch break :blk;
            w.endArray() catch break :blk;
            w.fieldStr("command", q.command(a)) catch break :blk;
            w.endObject() catch break :blk;
        }
        w.endArray() catch break :blk;
        if (ck.query) |q| w.fieldStr("dpkg_query", if (q.len == 0) "as before" else q) catch break :blk;
        if (ck.audit) |au| w.fieldStr("dpkg_audit", if (au.len == 0) "clean" else au) catch break :blk;
        w.key("dpkg_verify_problems") catch break :blk;
        w.beginArray() catch break :blk;
        for (ck.verify_problems) |l| w.str(l) catch break :blk;
        w.endArray() catch break :blk;
        w.fieldInt("dpkg_verify_as_before", ck.verify_as_before) catch break :blk;
        w.key("processes") catch break :blk;
        w.beginArray() catch break :blk;
        for (procs) |l| w.str(l) catch break :blk;
        w.endArray() catch break :blk;
        if (r.pkg_busy) |b| w.fieldStr("left", b) catch break :blk;
        if (skipped_pkgs) {
            if (r.pkg_conflict) |j| w.fieldStr("db_conflict", p.steps[j].path) catch break :blk;
            w.key("access_forced") catch break :blk;
            w.beginArray() catch break :blk;
            for (forced_access.items) |x2| w.str(x2) catch break :blk;
            w.endArray() catch break :blk;
        }
        w.endObject() catch break :blk;
        mw.packages = jb.items;
    }
    return ok;
}

/// What the rollback's end keeps (D24): the package versions it took
/// away whose files it could not save, from its own log read as a
/// transaction. Decided while dpkg's locks are still held (the analysis
/// reads the package database).
fn keepNeed(gpa: std.mem.Allocator, a: std.mem.Allocator, lg: *exec.Log, rdir: []const u8) []const txpkg.Need {
    lg.w.flush();
    const meta_bytes = view.readAll(a, std.fmt.allocPrint(a, "{s}/meta.json", .{rdir}) catch return &.{}, 64 << 20) catch return &.{};
    const ev_bytes = view.mapLog(a, std.fmt.allocPrint(a, "{s}/events.jsonl", .{rdir}) catch return &.{}) catch return &.{};
    const rm = model.load(gpa, meta_bytes, ev_bytes) catch return &.{};
    defer rm.deinit();
    const x = (pkgend.analyze(a, rm, rdir) catch return &.{}) orelse return &.{};
    // Copied into `a`: the model's memory goes with it.
    const out_n = a.alloc(txpkg.Need, x.need.len) catch return &.{};
    for (x.need, out_n) |n, *d| {
        const ps = a.alloc(txpkg.NeedPath, n.paths.len) catch return &.{};
        for (n.paths, ps) |q, *e| e.* = .{ .path = a.dupe(u8, q.path) catch return &.{}, .line = a.dupe(u8, q.line) catch return &.{}, .why = a.dupe(u8, q.why) catch return &.{} };
        d.* = .{
            .pkg = .{
                .name = a.dupe(u8, n.pkg.name) catch return &.{},
                .arch = a.dupe(u8, n.pkg.arch) catch return &.{},
                .version = a.dupe(u8, n.pkg.version) catch return &.{},
                .state = a.dupe(u8, n.pkg.state) catch return &.{},
                .conffiles = a.dupe(u8, n.pkg.conffiles) catch return &.{},
            },
            .path = a.dupe(u8, n.path) catch return &.{},
            .why = a.dupe(u8, n.why) catch return &.{},
            .paths = ps,
        };
    }
    return out_n;
}

/// The rollback's end keeps the .debs of `need` (apt's cache, else a
/// download: 60 s per package, 120 s for all of it; at boot apt's cache
/// only) into its own debs/, merged into meta.json `packages.debs`. A
/// rollback of this rollback that starts meanwhile cuts it short
/// (`rollback-started` in its directory, as for a session end).
fn keepTaken(a: std.mem.Allocator, mw: *MetaW, rdir: []const u8, need: []const txpkg.Need, at_boot: bool, apt_config: ?[]const u8, say_fetch: bool, txt: *std.ArrayList(u8)) void {
    if (need.len == 0) return;
    if (say_fetch and !at_boot) for (need) |n| if (!inArchives(a, n.pkg)) {
        out(std.fmt.allocPrint(a, "packages: keeping {s} {s}'s .deb for a rollback of this rollback (apt-get download, up to 60 s); the rollback itself is done\n", .{ n.pkg.name, n.pkg.version }) catch "");
    };
    const kept = debs.keep(a, rdir, need, .{ .cache_only = at_boot, .say = false, .total_ms = 120_000, .apt_config = apt_config, .cancel_dir = rdir }) catch |e| {
        txt.print(a, "packages: the .debs of the versions this rollback took away were not kept ({s}): a rollback of it cannot put their unsaved files back\n", .{@errorName(e)}) catch {};
        return;
    };
    var jb: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &jb, .gpa = a };
    w.beginObject() catch return;
    debs.writeKept(&w, kept) catch return;
    w.endObject() catch return;
    mw.pkg_debs = jb.items;
    for (kept) |k| {
        const more = if (k.paths.len > 1) std.fmt.allocPrint(a, ", +{d}", .{k.paths.len - 1}) catch "" else "";
        if (k.deb != null) {
            txt.print(a, "packages: {s} {s}: .deb kept ({s}) for a rollback of this rollback: {s}{s}\n", .{ k.pkg.name, k.pkg.version, k.source orelse "?", k.path, more }) catch {};
        } else txt.print(a, "packages: {s} {s}: no .deb kept ({s}): a rollback of this rollback cannot put {s}{s} back; to repair after one: apt-get install --reinstall {s}={s}\n", .{ k.pkg.name, k.pkg.version, k.err orelse "?", k.path, more, k.pkg.name, k.pkg.version }) catch {};
    }
}

fn inArchives(a: std.mem.Allocator, p: dpkg.Pkg) bool {
    if (!dpkg.validName(p.name) or !dpkg.validVersion(p.version) or !dpkg.validArch(p.arch)) return false;
    const file = dpkg.debName(a, p) catch return false;
    const path = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ debs.archives, file }, 0) catch return false;
    var st: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, path, sys.AT_SYMLINK_NOFOLLOW, &st) catch return false;
    return true;
}

/// `<rollback txdir>/keeping`: the rollback's end is keeping .debs after
/// it released its locks (its pid). A rollback of this rollback waits
/// for it as for a session end (`endSessionEnd`); `--script` refuses.
fn writeKeeping(a: std.mem.Allocator, rdir: []const u8) bool {
    const p = std.fmt.allocPrintSentinel(a, "{s}/keeping", .{rdir}, 0) catch return false;
    const fd = sys.open(p, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return false;
    defer sys.close(fd);
    sys.writeAll(fd, std.fmt.allocPrint(a, "{d}\n", .{sys.getpid()}) catch return false) catch return false;
    return true;
}

/// The pid in `<txdir>/keeping` when that process is a live hostgraph.
fn keepingPid(a: std.mem.Allocator, txdir: []const u8) ?i64 {
    const b = view.readAll(a, std.fmt.allocPrint(a, "{s}/keeping", .{txdir}) catch return null, 64) catch return null;
    const pid = std.fmt.parseInt(i64, std.mem.trim(u8, b, " \n"), 10) catch return null;
    return if (hostgraphAlive(pid)) pid else null;
}

/// "  packages: 1 upgraded (hostgraph-testpkg 1.0 -> 2.0): back as before
/// the session", and package files neither saved nor in a kept .deb.
fn packagesHeader(txt: *std.ArrayList(u8), a: std.mem.Allocator, m: *const model.Model, p: planmod.Plan, pk: ?txpkg.Result, its: []const pkgrb.Item) void {
    const x = pk orelse return;
    if (x.changes) |ch| {
        if (ch.len > 0) txt.print(a, "  packages: {s}: back as {s}\n", .{ txpkg.summary(a, ch, 3) catch "", base(a, m) }) catch {};
    } else txt.print(a, "  packages: the package database goes back as it was {s} (what changed is not known: no end state)\n", .{base(a, m)}) catch {};
    for (pkgrb.notSaved(a, its, p, m.range.after != null)) |q| txt.print(a, "  packages: {s} {s}: {s} not saved{s}{s}: the report gives the command to repair it\n", .{
        q.item.pkg.name, q.item.pkg.version, q.pathsText(a), if (q.detail.len > 0) "; " else "", q.detail,
    }) catch {};
}

/// "rolling back bbbf5b (shell, root, started 2026-12-09 17:10 CET): 7 actions",
/// with ` to checkpoint 1 "port changed"` before the colon for `--to`.
/// `extra`: actions beside the file steps (kernel parameters).
fn header(txt: *std.ArrayList(u8), a: std.mem.Allocator, m: *model.Model, p: planmod.Plan, id: []const u8, zone: anytype, dry: bool, extra: usize) !void {
    const kind = Value.str(m.meta.get("kind")) orelse "session";
    const user = if (m.meta.get("user")) |u| Value.str(u.get("name")) orelse "?" else "?";
    var tb: [64]u8 = undefined;
    const started = if (Value.str(m.meta.get("start"))) |st| planmod.localTs(&tb, zone, st) else "?";
    const to = if (script.checkpointOf(m)) |c| try std.fmt.allocPrint(a, " {s}", .{try script.checkpointText(a, c)}) else "";
    try txt.print(a, "{s} {s} ({s}, {s}, started {s}){s}: {d} action{s}\n", .{
        if (dry) "rollback plan for" else "rolling back", control.shortId(id), kind, user, started, to, p.steps.len + extra, plural(p.steps.len + extra),
    });
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// Identities of objects an earlier run of this rollback created (its
/// `identity` events with `rb_obj`), so this run recognises them. `same`:
/// the earlier rollbacks with the same plan (same target), oldest first.
fn loadEarlierRuns(a: std.mem.Allocator, r: *exec.Run, state_dir: []const u8, same: []const []const u8) void {
    for (same) |rid| {
        const rm = readMeta(a, state_dir, rid) orelse continue;
        const fs = rm.get("filesystems") orelse continue;
        const evp = std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ state_dir, rid }) catch continue;
        const evs = view.mapLog(a, evp) catch continue;
        // Every object a rollback creates starts as a temp file next to its
        // path and is renamed into place. A temp's identity counts only if
        // the rename happened: logged, the temp gone, and not removed as a
        // leftover by an earlier resume (a crash between the rename's WAL
        // event and the rename leaves the temp, and the old object in place).
        var renamed: std.StringHashMapUnmanaged(void) = .empty;
        var removed: std.StringHashMapUnmanaged(void) = .empty;
        var it0 = std.mem.splitScalar(u8, evs, '\n');
        while (it0.next()) |line| {
            if (std.mem.indexOf(u8, line, ".hostgraph-rb-") == null) continue;
            const v = @import("../view/jsonread.zig").parse(a, line) catch continue;
            const op = Value.str(v.get("op")) orelse continue;
            const path = Value.str(v.get("path")) orelse continue;
            if (std.mem.eql(u8, op, "rename")) renamed.put(a, path, {}) catch {};
            if (std.mem.eql(u8, op, "unlink") or std.mem.eql(u8, op, "rmdir")) removed.put(a, path, {}) catch {};
        }
        var it = std.mem.splitScalar(u8, evs, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"rb_obj\"") == null) continue;
            const v = @import("../view/jsonread.zig").parse(a, line) catch continue;
            const ob = Value.int(v.get("rb_obj")) orelse continue;
            if (ob < 0 or ob >= r.want.len) continue;
            if (Value.str(v.get("path"))) |path| if (std.mem.startsWith(u8, std.fs.path.basename(path), ".hostgraph-rb-")) {
                if (!renamed.contains(path) or removed.contains(path)) continue;
                if ((r.host.lookup(path, false) catch null) != null) continue;
            };
            const key = (model.idKey(a, v.get("id")) catch null) orelse continue;
            if (live.Want.fromKey(key, fs)) |w| r.addCopy(@intCast(ob), w) catch {};
            r.earlier_runs = true;
        }
    }
}

/// Later rollbacks of other transactions restored files by replacing
/// them (`rename` of a temp file over the name, `to_id` the object
/// replaced, `id` the new one). An object of this transaction they replaced
/// is now that new object.
fn loadSuccessors(a: std.mem.Allocator, r: *exec.Run, state_dir: []const u8, ids: []const []const u8, id: []const u8, unread: *Unread) void {
    const J = @import("../view/jsonread.zig");
    var i = ids.len; // oldest first, so chains of replacements resolve
    while (i > 0) {
        i -= 1;
        const rid = ids[i];
        if (std.mem.order(u8, rid, id) != .gt) continue;
        const rm = readMeta(a, state_dir, rid) orelse continue;
        if (!std.mem.eql(u8, Value.str(rm.get("kind")) orelse "", "rollback")) continue;
        if (std.mem.eql(u8, Value.str(rm.get("rolls_back")) orelse "", id)) continue;
        const fs = rm.get("filesystems") orelse continue;
        const evp = std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ state_dir, rid }) catch continue;
        const evs = view.mapLog(a, evp) catch {
            if (sys.last_errno != sys.ENOENT) unread.add(a, evp, own.errnoText(a));
            continue;
        };
        // The new object is the temp file renamed over the name; its
        // identity is the `identity` event of the temp (a rename logged
        // before the temp existed has no `id`).
        var temp_ids: std.StringHashMapUnmanaged(Value) = .empty;
        var it0 = std.mem.splitScalar(u8, evs, '\n');
        while (it0.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"op\":\"identity\"") == null) continue;
            const v = J.parse(a, line) catch continue;
            const p = Value.str(v.get("path")) orelse continue;
            if (v.get("id")) |x| temp_ids.put(a, p, x) catch {};
        }
        var it = std.mem.splitScalar(u8, evs, '\n');
        while (it.next()) |line| {
            if (std.mem.indexOf(u8, line, "\"to_id\"") == null or std.mem.indexOf(u8, line, "\"op\":\"rename\"") == null) continue;
            const v = J.parse(a, line) catch continue;
            if (Value.boolean(v.get("exchange"))) continue;
            const old_key = (model.idKey(a, v.get("to_id")) catch null) orelse continue;
            const new_id = blk: {
                if (v.get("id")) |x| if (x.isObject()) break :blk x;
                break :blk temp_ids.get(Value.str(v.get("path")) orelse "");
            };
            const new_key = (model.idKey(a, new_id) catch null) orelse continue;
            const old = live.Want.fromKey(old_key, fs) orelse continue;
            const new = live.Want.fromKey(new_key, fs) orelse continue;
            for (0..r.m.objs.items.len) |o| {
                if (r.isObject(@intCast(o), old)) r.successors.append(a, .{ .o = @intCast(o), .w = new }) catch {};
            }
        }
    }
}

/// For each conflict, the newest later Hostgraph transaction (not a
/// rollback of this one) that changed its path: that one has to be rolled
/// back first.
fn nameLaterTransactions(a: std.mem.Allocator, r: *exec.Run, state_dir: []const u8, ids: []const []const u8, id: []const u8, unread: *Unread) void {
    const J = @import("../view/jsonread.zig");
    for (r.p.steps, r.status) |s, *st| {
        if (st.tag != .conflict and st.tag != .forced) continue;
        const later: ?[]const u8 = for (ids) |x| { // newest first
            if (std.mem.order(u8, x, id) != .gt) break null;
            const xm = readMeta(a, state_dir, x) orelse continue;
            if (std.mem.eql(u8, Value.str(xm.get("kind")) orelse "", "rollback")) continue;
            const evp = std.fmt.allocPrint(a, "{s}/tx/{s}/events.jsonl", .{ state_dir, x }) catch continue;
            const evs = view.mapLog(a, evp) catch {
                if (sys.last_errno != sys.ENOENT) unread.add(a, evp, own.errnoText(a));
                continue;
            };
            var hit = false;
            var it = std.mem.splitScalar(u8, evs, '\n');
            while (it.next()) |line| {
                if (std.mem.indexOf(u8, line, s.path) == null) continue;
                const v = J.parse(a, line) catch continue;
                const op = Value.str(v.get("op")) orelse continue;
                if (std.mem.eql(u8, op, "exec") or std.mem.eql(u8, op, "final") or std.mem.eql(u8, op, "identity") or
                    std.mem.eql(u8, op, "denied") or std.mem.eql(u8, op, "held") or std.mem.startsWith(u8, op, "rb_")) continue;
                const p1 = Value.str(v.get("path")) orelse "";
                const p2 = Value.str(v.get("to")) orelse "";
                if (std.mem.eql(u8, p1, s.path) or std.mem.eql(u8, p2, s.path)) {
                    hit = true;
                    break;
                }
            }
            if (hit) break x;
        } else null;
        if (later) |x| st.why = (if (rolledBack(a, state_dir, ids, x))
            std.fmt.allocPrint(a, "{s}; changed by later transaction {s}, rolled back since (its rollback put back a copy)", .{ st.why, control.shortId(x) })
        else
            std.fmt.allocPrint(a, "{s}; changed by later transaction {s}: roll that back first", .{ st.why, control.shortId(x) })) catch st.why
        else if (unread.list.items.len > 0) st.why = std.fmt.allocPrint(a, "{s}; {s} cannot be read: whether that later transaction changed it is not known", .{ st.why, unread.list.items[0].path }) catch st.why;
    }
}

/// The newest rollback of transaction `x` finished (by the binary or by
/// rollback.sh).
fn rolledBack(a: std.mem.Allocator, state_dir: []const u8, ids: []const []const u8, x: []const u8) bool {
    for (ids) |rid| { // newest first
        if (std.mem.order(u8, rid, x) != .gt) return false;
        const rm = readMeta(a, state_dir, rid) orelse continue;
        if (!std.mem.eql(u8, Value.str(rm.get("kind")) orelse "", "rollback")) continue;
        if (!std.mem.eql(u8, Value.str(rm.get("rolls_back")) orelse "", x)) continue;
        const st = Value.str(rm.get("status")) orelse "";
        if (std.mem.eql(u8, st, "finished") or std.mem.eql(u8, st, "incomplete")) return true;
        var cb: [1024]u8 = undefined;
        return view.completedStatus(state_dir, rid, &cb) != null;
    }
    return false;
}

const MetaW = struct {
    a: std.mem.Allocator,
    rtx: *txmod.Tx,
    rolls_back: []const u8,
    mode: exec.Mode,
    state_dir: []const u8,
    start: sys.timespec,
    /// A resumed rollback keeps its first start.
    start_str: ?[]const u8 = null,
    resumes: i64 = 0,
    /// Hidden test options this run used (recorded: `test`).
    test_early_steps: usize = 0,
    test_ssh_units: ?[]const u8 = null,
    test_sshd_config: ?[]const u8 = null,
    test_early_slow_ms: u64 = 0,
    test_early_hang: usize = 0,
    test_boot_crash: ?[]const u8 = null,
    test_passphrase: bool = false,
    test_ext_err: ?[]const u8 = null,
    end: ?sys.timespec = null,
    status: []const u8 = "running",
    exit_code: ?u8 = null,
    lg: ?*exec.Log = null,
    summary: ?Summary = null,
    /// `{"debs":[...]}`: the .debs the rollback's end kept (keepTaken).
    pkg_debs: ?[]const u8 = null,
    /// Package files put back from kept .debs (D24): `from_package`.
    plan: ?planmod.Plan = null,
    step_status: []const planmod.Status = &.{},
    hostname: []const u8 = "",
    os: []const u8 = "",
    kernel: []const u8 = "",
    state_canon: []const u8 = "",
    boot_id: []const u8 = "",
    user_name: ?[]const u8 = null,
    /// `--to`: the checkpoint.
    to: ?model.Checkpoint = null,
    /// False while the rollback has only stopped what the session left
    /// running (step 3): no plan yet.
    planned: bool = true,
    /// An unattended rollback killed the session's supervisor after
    /// SESSION_END_MS (`supervisor_killed`, adopted on resume).
    supervisor_killed: bool = false,
    /// The session's end E (sessend.zig): what set it, and the instant
    /// for cases `stopped` and `boot` (adopted on resume).
    session_end_case: ?sessend.Case = null,
    session_end: ?sessend.Rec = null,
    /// Objects this run judged into the session's end_state, and the time
    /// it took.
    judged: usize = 0,
    judged_ms: u64 = 0,
    /// The file could not be read and this rollback went on without it.
    end_unread: ?[]const u8 = null,
    /// Unattended (D17): `unattended: {reason, at, accounts}`; `at` stays
    /// the first run's.
    unattended: ?unattended.Reason = null,
    unattended_at: ?[]const u8 = null,
    /// Forced account files: the names whose lines differed (never a hash).
    accounts: []const AccountReport = &.{},
    /// `packages`: what was not put back and the checks after a package rollback (raw JSON).
    packages: ?[]const u8 = null,
    /// Unit actions (src/units/rb.zig), raw JSON.
    units: ?[]const u8 = null,
    /// Kernel parameters (src/sysctl/rb.zig), raw JSON.
    sysctl: ?[]const u8 = null,
    /// Network (src/net/rb.zig), raw JSON.
    network: ?[]const u8 = null,
    /// The boot split's reboots (R2', R5): `reboot: {state, boot, boots,
    /// why}`, state `wanted` (something changed in this boot; the file
    /// plan is finished), `not_made` (R5, with why), `made` (the last
    /// reboot was requested in an earlier boot: this one is clean),
    /// `limit` (something changed again after both reboots: no third).
    /// `boot` is this run's boot, `boots` the `rebooted` mark's.
    reboot_state: ?[]const u8 = null,
    reboot_why: []const u8 = "",
    reboot_boots: []const []const u8 = &.{},
    /// The `stepped` mark of this boot is written (once per run).
    stepped: bool = false,

    const Summary = struct { steps: usize, ran: usize, done: usize, skipped: usize, failed: usize, verified: usize, mismatches: usize };

    fn write(mw: *MetaW) void {
        mw.writeInner() catch sys.stderrPrint("hostgraph: writing {s}/meta.json failed\n", .{mw.rtx.dir});
    }

    fn writeInner(mw: *MetaW) !void {
        var buf: std.ArrayList(u8) = .empty;
        var w = json.W{ .buf = &buf, .gpa = mw.a };
        var tb: [24]u8 = undefined;
        try w.beginObject();
        try w.fieldInt("v", 1);
        try w.fieldStr("txid", mw.rtx.id);
        try w.fieldStr("mode", "rollback");
        try w.fieldInt("rollback_data", model.ROLLBACK_DATA);
        try w.key("clock");
        try w.beginObject();
        try w.fieldInt("coarse_res_ns", sys.coarseResolutionNs());
        try w.endObject();
        try w.fieldStr("kind", "rollback");
        try w.fieldStr("rolls_back", mw.rolls_back);
        try w.key("command");
        try w.beginArray();
        try w.str("hostgraph");
        try w.str("rollback");
        try w.str(mw.rolls_back);
        if (mw.to) |c| {
            try w.str("--to");
            var nb: [16]u8 = undefined;
            try w.str(std.fmt.bufPrint(&nb, "{d}", .{c.n}) catch "?");
        }
        switch (mw.mode) {
            .stop => {},
            .skip_conflicts => try w.str("--skip-conflicts"),
            .force => try w.str("--force"),
        }
        try w.endArray();
        if (mw.to) |c| {
            try w.key("to_checkpoint");
            try w.beginObject();
            try w.fieldInt("n", c.n);
            try w.fieldStr("label", c.label);
            try w.fieldInt("seq", c.seq);
            try w.endObject();
        } else try w.fieldNull("to_checkpoint");
        try w.fieldStr("conflicts", @tagName(mw.mode));
        try w.fieldStr("status", mw.status);
        try w.fieldStr("start", mw.start_str orelse json.formatTs(&tb, mw.start.sec, mw.start.nsec));
        try w.fieldInt("resumes", mw.resumes);
        if (mw.test_early_steps > 0 or mw.test_ssh_units != null or mw.test_sshd_config != null or mw.test_early_slow_ms > 0 or mw.test_early_hang > 0 or mw.test_boot_crash != null or mw.test_passphrase or mw.test_ext_err != null) {
            try w.key("test");
            try w.beginObject();
            if (mw.test_early_steps > 0) try w.fieldInt("early_steps", mw.test_early_steps);
            if (mw.test_early_slow_ms > 0) try w.fieldInt("early_slow_ms", mw.test_early_slow_ms);
            if (mw.test_early_hang > 0) try w.fieldInt("early_hang", mw.test_early_hang);
            if (mw.test_boot_crash) |x| try w.fieldStr("boot_crash", x);
            if (mw.test_passphrase) try w.fieldBool("passphrase", true);
            if (mw.test_ext_err) |x| try w.fieldStr("ext_err", x);
            if (mw.test_ssh_units) |x| try w.fieldStr("ssh_units", x);
            if (mw.test_sshd_config) |x| try w.fieldStr("sshd_config", x);
            try w.endObject();
        }
        if (mw.reboot_state) |rs| {
            try w.key("reboot");
            try w.beginObject();
            try w.fieldStr("state", rs);
            try w.fieldStr("boot", mw.boot_id);
            try w.key("boots");
            try w.beginArray();
            for (mw.reboot_boots) |b| try w.str(b);
            try w.endArray();
            if (mw.reboot_why.len > 0) try w.fieldStr("why", mw.reboot_why);
            try w.endObject();
        }
        if (mw.unattended) |ur| {
            try w.key("unattended");
            try w.beginObject();
            try w.fieldStr("reason", ur.name());
            try w.fieldStr("at", mw.unattended_at orelse json.formatTs(&tb, mw.start.sec, mw.start.nsec));
            try w.key("accounts");
            try w.beginArray();
            for (mw.accounts) |x| {
                try w.beginObject();
                try w.fieldStr("path", x.path);
                try w.key("names");
                try w.beginArray();
                for (x.names) |n| try w.str(n);
                try w.endArray();
                if (x.unread) try w.fieldBool("unread", true);
                try w.endObject();
            }
            try w.endArray();
            try w.endObject();
        }
        if (!mw.planned) try w.fieldBool("planned", false);
        if (mw.supervisor_killed) try w.fieldBool("supervisor_killed", true);
        if (mw.session_end_case orelse (if (mw.session_end) |e| e.case else null)) |c| {
            try w.key("session_end");
            try w.beginObject();
            try w.fieldStr("case", @tagName(c));
            if (mw.session_end) |e| {
                var eb: [24]u8 = undefined;
                try w.fieldStr("at", json.formatTs(&eb, @divFloor(e.rt_ns, 1_000_000_000), @mod(e.rt_ns, 1_000_000_000)));
                try w.fieldStr("boot", e.boot);
            }
            try w.endObject();
        }
        if (mw.judged > 0 or mw.end_unread != null) {
            try w.key("end_state");
            try w.beginObject();
            try w.fieldInt("judged", mw.judged);
            try w.fieldInt("ms", mw.judged_ms);
            if (mw.end_unread) |x| try w.fieldStr("unread", x);
            try w.endObject();
        }
        if (mw.end) |e| try w.fieldStr("end", json.formatTs(&tb, e.sec, e.nsec)) else try w.fieldNull("end");
        if (mw.exit_code) |c| try w.fieldInt("exit_code", c) else try w.fieldNull("exit_code");
        try w.key("user");
        try w.beginObject();
        try w.fieldInt("uid", sys.geteuid());
        try w.fieldOptStr("name", mw.user_name);
        try w.endObject();
        try w.key("host");
        try w.beginObject();
        try w.fieldStr("hostname", mw.hostname);
        try w.fieldStr("os", mw.os);
        try w.fieldStr("kernel", mw.kernel);
        try w.fieldStr("boot_id", mw.boot_id);
        try w.endObject();
        try w.key("supervisor");
        try w.beginObject();
        try w.fieldStr("version", session.VERSION);
        try w.fieldInt("pid", sys.getpid());
        try w.fieldStr("state_dir", mw.state_dir);
        try w.fieldStr("state_dir_canonical", mw.state_canon);
        try w.endObject();
        if (mw.pkg_debs) |dj| {
            // `{"debs":[...]}` merged into `packages` (keepTaken).
            try w.key("packages");
            const pj = mw.packages orelse "{}";
            const pt = std.mem.trimEnd(u8, pj, " \n");
            const inner = std.mem.trim(u8, dj, " \n");
            const body = inner[1 .. inner.len - 1];
            const head = pt[0 .. pt.len - 1];
            const sep: []const u8 = if (std.mem.trim(u8, head, " \n{").len == 0) "" else ",";
            try w.rawValue(try std.mem.concat(mw.a, u8, &.{ head, sep, body, "}" }));
        } else if (mw.packages) |pj| {
            try w.key("packages");
            try w.rawValue(pj);
        }
        if (mw.units) |uj| {
            try w.key("units");
            try w.rawValue(uj);
        }
        if (mw.sysctl) |sj| {
            try w.key("sysctl");
            try w.rawValue(sj);
        }
        if (mw.network) |nj| {
            try w.key("network");
            try w.rawValue(nj);
        }
        if (mw.summary) |s| {
            try w.key("summary");
            try w.beginObject();
            inline for (comptime std.meta.fieldNames(Summary)) |f| try w.fieldInt(f, @field(s, f));
            try w.endObject();
        }
        if (mw.plan) |p| try planmod.writeAppData(&w, p);
        if (mw.plan) |p| if (mw.step_status.len == p.steps.len) {
            // Restored from the package archive: the original's content
            // was not recorded (D24).
            var any = false;
            for (p.steps, mw.step_status) |st, x| {
                const k = st.ext orelse continue;
                if (x.tag != .ran and x.tag != .forced and x.tag != .done) continue;
                if (!any) {
                    try w.key("from_package");
                    try w.beginArray();
                }
                any = true;
                try w.beginObject();
                try w.fieldStr("path", st.path);
                try w.fieldStr("package", p.ext[k].pkg);
                try w.fieldStr("version", p.ext[k].version);
                try w.fieldStr("sha256", p.ext[k].sha256);
                try w.endObject();
            }
            if (any) try w.endArray();
        };
        if (link_notes.len > 0) try writeLinks(&w, link_notes);
        var devs: std.ArrayList(fsmap.Dev) = .empty;
        if (mw.lg) |lg| {
            var it = lg.devs.iterator();
            while (it.next()) |kv| try devs.append(mw.a, .{ .dev = kv.key_ptr.*, .path = kv.value_ptr.* });
        }
        try fsmap.write(&w, mw.a, devs.items);
        try w.endObject();
        try buf.append(mw.a, '\n');
        try mw.rtx.writeMeta(buf.items);
    }
};

fn onNewDev(lg: *exec.Log) void {
    const mw: *MetaW = @ptrCast(@alignCast(lg.ctx.?));
    mw.write();
}

/// Before the first change of this run (a file, a link):
/// the boot split's `stepped` mark, this boot (R2: a boot in which a file
/// changed did not start from the restored files).
fn onFirstChange(lg: *exec.Log) bool {
    releaseOutput(lg.a);
    const mw: *MetaW = @ptrCast(@alignCast(lg.ctx.?));
    if (mw.stepped) return true;
    var tb: [24]u8 = undefined;
    const body = bootsplit.formatMark(mw.a, .{ .boot = mw.boot_id, .by = "hostgraph" }, nowTs(&tb)) catch return false;
    if (!writeTxFile(mw.a, mw.state_dir, mw.rtx.id, "stepped", body)) {
        sys.stderrPrint("hostgraph: cannot write {s}/stepped durably (errno {d}): a boot part would not know that a file changed in this boot; no file is changed\n", .{ mw.rtx.dir, sys.last_errno });
        return false;
    }
    mw.stepped = true;
    return true;
}

/// The `rebooted` mark: the boots R2''s reboots were requested in. One
/// that cannot be read: as many as there may be (no reboot more: it could
/// be a loop).
fn readRebooted(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8) ?bootsplit.Rebooted {
    return switch (txFile(a, state_dir, rid, "rebooted")) {
        .there => |b| bootsplit.parseRebooted(b) orelse reboots_unknown,
        .absent => null,
        .err => reboots_unknown,
    };
}
const reboots_unknown = bootsplit.Rebooted{ .boots = .{ "not known", "their record cannot be read" }, .n = bootsplit.MAX_REBOOTS };

fn joinBoots(a: std.mem.Allocator, boots: []const []const u8) []const u8 {
    var o: std.ArrayList(u8) = .empty;
    for (boots, 0..) |b, i| o.print(a, "{s}{s}", .{ if (i == 0) "" else ", ", b }) catch {};
    return o.items;
}

/// A file changed in this boot (any run of the rollback: `stepped`).
fn steppedIn(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, boot: []const u8) bool {
    // One that cannot be read: it did.
    const b = switch (txFile(a, state_dir, rid, "stepped")) {
        .there => |x| x,
        .absent => return false,
        .err => return true,
    };
    return std.mem.eql(u8, (bootsplit.parseMark(b) orelse return true).boot, boot);
}

fn cstr(b: []const u8) []const u8 {
    return b[0 .. std.mem.findScalar(u8, b, 0) orelse b.len];
}

fn execute(gpa: std.mem.Allocator, a: std.mem.Allocator, o: Opts, envp: [*:null]const ?[*:0]const u8, m: *model.Model, p: planmod.Plan, r: *exec.Run, id: []const u8, unfinished: ?Unfinished, without: ?[]const u8, started: bool, chain: Chain, pk: ?txpkg.Result, pk_items: []pkgrb.Item, up: *unitsrb.Prep, sp: *sysctlrb.Prep, np: *netrb.Prep) u8 {
    const lockfd = o.lock_fd.?;
    // No session may change the host while it is rolled back (a user-run
    // rollback). Unattended, getting the operator back in comes first:
    // what those sessions changed shows up as conflicts (D17).
    const ids = view.txids(a, o.state_dir) catch &.{};
    var running: std.ArrayList(u8) = .empty;
    for (ids) |x| {
        if (openSession(a, o.state_dir, x)) |pid| running.print(a, "\n  {s} (pid {d})", .{ x, pid }) catch {};
    }
    if (running.items.len > 0 and o.unattended == null) return refuse("sessions are running; end them before a rollback:{s}", .{running.items});
    const others: []const u8 = if (o.unattended != null) otherSessions(a, o.state_dir, ids, id) else "";
    // The package database is put back: dpkg and apt must not run (held
    // until the end, as apt holds them).
    var locks: ?pkgrb.Locks = null;
    defer if (locks) |*l| l.deinit();
    if ((pk != null or touchesDpkgDb(p)) and r.pkg_busy == null) switch (pkgrb.lock()) {
        .ok => |l| locks = l,
        // Unattended: dpkg started since the check: the package part is
        // left (D17); the plan is checked again without it.
        .held => |h| if (o.unattended != null) {
            r.pkg_busy = if (h.pid > 0)
                std.fmt.allocPrint(a, "dpkg or apt is running (pid {d} holds {s})", .{ h.pid, h.path }) catch "dpkg or apt is running"
            else
                std.fmt.allocPrint(a, "dpkg or apt is running ({s} is locked)", .{h.path}) catch "dpkg or apt is running";
            r.blocked = &.{};
            _ = r.check() catch |e| {
                sys.stderrPrint("hostgraph: checking the plan failed: {s}\n", .{@errorName(e)});
                return EXIT_ERROR;
            };
        } else return if (h.pid > 0)
            refuse("dpkg or apt is running (pid {d} holds {s}); roll back when it is done", .{ h.pid, h.path })
        else
            refuse("dpkg or apt is running ({s} is locked); roll back when it is done", .{h.path}),
        .failed => |path| return refuse("cannot open {s} (errno {d})", .{ path, sys.last_errno }),
    };

    var rtx = txmod.Tx{};
    var log_bytes: []const u8 = "";
    if (unfinished) |u| {
        log_bytes = rtx.open(a, o.state_dir, u.id) catch return refuse("cannot reopen rollback {s} (errno {d})", .{ u.id, sys.last_errno });
    } else {
        rtx.create(o.state_dir) catch return refuse("cannot create a transaction in {s}/tx (errno {d})", .{ o.state_dir, sys.last_errno });
    }
    o.ran.?.rid.set(rtx.id);
    // From here on the rollback must finish or be resumable: a lost
    // terminal must not stop it.
    for ([_]u32{ sys.SIGHUP, sys.SIGINT, sys.SIGQUIT, sys.SIGTSTP, sys.SIGTTIN, sys.SIGTTOU, sys.SIGPIPE }) |sg| sys.setSignal(sg, sys.SIG_IGN) catch {};
    if (!o.json) {
        var hl: std.ArrayList(u8) = .empty;
        if (unfinished) |u| if (started) hl.print(a, "resuming rollback {s}: ", .{control.shortId(u.id)}) catch {};
        header(&hl, a, m, p, id, r.zone, false, sp.plan.actions.len + np.plan.actions.len) catch {};
        hl.appendSlice(a, chain.note) catch {};
        packagesHeader(&hl, a, m, p, pk, pk_items);
        unitsrb.planText(up, &hl, true);
        if (others.len > 0) hl.print(a, "  other sessions are open ({s}): what they changed shows up as conflicts (skipped; access objects forced)\n", .{others}) catch {};
        if (r.pkg_busy) |b| hl.print(a, "  packages: {s}: the package steps and the files they cover are left (access files excepted)\n", .{b}) catch {};
        if (unfinished != null and !o.mode_given and o.mode != .stop) hl.print(a, "  (as it started: --{s})\n", .{if (o.mode == .force) "force" else "skip-conflicts"}) catch {};
        // Not in the early part at boot: its reload would not be within a
        // limit (ensureLate sees to the late unit).
        if (o.boot != .early) if (installUnit(a)) |msg| hl.print(a, "{s}\n", .{msg}) catch {};
        out(hl.items);
    } else {
        if (o.boot != .early) if (installUnit(a)) |msg| sys.stderrPrint("{s}\n", .{msg});
        if (others.len > 0) sys.stderrPrint("hostgraph: other sessions are open ({s}): what they changed shows up as conflicts\n", .{others});
    }
    // Forced account files: what they overwrite, read before it is.
    const accts: []const AccountReport = if (o.unattended != null) accountReports(a, p, r) else &.{};
    if (accts.len > 0) {
        var at: std.ArrayList(u8) = .empty;
        accountsText(&at, a, accts);
        if (o.json) errOut(at.items) else out(at.items);
    }

    var uts: sys.Utsname = undefined;
    sys.uname(&uts);
    var bb: [64]u8 = undefined;
    const boot = std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &bb) catch "", "\n");
    var mw = MetaW{
        .a = a,
        .rtx = &rtx,
        .rolls_back = id,
        .mode = o.mode,
        .state_dir = o.state_dir,
        .start = sys.clockRealtime(),
        .hostname = a.dupe(u8, cstr(&uts.nodename)) catch "",
        .kernel = a.dupe(u8, cstr(&uts.release)) catch "",
        .boot_id = a.dupe(u8, boot) catch "",
        .os = session.readOsName(a.alloc(u8, 256) catch &.{}),
        .state_canon = canonicalStateDir(a, &rtx) orelse o.state_dir,
        .to = script.checkpointOf(m),
    };
    if (unfinished) |u| {
        mw.start_str = Value.str(u.meta.get("start"));
        mw.resumes = (Value.int(u.meta.get("resumes")) orelse 0) + @intFromBool(started);
        if (u.meta.get("unattended")) |ua| mw.unattended_at = Value.str(ua.get("at"));
        mw.supervisor_killed = Value.boolean(u.meta.get("supervisor_killed"));
    }
    mw.unattended = o.unattended;
    mw.accounts = accts;
    if (o.boot == .early) mw.test_early_steps = o.test_early_steps;
    mw.test_ssh_units = o.test_ssh_units;
    mw.test_sshd_config = o.test_sshd_config;
    mw.test_early_slow_ms = o.test_early_slow_ms;
    mw.test_early_hang = o.test_early_hang;
    mw.test_boot_crash = o.test_boot_crash;
    mw.test_passphrase = o.test_passphrase;
    mw.test_ext_err = o.test_ext_err;
    if (o.test_passphrase) test_passphrase = true;
    if (a.alloc(u8, 1 << 20)) |pw| {
        if (sys.readFile("/etc/passwd", pw)) |b| mw.user_name = userinfo.nameForUid(b, sys.geteuid()) else |_| {}
    } else |_| {}
    // Which E this rollback judged by (the session's `end_state`).
    // By the file or without it: chosen until the first change, then kept
    // (`without` is null where only `rollback.sh` acted).
    mw.end_unread = if (unfinished != null and changedSomething(a, o.state_dir, unfinished.?.id)) without else r.end_unread;
    mw.session_end_case = if (r.end_unknown) null else if (m.has_final) .finals else if (r.end_rec) |e| e.case else .last_event;
    mw.session_end = r.end_rec;
    mw.judged = r.judged;
    mw.judged_ms = r.judged_ms;
    // Judged by an earlier run of this rollback: its numbers stay.
    if (r.judged == 0) if (unfinished) |u| if (u.meta.get("end_state")) |x| {
        mw.judged = @intCast(@max(0, Value.int(x.get("judged")) orelse 0));
        mw.judged_ms = @intCast(@max(0, Value.int(x.get("ms")) orelse 0));
    };
    // What it starts from, decided once: a resume finds a host this run
    // has changed. Durable before the meta.json that says it is planned (a
    // resume without it would take it for one of an older version), the
    // marker and the first change.
    if (chain.from) |t| if (!started) if (!writeTxFile(a, o.state_dir, rtx.id, from_mod.NAME, t)) {
        o.ran.?.why.set(std.fmt.allocPrint(a, "cannot write {s}/" ++ from_mod.NAME ++ " (errno {d})", .{ rtx.dir, sys.last_errno }) catch "");
        sys.stderrPrint("hostgraph: cannot write {s}/" ++ from_mod.NAME ++ " (errno {d}); nothing was changed\n", .{ rtx.dir, sys.last_errno });
        mw.planned = false;
        mw.status = "interrupted";
        mw.exit_code = EXIT_ERROR;
        mw.write();
        return EXIT_ERROR;
    };
    mw.write();
    if (o.test_crash) |c| if (c.point == .after_meta) c.now();

    // The script the boot unit falls back to without the binary: this
    // rollback's own, from its own plan, durable before the marker names
    // it (one the session or an older version wrote may judge otherwise).
    const sh_path = ownScriptPath(a, mw.state_canon, rtx.id) catch return EXIT_ERROR;
    writeOwnScript(gpa, a, rtx.dirfd, m, p, id) catch
        sys.stderrPrint("hostgraph: cannot write {s}/rollback.sh (errno {d}); without the binary, this rollback cannot be resumed\n", .{ rtx.dir, sys.last_errno });

    // The pending marker is durable before the first action (invariant 5).
    writeMarker(a, rtx.id, id, mw.state_canon, o.mode, sh_path, mw.to, o.unattended) catch {
        o.ran.?.why.set(std.fmt.allocPrint(a, "cannot write the pending marker in {s} (errno {d})", .{ PENDING_DIR, sys.last_errno }) catch "");
        sys.stderrPrint("hostgraph: cannot write the pending marker in {s} (errno {d}); nothing was changed\n", .{ PENDING_DIR, sys.last_errno });
        mw.status = "interrupted";
        mw.exit_code = EXIT_ERROR;
        mw.write();
        return EXIT_ERROR;
    };

    var stats = stats_mod.Stats{};
    var w = writer_mod.Writer{ .fd = rtx.eventsfd, .gpa = gpa, .stats = &stats };
    defer w.buf.deinit(gpa);
    const copybuf = a.alloc(u8, 1 << 20) catch return EXIT_ERROR;
    var store = undo.Store{ .gpa = gpa, .dirfd = rtx.undofd, .max_copy_size = r.host.max_hash, .to_put = &r.to_put, .stats = &stats, .buf = copybuf };
    defer store.durable.deinit(gpa);
    var lg = exec.Log{ .a = a, .w = &w, .store = &store, .host = &r.host, .pid = sys.getpid(), .on_new_dev = onNewDev, .on_first_change = onFirstChange, .at_boot = o.boot != .none, .ctx = &mw };
    mw.lg = &lg;

    var code: u8 = EXIT_OK;
    if (unfinished != null) {
        resumeLog(a, r, &lg, &w, log_bytes) catch |e| {
            sys.stderrPrint("hostgraph: resuming failed: {s}\n", .{@errorName(e)});
            code = EXIT_ERROR;
        };
    }
    // A crashed session's empty cgroup goes (its supervisor would have
    // removed it); its processes were stopped before the end record.
    if (code == EXIT_OK and txmod.Tx.openStatus(Value.str(m.meta.get("status")) orelse "")) _ = leftovers.remove(a, id);
    // This rollback's own unit snapshots (D3: a rollback of it acts on
    // the units it stopped and started); the first run's start stays.
    if (!started and up.sc != null) _ = systemd.save(gpa, rtx.dirfd, "systemd-before.txt");
    // Units the session started (and disables, see Plan.disable): before
    // any file step, so a unit cannot undo what the files put back.
    if (o.test_crash) |c| if (c.point == .before_units) c.now();
    const early = o.boot == .early;
    const at_boot = o.boot != .none;
    // At boot nothing runs before the files (R1, R3): no unit call, no
    // network or kernel-parameter step (another boot than the session's:
    // it reset them, and the restored files apply at the boot after them).
    // The mark of a change comes before anything is acted on, units and
    // network included.
    if (code == EXIT_OK and !at_boot) for (p.steps, r.status) |st, x| {
        if (st.kind == .times or st.kind == .keep or (x.tag != .todo and x.tag != .forced)) continue;
        if (!onFirstChange(&lg)) code = EXIT_ERROR;
        break;
    };
    if (code == EXIT_OK and !at_boot) unitsrb.stopPhase(up, &lg);
    // The network next, with the net.* kernel parameters: a firewall,
    // route or forwarding setting the session changed can cut access.
    var net_txt: std.ArrayList(u8) = .empty;
    if (code == EXIT_OK and !at_boot) {
        if (o.test_crash) |c| if (c.point == .before_net) c.now();
        netrb.run(np, gpa, &lg, rtx.dirfd, o.test_crash);
        sysctlrb.run(sp, &lg, if (o.unattended != null) .force else o.mode, .net);
        netrb.resultText(np, &net_txt);
    }
    mw.network = netJson(a, np);
    r.deadline_ns = o.deadline_ns;
    if (early) {
        // Package files from kept .debs (D24): the late part's.
        r.deferExt() catch {};
        r.deadline_step = o.test_early_steps;
        r.test_slow_ms = o.test_early_slow_ms;
        r.test_hang = o.test_early_hang;
    }
    // Test only: a boot part's crash at a plan step, once (step 7).
    if (o.test_boot_crash) |x| if (bootCrashOf(x)) |bc| {
        if ((early and bc.point == .early_files) or (o.boot == .late and bc.point == .late)) {
            r.test_crash_step = bc.n;
            r.test_crash_mark = std.fmt.allocPrintSentinel(a, "{s}/" ++ BOOT_CRASH_MARK, .{rtx.dir}, 0) catch null;
        }
    };
    // R1: at boot the enablement goes back as files, after the entry
    // steps and before the directory times (Run.links).
    if (at_boot) {
        r.links = struct {
            fn f(ctx: ?*anyopaque, l: *exec.Log) void {
                _ = unitsrb.linkFiles(@ptrCast(@alignCast(ctx.?)), l);
            }
        }.f;
        r.links_ctx = up;
    }
    if (code == EXIT_OK) r.run(&lg) catch |e| {
        sys.stderrPrint("hostgraph: rollback stopped: {s}\n", .{@errorName(e)});
        code = EXIT_ERROR;
    };
    r.applyNotes();
    if (r.failure != null) code = EXIT_ERROR;
    if (early) return earlyEnd(a, o, &mw, p, r, up, id, rtx.id, if (stepsFailed(a, r)) EXIT_ERROR else code, r.extLeft());
    lg.finals(r) catch |e| {
        if (e != error.Action) code = EXIT_ERROR; // else said at the end
        if (r.failure == null) r.failure = std.fmt.allocPrint(a, "what it left at {s} cannot be recorded (errno {d})", .{ fsmap.not_on_disk, sys.last_errno }) catch "not recorded";
    };

    var mism: std.ArrayList(exec.Run.Mismatch) = .empty;
    const verified = if (code == EXIT_OK) (r.verify(&mism) catch 0) else 0;
    // Names of one file before the session, not all one file now: listed
    // apart, not an exception.
    if (code != EXIT_ERROR) link_notes = r.linkNotes() catch &.{};
    // Packages: what could not be put back, then check the database
    // against the saved one (docs/rollback.md -> Packages).
    var pkg_txt: std.ArrayList(u8) = .empty;
    var pkg_ok = true;
    if (code == EXIT_OK) if (pk) |x| {
        pkg_ok = packagesAfter(a, &pkg_txt, &mw, m, p, r, x, pk_items, mism.items);
    };
    // Units after the files: reload, enablement, starts, restarts. At
    // boot none (R3): the enablement went back as files, the boot after
    // them applies it.
    var units_txt: std.ArrayList(u8) = .empty;
    if (code == EXIT_OK and !at_boot) {
        unitsrb.afterPhase(up, &lg, p, r.status, r.acted orelse &.{});
        // Unattended: a forced sshd or PAM file is followed by the ssh
        // reload, whatever else the unit steps did (D17).
        if (o.unattended != null) for (p.steps, 0..) |s, i| {
            if (r.status[i].tag == .forced and (pathclass.isSshdOrPam(s.path) or (s.from != null and pathclass.isSshdOrPam(s.from.?)))) {
                unitsrb.sshReload(up, &lg);
                break;
            }
        };
        if (up.sc != null) _ = systemd.save(gpa, rtx.dirfd, "systemd-after.txt");
    }
    if (code == EXIT_OK) unitsrb.resultText(up, &units_txt);
    mw.units = unitsJson(a, up);
    // R2': a boot in which the rollback changed something did not start
    // from the restored files; one in which it changed nothing (clean)
    // did.
    const stepped_now = steppedIn(a, o.state_dir, rtx.id, boot);
    const rb_mark = readRebooted(a, o.state_dir, rtx.id);
    // The reboot an earlier boot requested: made (this boot is another).
    if (rb_mark) |mk| {
        mw.reboot_boots = a.dupe([]const u8, mk.list()) catch &.{};
        if (!std.mem.eql(u8, mk.last().?, boot)) mw.reboot_state = "made";
    }
    // Kernel parameters last: a unit (re)started above may set some.
    var sysctl_txt: std.ArrayList(u8) = .empty;
    if (code == EXIT_OK) {
        if (!at_boot) {
            if (o.test_crash) |c| if (c.point == .before_sysctl) c.now();
            sysctlrb.run(sp, &lg, o.mode, .rest);
            sysctlrb.recheckNet(sp);
            lg.sysctlFinals() catch {};
        }
        // The restored files applied at boot only if this boot is clean:
        // the rollback changed nothing in it, they were back before it
        // started.
        sysctlrb.bootText(sp, !stepped_now);
        sysctlrb.resultText(sp, &sysctl_txt);
    }
    mw.sysctl = sysctlJson(a, sp);
    var sum = MetaW.Summary{ .steps = p.steps.len, .ran = 0, .done = 0, .skipped = 0, .failed = 0, .verified = verified, .mismatches = mism.items.len };
    for (r.status) |s| switch (s.tag) {
        .ran, .forced => sum.ran += 1,
        .done => sum.done += 1,
        .skipped, .conflict => sum.skipped += 1,
        .failed => sum.failed += 1,
        .todo => {},
    };
    if (code == EXIT_OK and (mism.items.len > 0 or !pkg_ok or leaves(r, up, sp, np))) code = EXIT_INCOMPLETE;
    if (stepsFailed(a, r)) code = EXIT_ERROR;
    mw.summary = sum;
    mw.plan = p;
    mw.step_status = r.status;
    // The late part (R2'): a boot in which the rollback changed something
    // ends in a reboot, at most two per rollback, when the machine is
    // known to come back by itself (R5); else a person is needed. A
    // rollback a person runs in another boot than the session's: no
    // reboot, the report says what a reboot completes.
    var boot_line: []const u8 = "";
    // R5, a disk waits for a passphrase: the marker stays, a person's
    // reboot completes the rollback.
    var not_made: ?[]const u8 = null;
    // A failed step: no reboot, the marker removed, the
    // rollback continued by a person (`hostgraph rollback`).
    var blocked: ?[]const u8 = null;
    // A boot in which the session ran did not start from its files: only
    // another boot reboots.
    if (o.boot == .late and code != EXIT_ERROR and !up.same_boot) switch (bootsplit.rebootRule(rb_mark, boot, stepped_now)) {
        .not_needed => {},
        .pending => if (o.boot_out) |bo| {
            // Requested in this boot by an earlier run: again.
            bo.wants = true;
            bo.requested = true;
            return lateReboot(a, &mw, m, p, r, id, mism.items, &.{ pkg_txt.items, units_txt.items, sysctl_txt.items });
        },
        .reboot => if (blockWhy(a, r, up)) |why| {
            blocked = why;
        } else if (passphraseWhy(a)) |why| {
            not_made = why;
        } else if (o.boot_out) |bo| {
            bo.wants = true;
            return lateReboot(a, &mw, m, p, r, id, mism.items, &.{ pkg_txt.items, units_txt.items, sysctl_txt.items });
        },
        // Something changed again after both reboots: it comes from
        // something that survives the restore. The rollback ends (with
        // exceptions, the marker removed: invariant 5); a person decides.
        .limit => {
            const why = std.fmt.allocPrint(a, "the rollback changed something again in this boot, after its {d} reboots (requested in boots {s}): something that survives the restore changes it; no further reboot", .{ bootsplit.MAX_REBOOTS, joinBoots(a, rb_mark.?.list()) }) catch "the rollback changed something again after its reboots";
            if (code == EXIT_OK) code = EXIT_INCOMPLETE;
            mw.reboot_state = "limit";
            mw.reboot_why = why;
            boot_line = std.fmt.allocPrint(a, "boot: {s}; what this boot set up may be that change ({s}): a person decides\n", .{ why, bootReadersText(a, p, r, true).? }) catch "";
            if (!writeNeedsPersonWhy(a, o.state_dir, rtx.id, "limit", boot, why))
                sys.stderrPrint("hostgraph: cannot write {s}/needs_person (errno {d})\n", .{ rtx.dir, sys.last_errno });
            announce(a, envp, std.fmt.allocPrint(a, "hostgraph: rollback of {s}: {s}; a person is needed (hostgraph show {s})", .{ control.shortId(id), why, control.shortId(rtx.id) }) catch why, true);
        },
    };
    // `needs_person` could not be written: the marker stays.
    var unrecorded = false;
    if (blocked) |why| {
        if (code == EXIT_OK) code = EXIT_INCOMPLETE;
        mw.reboot_state = "not_made";
        mw.reboot_why = why;
        boot_line = std.fmt.allocPrint(a, "boot: this boot started before the rollback had put the files back, and it did not reboot: {s}; a person is needed: 'hostgraph rollback {s}' continues it, then a reboot completes it ({s})\n", .{ why, control.shortId(id), bootReadersText(a, p, r, true).? }) catch "";
        if (!writeNeedsPersonWhy(a, o.state_dir, rtx.id, "failed", boot, why)) {
            unrecorded = true;
            sys.stderrPrint("hostgraph: cannot write {s}/needs_person (errno {d}); marker kept: the next boot says it again\n", .{ rtx.dir, sys.last_errno });
        }
        announce(a, envp, std.fmt.allocPrint(a, "hostgraph: rollback of {s}: not rebooted: {s}; a person is needed: 'hostgraph rollback {s}' continues it (hostgraph show {s})", .{ control.shortId(id), why, control.shortId(id), control.shortId(rtx.id) }) catch why, true);
    }
    if (not_made) |why| {
        if (code == EXIT_OK) code = EXIT_INCOMPLETE;
        mw.reboot_state = "not_made";
        mw.reboot_why = why;
        boot_line = std.fmt.allocPrint(a, "boot: this boot started before the rollback had put the files back, and it did not reboot: {s}; a reboot completes the rollback ({s})\n", .{ why, bootReadersText(a, p, r, true).? }) catch "";
        if (!writeNeedsPersonWhy(a, o.state_dir, rtx.id, "reboot", boot, why))
            sys.stderrPrint("hostgraph: cannot write {s}/needs_person (errno {d})\n", .{ rtx.dir, sys.last_errno });
        announce(a, envp, std.fmt.allocPrint(a, "hostgraph: rollback of {s}: the files are back, not rebooted: {s}; a person is needed: a reboot completes it (hostgraph show {s})", .{ control.shortId(id), why, control.shortId(rtx.id) }) catch why, true);
    } else if (o.boot == .none and !up.same_boot and lg.changed) if (bootReadersText(a, p, r, false)) |what| {
        boot_line = std.fmt.allocPrint(a, "boot: the host rebooted since the session, and this boot started from the session's files: what the boot set up from them may still be the session's ({s}); a reboot completes the rollback\n", .{what}) catch "";
    };
    mw.end = sys.clockRealtime();
    mw.exit_code = code;
    mw.status = switch (code) {
        EXIT_OK => "finished",
        EXIT_INCOMPLETE => "incomplete",
        else => "interrupted",
    };
    // Not finished, a person continues it: the reboot not made (R5:
    // pending still, the boot parts after a person's reboot finish it),
    // a failed step (`hostgraph rollback` continues it).
    if (not_made != null or blocked != null) mw.status = "interrupted";
    mw.write();
    // Verified (or finished with exceptions): nothing left to resume. An
    // error keeps the marker, so recover (or a rerun) resumes; at boot
    // `recover --late` removes it (a person is needed). The one marker
    // kept on purpose: R5's reboot not made.
    if (code != EXIT_ERROR and not_made == null and !unrecorded) {
        if (o.test_crash) |c| if (c.point == .before_pending_removal) c.now();
        removeMarker(a, rtx.id);
    }

    const word = if (not_made != null) "rolled back, waiting for a reboot:" else if (blocked != null) "rollback stopped, a person is needed:" else switch (code) {
        EXIT_OK => "rolled back",
        EXIT_INCOMPLETE => "rolled back with exceptions",
        else => if (sum.failed > 0) "not all rolled back:" else "rollback interrupted:",
    };
    var at_b: [32]u8 = undefined;
    const at = if (mw.to) |c| std.fmt.bufPrint(&at_b, " to checkpoint {d}", .{c.n}) catch "" else "";
    const sumline = std.fmt.allocPrint(a, "{s} {s}{s}: {d} step{s} done, {d} already done, {d} skipped, {d} failed; {d} path{s} verified{s}", .{
        word,                 control.shortId(id), at, sum.ran, plural(sum.ran), sum.done, sum.skipped, sum.failed, verified, plural(verified),
        if (mism.items.len > 0) std.fmt.allocPrint(a, ", {d} mismatch{s}", .{ mism.items.len, if (mism.items.len == 1) "" else "es" }) catch "" else "",
    }) catch "";
    // Unattended: the summary where the first line went (not `wall`).
    if (o.unattended != null) announce(a, envp, std.fmt.allocPrint(a, "hostgraph: {s} (unattended; hostgraph show {s})", .{ sumline, control.shortId(rtx.id) }) catch sumline, false);
    // The .debs of the package versions this rollback took away (D24): a
    // rollback of this rollback takes their files from them. After every
    // step, the marker's removal and the report (a download must not delay
    // the rollback a deadline waits for); at boot from apt's cache only.
    // Decided under dpkg's locks; then, unless `recover` holds the state
    // dir's lock for its other rollbacks, both locks are released before
    // the keep: a person's apt or dpkg, and another rollback, need not
    // wait for a download (`keeping` marks it meanwhile).
    const keep_now = pk != null and code != EXIT_ERROR and not_made == null and blocked == null;
    const need: []const txpkg.Need = if (keep_now) keepNeed(gpa, a, &lg, rtx.dir) else &.{};
    var keep_txt: std.ArrayList(u8) = .empty;
    var keeping = false;
    if (need.len > 0 and !o.resume_only and o.boot == .none) {
        keeping = writeKeeping(a, rtx.dir);
        if (keeping) {
            if (locks) |*l| l.deinit();
            locks = null;
            sys.flock(lockfd, sys.LOCK_UN) catch {};
        }
    }
    defer if (keeping) {
        const kp = std.fmt.allocPrintSentinel(a, "{s}/keeping", .{rtx.dir}, 0) catch "";
        if (kp.len > 0) sys.unlinkat(sys.AT_FDCWD, kp, 0) catch {};
    };
    if (code == EXIT_ERROR) if (r.failure) |f| o.ran.?.why.set(f);
    if (o.json) {
        if (need.len > 0) {
            keepTaken(a, &mw, rtx.dir, need, at_boot, o.test_apt_config, false, &keep_txt);
            mw.write();
        }
        emitJson(a, m, p, r.status, id, rtx.id, 0, verified, mism.items, mw.packages, mw.units, mw.sysctl, mw.network, code);
        return code;
    }
    var txt: std.ArrayList(u8) = .empty;
    if (o.verbose) {
        planmod.body(&txt, a, m, p, r.status, r.zone) catch {};
    } else planmod.problems(&txt, a, m, p, r.status, r.zone) catch {};
    out(txt.items);
    var ln_txt: std.ArrayList(u8) = .empty;
    planmod.linkNotes(&ln_txt, a, link_notes) catch {};
    noCopies(&ln_txt, a, r, &lg);
    out(ln_txt.items);
    for (mism.items) |x| out(std.fmt.allocPrint(a, "verify: {s}: {s}\n", .{ x.path, x.why }) catch "");
    out(pkg_txt.items);
    out(net_txt.items);
    out(units_txt.items);
    out(sysctl_txt.items);
    out(boot_line);
    out(std.fmt.allocPrint(a, "{s}\nrollback transaction {s} (hostgraph show {s})\n", .{ sumline, rtx.id, control.shortId(rtx.id) }) catch "");
    if (code == EXIT_ERROR) {
        var ta: [32]u8 = undefined;
        const targ = if (mw.to) |c| std.fmt.bufPrint(&ta, " --to {d}", .{c.n}) catch "" else "";
        if (changedSomething(a, o.state_dir, rtx.id))
            out(std.fmt.allocPrint(a, "{s}\nrun 'hostgraph rollback {s}{s}' again, or 'hostgraph recover', to resume\n", .{ r.failure orelse "", control.shortId(id), targ }) catch "")
        else
            out(std.fmt.allocPrint(a, "{s}\nnothing was changed; 'hostgraph rollback {s}{s}' starts again\n", .{ r.failure orelse "", control.shortId(id), targ }) catch "");
    }
    if (need.len > 0) {
        keepTaken(a, &mw, rtx.dir, need, at_boot, o.test_apt_config, true, &keep_txt);
        mw.write();
        out(keep_txt.items);
    }
    return code;
}

/// Write `rollback.sh` into transaction `id`'s directory (0700, atomic):
/// its rollback plan as a script that needs no Hostgraph (invariant 4);
/// and for each checkpoint N, `rollback-to-N.sh`, the plan back to it
/// (`rollback.sh --to N` runs it). Returns rollback.sh's path. Sessions
/// call it when they end; `rollback TX --script` writes them again (a
/// crashed session has none).
pub fn writeScript(gpa: std.mem.Allocator, state_dir: []const u8, id: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const txdir = try std.fmt.allocPrint(a, "{s}/tx/{s}", .{ state_dir, id });
    const meta_bytes = try view.readAll(a, try std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}), 64 << 20);
    const ev_bytes = try view.mapLog(a, try std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}));
    const dz = try a.dupeSentinel(u8, txdir, 0);
    const dirfd = try sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(dirfd);
    const cps = blk: {
        const m = try model.load(gpa, meta_bytes, ev_bytes);
        defer m.deinit();
        const p = try planmod.plan(m, .{ .ext = debs.readExt(a, m.meta) });
        try writeScriptFile(gpa, dirfd, "rollback.sh", m, p, ".", txdir);
        break :blk try a.dupe(model.Checkpoint, m.checkpoints.items);
    };
    for (cps) |c| {
        const m = try model.loadRange(gpa, meta_bytes, ev_bytes, .{ .after = c.seq });
        defer m.deinit();
        const p = try planmod.plan(m, .{ .ext = debs.readExt(a, m.meta) });
        try writeScriptFile(gpa, dirfd, try std.fmt.allocPrint(a, "rollback-to-{d}.sh", .{c.n}), m, p, ".", txdir);
    }
    try sys.fsync(dirfd);
    return gpa.dupe(u8, try std.fmt.allocPrint(a, "{s}/rollback.sh", .{txdir}));
}

fn ownScriptPath(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{s}/tx/{s}/rollback.sh", .{ state_dir, rid });
}

/// writeOwnScript for a full rollback that has not planned yet, from the
/// session's log on disk (finished, or its boot is over).
fn writePlanScript(gpa: std.mem.Allocator, a: std.mem.Allocator, dirfd: sys.fd_t, state_dir: []const u8, id: []const u8) !void {
    const txdir = try std.fmt.allocPrint(a, "{s}/tx/{s}", .{ state_dir, id });
    const meta_bytes = try view.readAll(a, try std.fmt.allocPrint(a, "{s}/meta.json", .{txdir}), 64 << 20);
    const ev_bytes = try view.mapLog(a, try std.fmt.allocPrint(a, "{s}/events.jsonl", .{txdir}));
    const m = try model.load(gpa, meta_bytes, ev_bytes);
    defer m.deinit();
    const p = try planmod.plan(m, .{ .ext = debs.readExt(a, m.meta) });
    try writeOwnScript(gpa, a, dirfd, m, p, id);
}

/// Every rollback writes its own rollback.sh, from its own plan, into its
/// transaction directory, before its marker names it; the saved originals
/// stay in the session's (`../TXID`).
fn writeOwnScript(gpa: std.mem.Allocator, a: std.mem.Allocator, dirfd: sys.fd_t, m: *const model.Model, p: planmod.Plan, id: []const u8) !void {
    try writeScriptFile(gpa, dirfd, "rollback.sh", m, p, try std.fmt.allocPrint(a, "../{s}", .{id}), try std.fmt.allocPrint(a, "{s}/tx/{s}", .{ m.state_dir, id }));
    try sys.fsync(dirfd);
}

/// One script, written to `name`.tmp, synced, renamed (the directory is
/// the caller's to sync).
fn writeScriptFile(gpa: std.mem.Allocator, dirfd: sys.fd_t, name: []const u8, m: *const model.Model, p: planmod.Plan, blobs: []const u8, txdir: []const u8) !void {
    var arena = BigArena.init(gpa);
    defer arena.deinit();
    const ev = view.mapLog(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "{s}/events.jsonl", .{txdir})) catch "";
    const net = netrb.scriptData(arena.allocator(), m, txdir, ev);
    // The network actions' inputs, next to the script (net/NAME-N.txt).
    for (net.acts, 0..) |x, i| {
        if (x.input.len == 0) continue;
        _ = sys.mkdirat(dirfd, "net", 0o700) catch {};
        var ib: [128]u8 = undefined;
        const iz = sys.bufPrintZ(&ib, "net/{s}-{d}.txt", .{ name, i });
        // Temp and rename: session end and a rollback may write it at once.
        var itb: [160]u8 = undefined;
        const itz = sys.bufPrintZ(&itb, "net/{s}-{d}.txt.{d}.tmp", .{ name, i, sys.getpid() });
        {
            const fd = try sys.openat(dirfd, itz, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0o600);
            defer sys.close(fd);
            try sys.writeAll(fd, x.input);
            try sys.fsync(fd);
        }
        try sys.renameat(dirfd, itz, dirfd, iz);
    }
    if (sys.openat(dirfd, "net", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0)) |nd| {
        sys.fsync(nd) catch {};
        sys.close(nd);
    } else |_| {}
    // The package part's paths (an unattended --pending run, D17).
    var pkp: ?std.StringHashMapUnmanaged(void) = null;
    var pko: []const pkgrb.Owned = &.{};
    if (pkgend.analyze(arena.allocator(), m, txdir) catch null) |pk| if (pk.changes) |ch| {
        const at = try pkgrb.stepPaths(arena.allocator(), p);
        pkp = pkgrb.ownedPaths(arena.allocator(), m, txdir, ch, &at);
        pko = pkgrb.ownedEach(arena.allocator(), m, txdir, ch, &at);
    };
    // What the script judges the session's objects by.
    const whole: ?*model.Model = if (m.range.after == null and m.range.until == null and m.from == null) null else try model.load(gpa, try view.readAll(arena.allocator(), try std.fmt.allocPrint(arena.allocator(), "{s}/meta.json", .{txdir}), 64 << 20), ev);
    defer if (whole) |x| x.deinit();
    var nb: [64]u8 = undefined;
    var tb: [96]u8 = undefined;
    const nz = sys.bufPrintZ(&nb, "{s}", .{name});
    // This process's temp: session end and a rollback may write at once.
    const tz_ = sys.bufPrintZ(&tb, "{s}.{d}.tmp", .{ name, sys.getpid() });
    {
        var fd = try sys.openat(dirfd, tz_, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0o700);
        defer sys.close(fd);
        _ = try script.render(gpa, m, p, .{
            .sink = .{ .ctx = &fd, .write = struct {
                fn f(ctx: *anyopaque, text: []const u8) anyerror!void {
                    try sys.writeAll(@as(*sys.fd_t, @ptrCast(@alignCast(ctx))).*, text);
                }
            }.f },
            .whole = whole,
            .pkg_paths = if (pkp) |*x| x else null,
            .pkg_owned = pko,
            .version = session.VERSION,
            .window_ns = exec.ctimeWindow(exec.recordedResolution(m) orelse sys.coarseResolutionNs()),
            .name = name,
            .blobs = blobs,
            .units = unitsrb.scriptUnits(arena.allocator(), m, p, txdir),
            .sysctl = sysctlrb.scriptData(arena.allocator(), m, txdir),
            .net = net,
        });
        try sys.fsync(fd);
    }
    try sys.fchmodat(dirfd, tz_, 0o700);
    try sys.renameat(dirfd, tz_, dirfd, nz);
}

/// Continue an interrupted rollback's log: the next seq after its last
/// event; which steps it acted on and which it finished (`rb_done`); and
/// its temp files that never got renamed into place, removed (logged).
fn resumeLog(a: std.mem.Allocator, r: *exec.Run, lg: *exec.Log, w: *writer_mod.Writer, log_bytes: []const u8) !void {
    const J = @import("../view/jsonread.zig");
    const n = r.p.steps.len;
    const Temp = struct { path: []const u8, step: usize, dir: bool };
    var temps: std.ArrayList(Temp) = .empty;
    var it = std.mem.splitScalar(u8, log_bytes, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const v = J.parseLazy(a, line) catch continue;
        if (Value.int(v.get("seq"))) |sq| w.next_seq = @as(u64, @intCast(sq)) + 1;
        const op = Value.str(v.get("op")) orelse continue;
        // Directory times the earlier run recorded (the first record wins),
        // and where its moves took them.
        if (Value.str(v.get("path"))) |path| {
            if (v.get("parent_before")) |pb| try keepRecorded(a, lg, std.fs.path.dirname(path) orelse "/", pb);
            if (Value.str(v.get("to"))) |to| {
                if (v.get("to_parent_before")) |pb| try keepRecorded(a, lg, std.fs.path.dirname(to) orelse "/", pb);
                if (std.mem.eql(u8, op, "rename")) try lg.rebaseKept(path, to, Value.boolean(v.get("exchange")));
            }
        }
        const st = Value.int(v.get("rb_step")) orelse {
            // An enablement link a boot part removed or made as a file, or
            // its directory (units.rb.linkFiles): its `final` comes at the
            // end too, and this run made a change.
            if (std.mem.eql(u8, op, "unlink") or std.mem.eql(u8, op, "symlink") or std.mem.eql(u8, op, "mkdir")) if (Value.str(v.get("path"))) |path| try lg.touch(path);
            continue;
        };
        if (st < 0 or st >= n) continue;
        const i: usize = @intCast(st);
        if (!noAction(op)) {
            const path = Value.str(v.get("path")) orelse continue;
            // Its paths get `final` events at the end of this run too (a
            // later rollback of a checkpoint before reads them).
            try lg.touch(path);
            if (Value.str(v.get("to"))) |to| try lg.touch(to);
            if (std.mem.eql(u8, op, "uncaptured") and !std.mem.eql(u8, Value.str(v.get("for")) orelse "", "setattr")) try lg.no_copy.put(a, path, .{ .why = Value.str(v.get("reason")) orelse "?", .step = i });
            const temp = std.mem.startsWith(u8, std.fs.path.basename(path), ".hostgraph-rb-");
            if (temp and (std.mem.eql(u8, op, "create") or std.mem.eql(u8, op, "mkdir") or std.mem.eql(u8, op, "symlink") or std.mem.eql(u8, op, "link")))
                try temps.append(a, .{ .path = path, .step = i, .dir = std.mem.eql(u8, op, "mkdir") });
        }
    }
    r.acted = try loggedSteps(a, n, log_bytes, .acted);
    r.done_logged = try loggedSteps(a, n, log_bytes, .finished);
    r.log = lg;
    // A temp file still there was never renamed into place: its step
    // starts over with a new one.
    for (temps.items) |t| r.removeLeftover(t.step, t.path, t.dir) catch |e| if (e != error.Action) return e;
    r.failure = null;
}

/// What the rollback overwrote or removed without a copy, in all its runs.
fn noCopies(txt: *std.ArrayList(u8), a: std.mem.Allocator, r: *const exec.Run, lg: *const exec.Log) void {
    for (lg.no_copy.keys(), lg.no_copy.values()) |path, x| if (r.status[x.step].tag == .ran or r.status[x.step].tag == .forced)
        txt.print(a, "no copy of {s} was made ({s}): a rollback of this rollback cannot bring it back\n", .{ path, x.why }) catch {};
}

/// Steps failed, or what they left is not on disk: exit 1, also when the
/// rest was done.
fn stepsFailed(a: std.mem.Allocator, r: *exec.Run) bool {
    var n: usize = 0;
    for (r.status) |s| n += @intFromBool(s.tag == .failed);
    if (n == 0) return r.failure != null;
    if (r.failure == null) r.failure = std.fmt.allocPrint(a, "{d} step{s} failed; what depends on {s} is not done, the rest is", .{ n, plural(n), if (n == 1) "it" else "them" }) catch "a step failed";
    return true;
}

/// The steps the interrupted run with the log `log_bytes` acted on, as
/// `resumeLog` finds them, or finished (`rb_done`). At boot not those a boot
/// part finished: what the boot writes over them goes back again (R2').
fn loggedSteps(a: std.mem.Allocator, n: usize, log_bytes: []const u8, what: enum { acted, wrote, finished, finished_boot }) ![]bool {
    const hit = try a.alloc(bool, n);
    @memset(hit, false);
    var it = std.mem.splitScalar(u8, log_bytes, '\n');
    while (it.next()) |line| {
        const v = @import("../view/jsonread.zig").parseLazy(a, line) catch continue;
        const i = Value.int(v.get("rb_step")) orelse continue;
        const op = Value.str(v.get("op")) orelse continue;
        if (i < 0 or i >= n) continue;
        if (what == .acted) {
            if (!noAction(op)) hit[@intCast(i)] = true;
        } else if (what == .wrote) {
            if (std.mem.eql(u8, op, "write")) hit[@intCast(i)] = true;
        } else if (std.mem.eql(u8, op, "rb_done")) hit[@intCast(i)] = what == .finished or v.get("via") == null;
    }
    return hit;
}

fn noAction(op: []const u8) bool {
    for ([_][]const u8{ "rb_done", "rb_skipped", "identity", "final" }) |x| if (std.mem.eql(u8, op, x)) return true;
    return false;
}

/// A `parent_before` of an earlier run's log into `lg.kept`.
fn keepRecorded(a: std.mem.Allocator, lg: *exec.Log, dir: []const u8, pb: Value) !void {
    _ = a;
    if (!pb.isObject()) return;
    const idv = pb.get("id") orelse return;
    const dev = Value.str(idv.get("dev")) orelse return;
    const colon = std.mem.findScalar(u8, dev, ':') orelse return;
    const maj = std.fmt.parseInt(u64, dev[0..colon], 10) catch return;
    const min = std.fmt.parseInt(u64, dev[colon + 1 ..], 10) catch return;
    const ino: u64 = @intCast(Value.int(idv.get("ino")) orelse return);
    const at = parseEvTime(Value.str(pb.get("atime")) orelse return) orelse return;
    const mt = parseEvTime(Value.str(pb.get("mtime")) orelse return) orelse return;
    _ = try lg.keep(dir, .{ (maj << 32) | min, ino }, at, mt);
}

fn parseEvTime(x: []const u8) ?event.Time {
    const dot = std.mem.findScalar(u8, x, '.') orelse return null;
    return .{
        .sec = std.fmt.parseInt(i64, x[0..dot], 10) catch return null,
        .nsec = std.fmt.parseInt(u32, x[dot + 1 ..], 10) catch return null,
    };
}

/// The marker of a running rollback in PENDING_DIR: plain `key=value`
/// lines, so the boot unit's fallback can read it with sed.
fn writeMarker(a: std.mem.Allocator, rid: []const u8, id: []const u8, state_dir: []const u8, mode: exec.Mode, sh_path: []const u8, to: ?model.Checkpoint, ur: ?unattended.Reason) !void {
    if (std.mem.findAny(u8, state_dir, "\n") != null) return error.Sys;
    txmod.mkdirP(PENDING_DIR, 0o700) catch return error.Sys;
    var to_n: [16]u8 = undefined;
    // `unattended=REASON` (D17): rollback.sh --pending forces access
    // objects and leaves the package part when it must, as the binary.
    const body = try std.fmt.allocPrint(a, "v=1\nrollback={s}\nrolls_back={s}\nstate_dir={s}\nconflicts={s}\nto={s}\nrollback_sh={s}\n{s}{s}{s}", .{
        rid, id, state_dir, @tagName(mode), if (to) |c| std.fmt.bufPrint(&to_n, "{d}", .{c.n}) catch "" else "", sh_path,
        if (ur != null) "unattended=" else "", if (ur) |u| u.name() else "", if (ur != null) "\n" else "",
    });
    const dirfd = try sys.open(PENDING_DIR, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(dirfd);
    const tmp = try std.fmt.allocPrintSentinel(a, ".{s}.tmp", .{rid}, 0);
    const name = try a.dupeSentinel(u8, rid, 0);
    const fd = try sys.openat(dirfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600);
    {
        defer sys.close(fd);
        try sys.writeAll(fd, body);
        try sys.fsync(fd);
    }
    try sys.renameat(dirfd, tmp, dirfd, name);
    try sys.fsync(dirfd);
    const parent = try sys.open("/var/lib/hostgraph", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(parent);
    try sys.fsync(parent);
}

/// `<rollback txdir>/needs_person` (as rollback.sh's pending_exit writes
/// it), durable; false if it could not be written.
/// The early part's deadline passed before any step ran: nothing was
/// changed, the late part does all of it. The attempt's outcome is the
/// timeout, so the next boot does not try it early again.
fn earlyOutOfTime(a: std.mem.Allocator, o: Opts, id: []const u8, where: []const u8) u8 {
    if (o.early_rid) |rid| {
        var bb: [64]u8 = undefined;
        const prev = bootsplit.parseAttempt(readTxFile(a, o.state_dir, rid, "early") orelse "") orelse bootsplit.Attempt{ .boot = bootId(&bb) };
        _ = writeAttempt(a, o.state_dir, rid, .{ .boot = prev.boot, .starts = prev.starts, .outcome = .timeout });
    }
    out(std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: the early part's time ran out {s}; nothing was changed; {s} runs it (not retried early at the next boot)\n", .{ control.shortId(id), where, LATE_UNIT }) catch "");
    return EXIT_ERROR;
}

/// The end of the boot split's early part (R1): the file plan and the
/// links ran (or its deadline passed). Its mark (`files_done`: this
/// boot, CLOCK_MONOTONIC now) when the plan finished; the attempt's
/// outcome. Nothing is finalized: no `final` events, the marker stays.
/// When everything is back, nothing is left for the late part (no
/// package file from a kept .deb) and a file changed in this boot, it wants a reboot
/// (`recover` requests it, R2); else the late part resumes the same
/// rollback.
fn earlyEnd(a: std.mem.Allocator, o: Opts, mw: *MetaW, p: planmod.Plan, r: *exec.Run, up: *unitsrb.Prep, id: []const u8, rid: []const u8, code0: u8, ext_left: bool) u8 {
    var code = code0;
    var bb: [64]u8 = undefined;
    const boot = std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &bb) catch "", "\n");
    var tb: [24]u8 = undefined;
    if (code == EXIT_OK and !r.timed_out) {
        const body = bootsplit.formatFilesDone(a, .{ .boot = boot, .mono_ns = stats_mod.monoNs() }, nowTs(&tb)) catch "";
        if (!writeTxFile(a, o.state_dir, rid, "files_done", body)) sys.stderrPrint("hostgraph: cannot write {s}/tx/{s}/files_done (errno {d})\n", .{ o.state_dir, rid, sys.last_errno });
        // Test only: between the parts (files_done durable), once.
        if (o.test_boot_crash) |x| if (bootCrashOf(x)) |bc| if (bc.point == .between) {
            if (std.fmt.allocPrintSentinel(a, "{s}/tx/{s}/" ++ BOOT_CRASH_MARK, .{ o.state_dir, rid }, 0)) |mk| exec.bootCrashOnce(mk, "between the parts") else |_| {}
        };
    }
    var sum = MetaW.Summary{ .steps = p.steps.len, .ran = 0, .done = 0, .skipped = 0, .failed = 0, .verified = 0, .mismatches = 0 };
    var todo: usize = 0;
    for (r.status) |s| switch (s.tag) {
        .ran, .forced => sum.ran += 1,
        .done => sum.done += 1,
        .skipped, .conflict => sum.skipped += 1,
        .failed => sum.failed += 1,
        .todo => todo += 1,
    };
    // R5, as far as the early part can tell: the file plan finished, no
    // step failed, no package file from a kept .deb waits for the late
    // part (D24).
    var why_late: ?[]const u8 = null;
    var mism: std.ArrayList(exec.Run.Mismatch) = .empty;
    var nver: usize = 0;
    if (code != EXIT_OK or r.timed_out) {
        why_late = "the file plan did not finish";
    } else if (ext_left) {
        why_late = "package files from kept .debs are put back in the late part";
    } else {
        nver = r.verify(&mism) catch 0;
        why_late = blockWhy(a, r, up);
    }
    const stepped = steppedIn(a, o.state_dir, rid, boot);
    const rule = bootsplit.rebootRule(readRebooted(a, o.state_dir, rid), boot, stepped);
    var wants = false;
    if (rule == .reboot and why_late == null and !up.same_boot) {
        if (passphraseWhy(a)) |why| why_late = why else wants = true;
    }
    if (o.boot_out) |bo| {
        bo.wants = wants;
        bo.needs_late = (stepped or ext_left) and !wants and !up.same_boot;
    }
    sum.verified = nver;
    sum.mismatches = mism.items.len;
    mw.summary = sum;
    mw.plan = p;
    mw.step_status = r.status;
    mw.units = unitsJson(a, up);
    if (wants) mw.reboot_state = "wanted";
    // rb_done and the other group-committed events of this part.
    if (mw.lg) |l| l.w.flush();
    mw.status = "interrupted";
    mw.exit_code = code;
    mw.write();
    // The attempt's outcome (bootsplit.decide reads it at the next boot).
    const prev = bootsplit.parseAttempt(readTxFile(a, o.state_dir, rid, "early") orelse "") orelse bootsplit.Attempt{ .boot = boot };
    _ = writeAttempt(a, o.state_dir, rid, .{ .boot = boot, .starts = prev.starts, .outcome = if (r.timed_out) .timeout else .done });
    var units_txt: std.ArrayList(u8) = .empty;
    unitsrb.resultText(up, &units_txt);
    var txt: std.ArrayList(u8) = .empty;
    planmod.problems(&txt, a, r.m, p, r.status, r.zone) catch {};
    noCopies(&txt, a, r, mw.lg.?);
    for (mism.items) |mm| txt.print(a, "verify: {s}: {s}\n", .{ mm.path, mm.why }) catch {};
    out(txt.items);
    out(units_txt.items);
    if (r.timed_out) {
        out(std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: the early part's time ran out at step {d} of {d}; {s} finishes it (not retried early at the next boot)\n", .{ control.shortId(id), p.steps.len - todo + 1, p.steps.len, LATE_UNIT }) catch "");
    } else if (code == EXIT_OK) {
        const next = if (wants)
            "the files are back: the machine reboots, so the boot starts from them"
        else if (!stepped)
            "nothing changed in this boot"
        else
            why_late orelse "the late part finishes it";
        out(std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: early part done: {d} step{s} done, {d} already done, {d} skipped; {s}; {s} finishes it\n", .{ control.shortId(id), sum.ran, plural(sum.ran), sum.done, sum.skipped, next, if (wants) "the late part after the reboot" else LATE_UNIT }) catch "");
    } else {
        out(std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: early part stopped: {s}; {s} resumes it\n", .{ control.shortId(id), r.failure orelse "an error", LATE_UNIT }) catch "");
        code = EXIT_ERROR;
    }
    return code;
}

/// The late part wants the reboot (R2'): everything this boot can do
/// is done (files, links, reinstalls, the dpkg checks), the machine is
/// known to come back by itself (R5). The report so far; the rollback
/// stays pending (the late part after the reboot finishes it: the dpkg
/// checks and the report); `recover` writes the `rebooted` mark and
/// requests the reboot.
fn lateReboot(a: std.mem.Allocator, mw: *MetaW, m: *model.Model, p: planmod.Plan, r: *exec.Run, id: []const u8, mism: []const exec.Run.Mismatch, texts: []const []const u8) u8 {
    mw.reboot_state = "wanted";
    if (mw.lg) |l| l.w.flush();
    mw.status = "interrupted";
    mw.exit_code = EXIT_OK;
    mw.write();
    var txt: std.ArrayList(u8) = .empty;
    planmod.problems(&txt, a, m, p, r.status, r.zone) catch {};
    noCopies(&txt, a, r, mw.lg.?);
    out(txt.items);
    for (mism) |x| out(std.fmt.allocPrint(a, "verify: {s}: {s}\n", .{ x.path, x.why }) catch "");
    for (texts) |t| out(t);
    out(std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: the files are back; this boot started before they were: the machine reboots, and the late part after it finishes the rollback\n", .{control.shortId(id)}) catch "");
    return EXIT_REBOOT;
}

/// R5: why a reboot would not finish the rollback (null: it would).
/// Only errors: a step not run or failed, an enablement link that could
/// not be changed, a failed reinstall. A skipped conflict, a difference
/// the verification found or the dpkg checks do not block it: the boot
/// after the reboot starts from exactly the files a person's power cycle
/// would boot (D17 already forces what the boot needs before sshd).
fn blockWhy(a: std.mem.Allocator, r: *const exec.Run, up: *const unitsrb.Prep) ?[]const u8 {
    var failed: usize = 0;
    var first: []const u8 = "";
    var todo: usize = 0;
    for (r.p.steps, r.status) |s, st| switch (st.tag) {
        .failed => {
            if (failed == 0) first = std.fmt.allocPrint(a, "{s}: {s}", .{ s.path, st.why }) catch s.path;
            failed += 1;
        },
        .todo => todo += 1,
        else => {},
    };
    if (failed > 0) return std.fmt.allocPrint(a, "{d} file step{s} failed ({s})", .{ failed, plural(failed), first }) catch "a file step failed";
    if (todo > 0) return "the file plan did not finish";
    for (up.results.items) |x| if (x.outcome == .failed)
        return std.fmt.allocPrint(a, "the enablement of {s} was not put back ({s})", .{ x.unit, x.detail }) catch "an enablement link was not put back";
    return null;
}

/// R5's second half: a disk that waits for a typed passphrase at boot,
/// from the restored /etc/crypttab and the kernel command line
/// (bootsplit.needsPassphrase); null: none.
/// Failpoint `boot-passphrase` (test only): set by a run that has it,
/// read by `recover`'s reboot decision in the same process.
var test_passphrase = false;

pub fn passphraseWhy(a: std.mem.Allocator) ?[]const u8 {
    if (test_passphrase) return "test: a disk waits for a typed passphrase (failpoint boot-passphrase)";
    const buf = a.alloc(u8, 256) catch return "out of memory";
    var cb: [4096]u8 = undefined;
    const cmdline = sys.readFile("/proc/cmdline", &cb) catch "";
    var ct: ?[]const u8 = null;
    if (view.readAll(a, "/etc/crypttab", 1 << 20)) |b| {
        ct = b;
    } else |_| if (own.exists("/etc/crypttab")) return "/etc/crypttab cannot be read";
    return bootsplit.needsPassphrase(ct, cmdline, &pathExists, buf);
}

/// `hostgraph _crypttab FILE CMDLINE` (test only): `ok`, or `ask: WHY`;
/// `_crypttab --cases`: the shared cases (bootsplit.crypttab_cases).
pub fn crypttabMain(gpa: std.mem.Allocator, args: []const [*:0]const u8) u8 {
    if (args.len == 1 and std.mem.eql(u8, std.mem.span(args[0]), "--cases")) {
        out(bootsplit.crypttab_cases);
        return EXIT_OK;
    }
    if (args.len != 2) return EXIT_USAGE;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const f = std.mem.span(args[0]);
    var ct: ?[]const u8 = null;
    if (view.readAll(a, f, 1 << 20)) |b| {
        ct = b;
    } else |_| if (pathExists(f)) {
        out("ask: cannot be read\n");
        return EXIT_OK;
    }
    var buf: [256]u8 = undefined;
    if (bootsplit.needsPassphrase(ct, std.mem.span(args[1]), &pathExists, &buf)) |why| {
        out(std.fmt.allocPrint(a, "ask: {s}\n", .{why}) catch "ask\n");
    } else out("ok\n");
    return EXIT_OK;
}

fn pathExists(p: []const u8) bool {
    var pb: [4096]u8 = undefined;
    const z = sys.bufPrintZ(&pb, "{s}", .{p});
    var st: sys.Statx = undefined;
    sys.statx(sys.AT_FDCWD, z, 0, &st) catch return false;
    return true;
}

/// What the boot set up from the files this rollback put back, for the
/// report (bootsplit.bootReaders on the plan's paths that ran).
fn bootReadersText(a: std.mem.Allocator, p: planmod.Plan, r: *const exec.Run, services: bool) ?[]const u8 {
    var paths: std.ArrayList([]const u8) = .empty;
    for (p.steps, r.status) |s, st| {
        if (s.kind == .times) continue;
        switch (st.tag) {
            .ran, .forced, .done => {},
            else => continue,
        }
        paths.append(a, s.path) catch {};
        if (s.from) |f| paths.append(a, f) catch {};
    }
    return bootsplit.bootReaders(a, paths.items, services) catch "the state the boot set up";
}

/// `needs_person` for a reboot not made (R5): `reason=reboot`, the boot
/// it applies to and why. `list` shows it while that boot runs; once the
/// host rebooted, the reboot it asked for happened.
/// `needs_person` with a reason (docs/rollback.md -> Stops and the
/// marker): `reboot` (R5, the marker stays: a reboot completes it),
/// `failed` (a failed reinstall: continued by a person), `limit` (R2':
/// changed again after both reboots).
fn writeNeedsPersonWhy(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, reason: []const u8, boot: []const u8, why: []const u8) bool {
    const now = sys.clockRealtime();
    var tb: [24]u8 = undefined;
    const one = a.dupe(u8, why) catch return false;
    for (one) |*c| if (c.* == '\n') {
        c.* = ' ';
    };
    const body = std.fmt.allocPrint(a, "v=1\nby=hostgraph\nreason={s}\nboot={s}\nwhy={s}\nat={s}\n", .{ reason, boot, one, json.formatTs(&tb, now.sec, now.nsec) }) catch return false;
    return writeTxFile(a, state_dir, rid, "needs_person", body);
}

/// `SOCKET,SERVICE` of `--test-ssh-units`.
fn parseTestSsh(x: []const u8) ?pathclass.TestSsh {
    const c = std.mem.findScalar(u8, x, ',') orelse return null;
    const so = x[0..c];
    const sv = x[c + 1 ..];
    if (!std.mem.endsWith(u8, so, ".socket") or !std.mem.endsWith(u8, sv, ".service")) return null;
    if (std.mem.findAny(u8, x, "/ \n") != null) return null;
    return .{ .socket = so, .service = sv };
}

/// A small file in a rollback's transaction directory, durable (temp
/// name, fsync, rename, fsync of the directory). False: not written, or
/// it may be gone after a crash.
fn writeTxFile(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, name: []const u8, body: []const u8) bool {
    const dz = std.fmt.allocPrintSentinel(a, "{s}/tx/{s}", .{ state_dir, rid }, 0) catch return false;
    const dfd = sys.open(dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return false;
    defer sys.close(dfd);
    const tmp = std.fmt.allocPrintSentinel(a, ".{s}.tmp", .{name}, 0) catch return false;
    const nz = a.dupeSentinel(u8, name, 0) catch return false;
    const fd = sys.openat(dfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return false;
    {
        defer sys.close(fd);
        sys.writeAll(fd, body) catch return false;
        sys.fsync(fd) catch return false;
    }
    sys.renameat(dfd, tmp, dfd, nz) catch return false;
    sys.fsync(dfd) catch return false;
    return true;
}

fn txFile(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, name: []const u8) own.Answer([]const u8) {
    return own.read(a, std.fmt.allocPrint(a, "{s}/tx/{s}/{s}", .{ state_dir, rid, name }) catch return .{ .err = "out of memory" }, 1 << 16);
}

fn readTxFile(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, name: []const u8) ?[]const u8 {
    return txFile(a, state_dir, rid, name).orNull();
}

fn nowTs(buf: *[24]u8) []const u8 {
    const now = sys.clockRealtime();
    return json.formatTs(buf, now.sec, now.nsec);
}

/// The early part's SIGTERM (phase 3 step 5): systemd's start timeout of
/// the early unit (90 s) ends a part that hangs where its own deadline
/// (75 s) cannot (a hung filesystem, a call that does not return). The
/// handler records `outcome=timeout` in the attempt mark, so the next
/// boot does not run the early part again, and ends the process. A
/// SIGTERM sooner than 80 s after recover started is a shutdown or a
/// person: the mark stays `none` (interrupted, retried once), as after a
/// SIGKILL or a power loss. Raw syscalls and buffers made before the run.
const TermMark = struct {
    armed: bool = false,
    t0: u64 = 0,
    dir: [4096:0]u8 = undefined,
    head: [512]u8 = undefined,
    head_len: usize = 0,
    msg: [512]u8 = undefined,
    msg_len: usize = 0,
};
var term_mark: TermMark = .{};
const TERM_MIN_NS: u64 = 80 * std.time.ns_per_s;

fn armTermMark(state_dir: []const u8, rid: []const u8, boot: []const u8, starts: u32, t0: u64) void {
    const t = &term_mark;
    t.armed = false;
    const d = std.fmt.bufPrint(t.dir[0 .. t.dir.len - 1], "{s}/tx/{s}", .{ state_dir, rid }) catch return;
    t.dir[d.len] = 0;
    const h = std.fmt.bufPrint(&t.head, "v=1\nboot={s}\nstarts={d}\noutcome=timeout\nat=", .{ boot, starts }) catch return;
    t.head_len = h.len;
    const m = std.fmt.bufPrint(&t.msg, "hostgraph: recover: rollback {s}: SIGTERM, the early unit's start timeout: early part stopped (not run early again); {s} resumes it\n", .{ control.shortId(rid), LATE_UNIT }) catch return;
    t.msg_len = m.len;
    t.t0 = t0;
    t.armed = true;
}

fn onTerm(_: i32) callconv(.c) void {
    const t = &term_mark;
    if (t.armed and stats_mod.monoNs() -% t.t0 >= TERM_MIN_NS) blk: {
        var body: [600]u8 = undefined;
        var tb: [24]u8 = undefined;
        const ts = nowTs(&tb);
        if (t.head_len + ts.len + 1 > body.len) break :blk;
        @memcpy(body[0..t.head_len], t.head[0..t.head_len]);
        @memcpy(body[t.head_len..][0..ts.len], ts);
        body[t.head_len + ts.len] = '\n';
        const dfd = sys.open(&t.dir, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch break :blk;
        const fd = sys.openat(dfd, ".early.tmp", sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch break :blk;
        const ok = if (sys.writeAll(fd, body[0 .. t.head_len + ts.len + 1])) |_| (if (sys.fsync(fd)) |_| true else |_| false) else |_| false;
        sys.close(fd);
        if (ok) {
            sys.renameat(dfd, ".early.tmp", dfd, "early") catch {};
            sys.fsync(dfd) catch {};
        }
        sys.close(dfd);
        sys.writeAll(2, t.msg[0..t.msg_len]) catch {};
    }
    sys.exit(143);
}

/// The early part's attempt mark, its outcome now known.
fn writeAttempt(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, x: bootsplit.Attempt) bool {
    var tb: [24]u8 = undefined;
    const body = bootsplit.formatAttempt(a, x, nowTs(&tb)) catch return false;
    return writeTxFile(a, state_dir, rid, "early", body);
}

fn writeNeedsPerson(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, code: u8) bool {
    var tb: [24]u8 = undefined;
    const body = std.fmt.allocPrint(a, "v=1\nby=hostgraph\nexit_code={d}\nat={s}\n", .{ code, nowTs(&tb) }) catch return false;
    return writeTxFile(a, state_dir, rid, "needs_person", body);
}

fn removeMarker(a: std.mem.Allocator, rid: []const u8) void {
    const p = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ PENDING_DIR, rid }, 0) catch return;
    sys.unlinkat(sys.AT_FDCWD, p, 0) catch return;
    const dirfd = sys.open(PENDING_DIR, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(dirfd);
    sys.fsync(dirfd) catch {};
}

const UNIT_PATH = "/etc/systemd/system/hostgraph-recover.service";
const UNIT_WANTS = "/etc/systemd/system/sysinit.target.wants/hostgraph-recover.service";
/// The late part's unit (the boot split, phase 3 step 5).
const LATE_UNIT = "hostgraph-recover-late.service";
const LATE_PATH = "/etc/systemd/system/" ++ LATE_UNIT;
const LATE_WANTS = "/etc/systemd/system/multi-user.target.wants/" ++ LATE_UNIT;

/// The boot unit's own copy of the binary (phase 3 step 2): rollbacks at
/// boot do not depend on the binary that started them still being there.
pub const COPY_DIR = "/var/lib/hostgraph/bin";
pub const COPY = COPY_DIR ++ "/hostgraph";

/// The boot unit (D7). It runs the first of the copy (COPY) and the binary
/// that installed it (`bin`) that is executable and answers `--version`,
/// else `rollback.sh --pending` per marker. Null if `bin` cannot be quoted
/// safely in a unit file.
pub fn unitText(a: std.mem.Allocator, bin: []const u8) !?[]const u8 {
    if (std.mem.findAny(u8, bin, "'\"\\$%\n`") != null) return null;
    // `$$` is a literal `$` for systemd. Without a binary the early part
    // does nothing: the late unit runs rollback.sh (it calls systemctl and
    // dpkg, and needs minutes).
    return try std.fmt.allocPrint(a,
        \\# Generated by hostgraph (rollback, phase 2 step 4; its own binary
        \\# copy, phase 3 step 2; the boot split's early part, phase 3 step 5).
        \\# Regenerated when the installing binary moves.
        \\[Unit]
        \\Description=Hostgraph: resume interrupted rollbacks (early part: files)
        \\DefaultDependencies=no
        \\After=local-fs.target
        \\# Restored files are in place before the units of sysinit.target
        \\# that read them (sysctl.d, tmpfiles.d) and before the firewall and
        \\# network services; what read them earlier (generators) is why a
        \\# boot in which files changed reboots (docs/rollback.md -> The
        \\# boot split).
        \\Before=sysinit.target shutdown.target systemd-sysctl.service systemd-tmpfiles-setup.service
        \\Before=network-pre.target ufw.service nftables.service netfilter-persistent.service iptables.service ip6tables.service ipset.service
        \\Conflicts=shutdown.target
        \\# A pending rollback, or an armed try of an earlier boot (either).
        \\ConditionDirectoryNotEmpty=|{s}
        \\ConditionDirectoryNotEmpty=|/var/lib/hostgraph/armed
        \\# Boot with hostgraph.norecover on the kernel command line (GRUB: e,
        \\# append it to the linux line) to skip this; the marker stays, run
        \\# 'hostgraph recover' later. docs/rollback.md.
        \\ConditionKernelCommandLine=!hostgraph.norecover
        \\
        \\[Service]
        \\Type=oneshot
        \\# Boot waits for the early part: services must not start on a
        \\# half-restored /etc. It runs the file plan, the enablement links as
        \\# files, with its own deadline (75 s); its only call to systemd is the
        \\# reboot request, once the files are back (one per rollback).
        \\# hostgraph-recover-late.service does the rest. A recovery that hangs
        \\# delays the boot (90 s at most) and never blocks it: sysinit.target
        \\# only wants this unit; an early part that ran out of time is not run
        \\# early again, one killed is retried once at the next boot. Progress
        \\# goes to the console.
        \\TimeoutStartSec=90
        \\TimeoutStopSec=10
        \\StandardOutput=journal+console
        \\StandardError=journal+console
        \\ExecStart=/bin/sh -c 'for B in "{s}" "{s}"; do if [ -x "$$B" ] && "$$B" --version >/dev/null 2>&1; then exec "$$B" recover --boot; fi; done; echo "hostgraph-recover: no hostgraph binary: {s} runs rollback.sh" >&2; exit 0'
        \\
        \\[Install]
        \\WantedBy=sysinit.target
        \\
    , .{ PENDING_DIR, COPY, bin, LATE_UNIT });
}

/// The late part's unit: after `basic.target`, nothing waits for it
/// (`DefaultDependencies=no`: `multi-user.target` does not order itself
/// after it). What the early part left of the files, the reinstalls, the
/// dpkg checks, the reports, the reboot (R2', R3); without a binary,
/// `rollback.sh --pending M --at-boot` for every marker (exit 6: it wants
/// the reboot, its `rebooted` mark written), then the reboot once.
pub fn lateUnitText(a: std.mem.Allocator, bin: []const u8) !?[]const u8 {
    if (std.mem.findAny(u8, bin, "'\"\\$%\n`") != null) return null;
    return try std.fmt.allocPrint(a,
        \\# Generated by hostgraph (the boot split's late part, phase 3 step 5).
        \\# Regenerated when the installing binary moves.
        \\[Unit]
        \\Description=Hostgraph: resume interrupted rollbacks (late part: packages, report)
        \\DefaultDependencies=no
        \\After=basic.target
        \\Before=shutdown.target
        \\Conflicts=shutdown.target
        \\ConditionDirectoryNotEmpty=|{s}
        \\ConditionDirectoryNotEmpty=|/var/lib/hostgraph/armed
        \\ConditionKernelCommandLine=!hostgraph.norecover
        \\
        \\[Service]
        \\Type=oneshot
        \\# Nothing waits for it: reinstalls and rollback.sh (no binary) need
        \\# minutes.
        \\TimeoutStartSec=infinity
        \\TimeoutStopSec=30
        \\StandardOutput=journal+console
        \\StandardError=journal+console
        \\ExecStart=/bin/sh -c 'for B in "{s}" "{s}"; do if [ -x "$$B" ] && "$$B" --version >/dev/null 2>&1; then exec "$$B" recover --late; fi; done; rc=0; rb=0; for m in {s}/*; do [ -f "$$m" ] || continue; s=$$(sed -n "s/^rollback_sh=//p" "$$m"); if [ -f "$$s" ]; then sh "$$s" --pending "$$m" --at-boot; c=$$?; if [ $$c = 6 ]; then rb=1; elif [ $$c != 0 ]; then rc=1; fi; else echo "hostgraph-recover-late: $$m: no hostgraph binary and no rollback.sh" >&2; rc=1; fi; done; if [ $$rb = 1 ]; then if [ $$rc = 0 ]; then echo "hostgraph-recover-late: the files are back: rebooting, so the boot starts from them"; systemctl --no-block start reboot.target --job-mode=replace-irreversibly && exit 0; w="the reboot request failed"; else w="another rollback stopped"; fi; echo "hostgraph: a rollback put the files back, not rebooted: $$w; a person is needed: a reboot completes it" | wall 2>/dev/null; echo "hostgraph-recover-late: not rebooted: $$w; a reboot completes it" >&2; rc=1; fi; exit $$rc'
        \\
        \\[Install]
        \\WantedBy=multi-user.target
        \\
    , .{ PENDING_DIR, COPY, bin, PENDING_DIR });
}

/// Put this binary at COPY for the boot unit (step 2), durably (temp name,
/// fsync, rename, fsync of the directory) before any pending marker. A
/// copy of a newer version is kept unless `explicit` (`recover
/// --install-unit`); the same version with other bytes (a rebuild) is
/// replaced, and so is a copy that is not a root-owned regular file
/// writable only by root. Returns a line to print, or null when nothing
/// changed.
pub fn installCopy(a: std.mem.Allocator, explicit: bool) ?[]const u8 {
    const self_fd = sys.open("/proc/self/exe", sys.O_RDONLY | sys.O_CLOEXEC, 0) catch
        return "hostgraph: boot unit's binary not copied: cannot open this binary";
    defer sys.close(self_fd);
    var sx: sys.Statx = undefined;
    sys.fstatx(self_fd, &sx) catch return "hostgraph: boot unit's binary not copied: cannot stat this binary";
    var cx: sys.Statx = undefined;
    const have = if (sys.statx(sys.AT_FDCWD, COPY, sys.AT_SYMLINK_NOFOLLOW, &cx)) |_| true else |_| false;
    if (have and cx.dev_major == sx.dev_major and cx.dev_minor == sx.dev_minor and cx.ino == sx.ino) return null; // running the copy
    const mine = readFd(a, self_fd, sx.size) catch return "hostgraph: boot unit's binary not copied: cannot read this binary";
    const trusted = have and cx.mode & sys.S_IFMT == sys.S_IFREG and cx.uid == 0 and cx.mode & 0o022 == 0;
    if (trusted) {
        const theirs = view.readAll(a, COPY, 1 << 30) catch "";
        if (std.mem.eql(u8, theirs, mine)) return null;
        if (!explicit) if (versionmod.fromBinary(theirs)) |cv| if (versionmod.order(versionmod.version, cv) == .lt)
            return std.fmt.allocPrint(a, "hostgraph: kept {s} ({s}, newer than this binary's {s}; `hostgraph recover --install-unit` replaces it)", .{ COPY, cv, versionmod.version }) catch null;
    }
    writeCopy(mine) catch return std.fmt.allocPrint(a, "hostgraph: cannot copy this binary to {s} (errno {d}); the boot unit falls back to this binary's path, then rollback.sh", .{ COPY, sys.last_errno }) catch null;
    return std.fmt.allocPrint(a, "hostgraph: copied this binary ({s}) to {s} for the boot unit", .{ versionmod.version, COPY }) catch null;
}

fn readFd(a: std.mem.Allocator, fd: sys.fd_t, size: u64) ![]u8 {
    if (size > 1 << 30) return error.TooLarge;
    const buf = try a.alloc(u8, @intCast(size));
    var n: usize = 0;
    while (n < buf.len) {
        const r = try sys.read(fd, buf[n..]);
        if (r == 0) return error.Short;
        n += r;
    }
    return buf;
}

fn writeCopy(bytes: []const u8) !void {
    sys.keep = sys.RESERVE; // no fixed size
    defer sys.keep = 0;
    // /var/lib/hostgraph as the marker and the default state dir make it
    // (0700); only bin/ is 0755.
    txmod.mkdirP("/var/lib/hostgraph", 0o700) catch return error.Sys;
    sys.mkdirat(sys.AT_FDCWD, COPY_DIR, 0o755) catch if (sys.last_errno != sys.EEXIST) return error.Sys;
    const dir = try sys.open(COPY_DIR, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0);
    defer sys.close(dir);
    // The directory is root's and writable only by root: the boot runs what is in it.
    var dx: sys.Statx = undefined;
    try sys.fstatx(dir, &dx);
    if (dx.uid != 0 or dx.gid != 0) try sys.fchownat(dir, "", 0, 0, sys.AT_EMPTY_PATH);
    if (dx.mode & 0o022 != 0) try sys.fchmodat(sys.AT_FDCWD, COPY_DIR, 0o755);
    sys.unlinkat(dir, ".hostgraph.tmp", 0) catch {};
    const fd = try sys.openat(dir, ".hostgraph.tmp", sys.O_WRONLY | sys.O_CREAT | sys.O_EXCL | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0o700);
    {
        defer sys.close(fd);
        try sys.writeAll(fd, bytes);
        try sys.fchmodat(dir, ".hostgraph.tmp", 0o755);
        try sys.fsync(fd);
    }
    try sys.renameat(dir, ".hostgraph.tmp", dir, "hostgraph");
    try sys.fsync(dir);
    // A new bin/ (or /var/lib/hostgraph) must survive a power loss too.
    for ([_][*:0]const u8{ "/var/lib/hostgraph", "/var/lib" }) |pd| {
        const pfd = sys.open(pd, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch continue;
        sys.fsync(pfd) catch {};
        sys.close(pfd);
    }
}

/// Install or update the boot unit and its copy of the binary
/// (idempotent). Returns lines to print when something changed or could
/// not be done; null when all was already in place. `explicit`: `recover
/// --install-unit`, which replaces a newer copy too.
pub fn installUnit(a: std.mem.Allocator) ?[]const u8 {
    return installUnitOpts(a, false);
}

pub fn installUnitOpts(a: std.mem.Allocator, explicit: bool) ?[]const u8 {
    const c = installCopy(a, explicit);
    const u = installUnitFile(a);
    if (c != null and u != null) return std.fmt.allocPrint(a, "{s}\n{s}", .{ c.?, u.? }) catch u;
    return c orelse u;
}

/// Whether this process runs the boot unit's copy (COPY) itself.
fn runningCopy() bool {
    var sx: sys.Statx = undefined;
    var cx: sys.Statx = undefined;
    const fd = sys.open("/proc/self/exe", sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return false;
    defer sys.close(fd);
    sys.fstatx(fd, &sx) catch return false;
    sys.statx(sys.AT_FDCWD, COPY, sys.AT_SYMLINK_NOFOLLOW, &cx) catch return false;
    return sx.dev_major == cx.dev_major and sx.dev_minor == cx.dev_minor and sx.ino == cx.ino;
}

fn installUnitFile(a: std.mem.Allocator) ?[]const u8 {
    // Run as the copy (the boot unit resuming a rollback, or by hand): an
    // installed unit stays as it is, so it keeps naming the binary that
    // installed it as the copy's fallback, and the boot unit does not
    // rewrite itself.
    if (runningCopy()) {
        var ux: sys.Statx = undefined;
        if (sys.statx(sys.AT_FDCWD, UNIT_PATH, sys.AT_SYMLINK_NOFOLLOW, &ux)) |_| return null else |_| {}
    }
    var lb: [4096]u8 = undefined;
    const bin = sys.readlinkat(sys.AT_FDCWD, "/proc/self/exe", &lb) catch return "hostgraph: boot unit not installed: cannot find this binary's path";
    const text = (unitText(a, bin) catch return null) orelse
        return std.fmt.allocPrint(a, "hostgraph: boot unit not installed: the binary's path {s} cannot be quoted in a unit file", .{bin}) catch null;
    const late = (lateUnitText(a, bin) catch return null) orelse return null;
    const etc = sys.open("/etc/systemd/system", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch
        return "hostgraph: boot unit not installed: no /etc/systemd/system (not systemd?); interrupted rollbacks resume with 'hostgraph recover'";
    defer sys.close(etc);
    const c = placeUnits(a, etc, text, late) catch |e| return std.fmt.allocPrint(a, "hostgraph: cannot install the boot units ({s}, errno {d})", .{ @errorName(e), sys.last_errno }) catch null;
    if (!c) return null;
    daemonReload();
    return "hostgraph: installed hostgraph-recover.service and " ++ LATE_UNIT ++ " (resume interrupted rollbacks at boot)";
}

/// Write the two boot units and their enabling links where they differ,
/// durably (before any marker: a power loss must not lose what resumes
/// the rollback at boot). True if anything changed.
fn placeUnits(a: std.mem.Allocator, etc: sys.fd_t, early: []const u8, late: []const u8) !bool {
    var changed = false;
    for ([_][3][]const u8{
        .{ UNIT_PATH, "hostgraph-recover.service", early },
        .{ LATE_PATH, LATE_UNIT, late },
    }) |u| {
        const have = view.readAll(a, u[0], 1 << 16) catch "";
        if (std.mem.eql(u8, have, u[2])) continue;
        try writeUnitFile(a, etc, u[1], u[2]);
        changed = true;
    }
    for ([_][3][]const u8{
        .{ UNIT_WANTS, UNIT_PATH, "sysinit.target.wants" },
        .{ LATE_WANTS, LATE_PATH, "multi-user.target.wants" },
    }) |l| {
        var tb: [4096]u8 = undefined;
        const lz = try a.dupeSentinel(u8, l[0], 0);
        const tz_ = try a.dupeSentinel(u8, l[1], 0);
        const dz = try a.dupeSentinel(u8, l[2], 0);
        const target = sys.readlinkat(sys.AT_FDCWD, lz, &tb) catch "";
        if (std.mem.eql(u8, target, l[1])) continue;
        sys.mkdirat(etc, dz, 0o755) catch {};
        sys.unlinkat(sys.AT_FDCWD, lz, 0) catch {};
        try sys.symlinkat(tz_, sys.AT_FDCWD, lz);
        if (sys.openat(etc, dz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0)) |wd| {
            sys.fsync(wd) catch {};
            sys.close(wd);
        } else |_| {}
        changed = true;
    }
    if (changed) sys.fsync(etc) catch {};
    return changed;
}

fn writeUnitFile(a: std.mem.Allocator, etc: sys.fd_t, name: []const u8, text: []const u8) !void {
    const tmp = try std.fmt.allocPrintSentinel(a, ".{s}.tmp", .{name}, 0);
    const nz = try a.dupeSentinel(u8, name, 0);
    const fd = try sys.openat(etc, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o644);
    {
        defer sys.close(fd);
        try sys.writeAll(fd, text);
        try sys.fsync(fd);
    }
    try sys.renameat(etc, tmp, etc, nz);
    try sys.fsync(etc);
}

fn daemonReload() void {
    const env = [_:null]?[*:0]const u8{"PATH=/usr/sbin:/usr/bin:/sbin:/bin"};
    for ([_][*:0]const u8{ "/usr/bin/systemctl", "/bin/systemctl" }) |sc| {
        const argv = [_:null]?[*:0]const u8{ sc, "daemon-reload" };
        if (sys.runWait(&argv, &env)) |_| return else |_| {}
    }
}

pub const usage_recover =
    \\  hostgraph recover [--boot|--late] [--install-unit]
    \\                                 resume interrupted rollbacks (run at boot
    \\                                 by hostgraph-recover.service: --boot, the
    \\                                 early part; hostgraph-recover-late.service:
    \\                                 --late, the rest)
    \\
;

/// `hostgraph recover`: resume every rollback in PENDING_DIR with the
/// options it was started with. `--boot`: from the boot unit (then a
/// systemd daemon-reload if anything was restored). `--install-unit`:
/// only install or update the boot unit.
pub fn recover(gpa: std.mem.Allocator, args: []const [*:0]const u8, envp: [*:null]const ?[*:0]const u8) u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var boot = false;
    var late = false;
    var test_early_steps: usize = 0;
    var test_early_judged: usize = 0;
    // Test only: everything as for a reboot (its marks), but no
    // request (scenarios that stand for another boot).
    var test_no_reboot = false;
    var ai: usize = 0;
    while (ai < args.len) : (ai += 1) {
        const s = std.mem.span(args[ai]);
        if (testhooks.isOption(s)) testhooks.check(s);
        if (std.mem.eql(u8, s, "--boot")) {
            boot = true;
        } else if (std.mem.eql(u8, s, "--late")) {
            late = true;
        } else if (std.mem.eql(u8, s, "--test-crash-at") and ai + 1 < args.len) {
            // recover's failpoints (docs/rollback.md -> Failpoints):
            // `no-reboot` (everything as for a reboot, its marks
            // included, but no request), `early-steps:N` (the early part
            // runs out of time at plan step N).
            ai += 1;
            const v = std.mem.span(args[ai]);
            if (std.mem.eql(u8, v, "no-reboot")) {
                test_no_reboot = true;
            } else if (std.mem.startsWith(u8, v, "early-steps:")) {
                test_early_steps = std.fmt.parseInt(usize, v["early-steps:".len..], 10) catch 0;
                if (test_early_steps == 0) {
                    sys.stderrPrint("usage:\n{s}", .{usage_recover});
                    return EXIT_USAGE;
                }
            } else if (std.mem.startsWith(u8, v, "early-judged:")) {
                test_early_judged = std.fmt.parseInt(usize, v["early-judged:".len..], 10) catch 0;
                if (test_early_judged == 0) {
                    sys.stderrPrint("usage:\n{s}", .{usage_recover});
                    return EXIT_USAGE;
                }
            } else {
                sys.stderrPrint("hostgraph: recover --test-crash-at {s}: not a failpoint of recover (no-reboot, early-steps:N, early-judged:N)\n", .{v});
                return EXIT_USAGE;
            }
        } else if (std.mem.eql(u8, s, "--install-unit")) {
            if (installUnitOpts(a, true)) |msg| sys.stderrPrint("{s}\n", .{msg});
            // And try's backstop (never enabled, inert without a marker).
            @import("../try/arming.zig").installBackstop(a);
            return EXIT_OK;
        } else {
            sys.stderrPrint("usage:\n{s}", .{usage_recover});
            return EXIT_USAGE;
        }
    }
    // The early part's own deadline (75 s of the unit's 90): a rollback
    // not started by then is left to the late part. From here: the armed
    // tries below count against it too.
    own.unattended = boot or late;
    const t0 = stats_mod.monoNs();
    const early_deadline = t0 + 75 * std.time.ns_per_s;
    if (boot) sys.setHandler(sys.SIGTERM, &onTerm) catch {};
    // An armed `try` of an earlier boot (cut by a crash or a reboot): its
    // decision, then a pending rollback for the loop below (both boot
    // parts, invariant 5).
    var worst: u8 = EXIT_OK;
    {
        var bb0: [64]u8 = undefined;
        if (!armedOfEarlierBoots(gpa, a, bootId(&bb0))) worst = EXIT_ERROR;
    }
    // Nothing names a script to hand over to: an error of the unit.
    const names = while (true) switch (pending.names(a)) {
        .there => |x| break x,
        .absent => break &.{},
        .err => |e| {
            if (own.again()) continue;
            sys.stderrPrint("hostgraph: recover: cannot read {s} ({s}): whether a rollback was interrupted is not known\n", .{ PENDING_DIR, e });
            return EXIT_ERROR;
        },
    };
    if (names.len == 0) {
        out("hostgraph: recover: no interrupted rollback\n");
        return worst;
    }
    var any_ran = false;
    var left_for_late = false;
    // The boot parts' answers (R2): the reboot is decided once, after
    // every pending rollback.
    const Wanting = struct { state_dir: []const u8, rid: []const u8, tx: []const u8, requested: bool };
    var wanting: std.ArrayList(Wanting) = .empty;
    var need_late_now = false;
    var bb: [64]u8 = undefined;
    const this_boot = std.mem.trimEnd(u8, sys.readFile("/proc/sys/kernel/random/boot_id", &bb) catch "", "\n");
    for (names) |name| {
        const path = std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ PENDING_DIR, name }, 0) catch continue;
        const mkq: ?pending.Marker = while (true) switch (pending.read(a, name)) {
            .there => |x| break x,
            .absent => break null,
            .err => |e| {
                if (own.again()) continue;
                sys.stderrPrint("hostgraph: recover: {s} cannot be read ({s}), and no rollback of that name is in " ++ own.DEFAULT_STATE_DIR ++ "\n", .{ path, e });
                worst = EXIT_ERROR;
                break null;
            },
        };
        const mk = mkq orelse continue;
        const state_dir: ?[]const u8 = mk.state_dir;
        const tx: ?[]const u8 = mk.rolls_back;
        const mode = std.meta.stringToEnum(exec.Mode, mk.conflicts) orelse .stop;
        // The marker is written after the rollback's transaction dir, so
        // a missing dir was deleted: nothing left to resume. A missing state
        // dir may be a filesystem not mounted (yet): keep the marker.
        if (!dirExists(a, state_dir.?, null)) {
            sys.stderrPrint("hostgraph: recover: rollback {s}: state dir {s} not found; marker {s} kept (remove it if the state dir is gone for good)\n", .{ control.shortId(name), state_dir.?, path });
            worst = @max(worst, EXIT_ERROR);
            continue;
        }
        // Nothing is decided without the state dir's rollback lock: a
        // rollback that holds it is alive (also one started at boot, or
        // by hand while recover runs), and its marker must stay.
        const lockfd = switch (tryLock(a, state_dir.?)) {
            .held => |fd| fd,
            .busy => {
                const who = if (readMeta(a, state_dir.?, name)) |rm| runningPid(rm) else null;
                if (who) |pid|
                    out(std.fmt.allocPrint(a, "hostgraph: recover: rollback {s} of {s} is running (pid {d}); marker kept\n", .{ control.shortId(name), control.shortId(tx.?), pid }) catch "")
                else
                    out(std.fmt.allocPrint(a, "hostgraph: recover: another rollback is running in {s}; rollback {s}: marker kept (run recover again when it ends)\n", .{ state_dir.?, control.shortId(name) }) catch "");
                continue;
            },
            .failed => |lockp| {
                sys.stderrPrint("hostgraph: recover: rollback {s}: cannot open {s}; marker kept\n", .{ control.shortId(name), lockp });
                worst = @max(worst, EXIT_ERROR);
                continue;
            },
        };
        defer sys.close(lockfd);
        if (!dirExists(a, state_dir.?, name)) {
            out(std.fmt.allocPrint(a, "hostgraph: recover: rollback {s} no longer exists in {s}; marker removed\n", .{ control.shortId(name), state_dir.? }) catch "");
            removeMarker(a, name);
            continue;
        }
        // Finished, and only the marker's removal was lost?
        if (readMeta(a, state_dir.?, name)) |rm| {
            const st = Value.str(rm.get("status")) orelse "";
            if (std.mem.eql(u8, st, "finished") or std.mem.eql(u8, st, "incomplete")) {
                out(std.fmt.allocPrint(a, "hostgraph: recover: rollback {s} had finished ({s}); marker removed\n", .{ control.shortId(name), st }) catch "");
                removeMarker(a, name);
                continue;
            }
        }
        var cb: [1024]u8 = undefined;
        if (view.completedStatus(state_dir.?, name, &cb)) |st| {
            out(std.fmt.allocPrint(a, "hostgraph: recover: rollback {s} had finished ({s}, by rollback.sh); marker removed\n", .{ control.shortId(name), st }) catch "");
            removeMarker(a, name);
            continue;
        }
        // At boot: the split (phase 3 step 5), the early part with
        // `--boot`, the late part with `--late`.
        var bmode: Boot = .none;
        if (boot) bmode = .early;
        if (late) bmode = .late;
        if (bmode == .early) {
            // A mark that cannot be read: the late part does all of it.
            const early_mark = txFile(a, state_dir.?, name, "early");
            const done_mark = txFile(a, state_dir.?, name, "files_done");
            const verdict = if (stats_mod.monoNs() >= early_deadline)
                bootsplit.Decision{ .skip = "no time left in the early part" }
            else if (early_mark == .err or done_mark == .err)
                bootsplit.Decision{ .skip = "a mark of its earlier runs cannot be read" }
            else
                bootsplit.decide(bootsplit.parseAttempt(early_mark.orNull() orelse ""), bootsplit.parseFilesDone(done_mark.orNull() orelse ""), this_boot);
            switch (verdict) {
                .skip => |why| {
                    out(std.fmt.allocPrint(a, "hostgraph: recover: rollback {s} of {s}: early part skipped ({s}); {s} resumes it\n", .{ control.shortId(name), control.shortId(tx.?), why, LATE_UNIT }) catch "");
                    left_for_late = true;
                    continue;
                },
                .run => |starts| {
                    if (!writeAttempt(a, state_dir.?, name, .{ .boot = this_boot, .starts = starts })) {
                        // Without the mark, a hang could repeat at every boot.
                        sys.stderrPrint("hostgraph: recover: rollback {s}: cannot write its early mark (errno {d}); left to {s}\n", .{ control.shortId(name), sys.last_errno, LATE_UNIT });
                        left_for_late = true;
                        continue;
                    }
                    armTermMark(state_dir.?, name, this_boot, starts, t0);
                },
            }
        }
        out(std.fmt.allocPrint(a, "hostgraph: recover: resuming rollback {s} of {s} (state dir {s}, {s}{s})\n", .{ control.shortId(name), control.shortId(tx.?), state_dir.?, @tagName(mode), switch (bmode) {
            .early => ", early part",
            .late => ", late part",
            else => "",
        } }) catch "");
        var bo = BootOut{};
        const o = Opts{ .state_dir = a.dupe(u8, state_dir.?) catch continue, .tx = a.dupe(u8, tx.?) catch continue, .mode = mode, .resume_only = true, .boot = bmode, .lock_fd = lockfd, .deadline_ns = if (bmode == .early) early_deadline else 0, .early_rid = if (bmode == .early) name else null, .test_early_steps = test_early_steps, .test_early_judged = if (bmode == .early) test_early_judged else 0, .boot_out = if (bmode != .none) &bo else null };
        var code = runOne(gpa, o, envp);
        term_mark.armed = false;
        tryRolledBack(a, o.state_dir, name, o.tx.?, code);
        if (bo.wants) wanting.append(a, .{ .state_dir = o.state_dir, .rid = a.dupe(u8, name) catch continue, .tx = o.tx.?, .requested = bo.requested }) catch {};
        if (bo.needs_late) need_late_now = true;
        if (code == EXIT_REBOOT) code = EXIT_OK;
        if (code == EXIT_NOTHING_PENDING) {
            out(std.fmt.allocPrint(a, "hostgraph: recover: rollback {s} is not unfinished; marker removed\n", .{control.shortId(name)}) catch "");
            removeMarker(a, name);
            continue;
        }
        if (code == EXIT_OK or code == EXIT_INCOMPLETE) any_ran = true;
        // An early part that stopped before acting (conflicts, a refusal,
        // nothing pending) had an outcome: not an interrupted attempt.
        if (bmode == .early and (code == EXIT_CONFLICTS or code == EXIT_USAGE or code == EXIT_NOTHING_PENDING or code == EXIT_RETRY))
            _ = writeAttempt(a, state_dir.?, name, .{ .boot = this_boot, .outcome = .done });
        if (bmode == .early and code != EXIT_CONFLICTS and code != EXIT_USAGE) left_for_late = true;
        // At boot, a resume that stops (conflicts, a refusal; in the late
        // part also an error: a failed step) would stop the same way at
        // every boot: a person is needed. Recorded, the marker removed; `hostgraph rollback`
        // continues it (docs/rollback.md -> Stops and the marker).
        if ((boot or late) and (code == EXIT_CONFLICTS or code == EXIT_USAGE or (late and code == EXIT_ERROR))) {
            if (writeNeedsPerson(a, state_dir.?, name, code)) {
                removeMarker(a, name);
                out(std.fmt.allocPrint(a, "hostgraph: recover: rollback {s} of {s} stopped (exit {d}): a person is needed; marker removed so the boot does not repeat it ('hostgraph rollback {s}' continues it)\n", .{ control.shortId(name), control.shortId(tx.?), code, control.shortId(tx.?) }) catch "");
            }
        }
        if (code > worst) worst = code;
    }
    // The reboot (R2'), when every rollback that wants it is ready and
    // no disk waits for a passphrase (R5). Each one's `rebooted` mark
    // gets this boot, durable before the request (at most two: the rule
    // asked only below the cap). An early part does not reboot while
    // another rollback needs the late part in this boot.
    if ((boot or late) and wanting.items.len > 0) {
        var why: ?[]const u8 = null;
        if (boot and need_late_now) why = "another rollback needs the late part in this boot";
        if (why == null) why = passphraseWhy(a);
        // The marks as they were: put back if the request is not made.
        const prev = a.alloc(?[]const u8, wanting.items.len) catch return EXIT_ERROR;
        @memset(prev, null);
        var written: usize = 0;
        if (why == null) for (wanting.items, 0..) |x, k| {
            if (x.requested) continue;
            var tb: [24]u8 = undefined;
            const mark = txFile(a, x.state_dir, x.rid, "rebooted");
            if (mark == .err) {
                why = std.fmt.allocPrint(a, "{s}/tx/{s}/rebooted cannot be read ({s})", .{ x.state_dir, x.rid, mark.err }) catch "the rebooted mark cannot be read";
                break;
            }
            prev[k] = mark.orNull();
            const old = if (prev[k]) |b| bootsplit.parseRebooted(b) else null;
            const body = (bootsplit.formatRebooted(a, old, this_boot, "hostgraph", nowTs(&tb)) catch null) orelse {
                why = std.fmt.allocPrint(a, "rollback {s} has used its {d} reboots", .{ control.shortId(x.rid), bootsplit.MAX_REBOOTS }) catch "a rollback has used its reboots";
                break;
            };
            if (!writeTxFile(a, x.state_dir, x.rid, "rebooted", body)) {
                why = std.fmt.allocPrint(a, "cannot write {s}/tx/{s}/rebooted (errno {d})", .{ x.state_dir, x.rid, sys.last_errno }) catch "cannot write the rebooted mark";
                break;
            }
            written = k + 1;
        };
        if (why == null) {
            var ids: std.ArrayList(u8) = .empty;
            for (wanting.items, 0..) |x, i| ids.print(a, "{s}{s}", .{ if (i > 0) ", " else "", control.shortId(x.tx) }) catch {};
            if (test_no_reboot) {
                out(std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: the files are back; test: the reboot is not requested (failpoint no-reboot)\n", .{ids.items}) catch "");
                return worst;
            }
            announce(a, envp, std.fmt.allocPrint(a, "hostgraph: recover: rollback of {s}: the files are back; rebooting, so the boot starts from them", .{ids.items}) catch "hostgraph: recover: rebooting", true);
            // Test only: before the request (the marks durable), once.
            for (wanting.items) |x| if (bootCrashAt(a, x.state_dir, x.rid, .early_reboot)) |mk| exec.bootCrashOnce(mk, "before the reboot request");
            if (requestReboot(a)) |err| {
                why = std.fmt.allocPrint(a, "the reboot request failed: {s}", .{err}) catch "the reboot request failed";
            } else return EXIT_OK;
        }
        // Not made: the marks just written are as before (no request
        // happened; an earlier reboot's boot stays).
        for (wanting.items[0..written], 0..) |x, k| {
            if (x.requested) continue;
            if (prev[k]) |b| {
                if (!writeTxFile(a, x.state_dir, x.rid, "rebooted", b)) sys.stderrPrint("hostgraph: cannot put {s}/tx/{s}/rebooted back (errno {d})\n", .{ x.state_dir, x.rid, sys.last_errno });
            } else {
                const mp = std.fmt.allocPrintSentinel(a, "{s}/tx/{s}/rebooted", .{ x.state_dir, x.rid }, 0) catch continue;
                sys.unlinkat(sys.AT_FDCWD, mp, 0) catch {};
            }
        }
        if (late) for (wanting.items) |x| {
            // A person is needed: a reboot completes it (the marker stays:
            // the boot parts after that reboot finish it). Exit 4, as for
            // R5's passphrase; meta.json keeps `reboot.state` "wanted",
            // `needs_person` says why it was not made.
            if (worst < EXIT_INCOMPLETE) worst = EXIT_INCOMPLETE;
            _ = writeNeedsPersonWhy(a, x.state_dir, x.rid, "reboot", this_boot, why.?);
            announce(a, envp, std.fmt.allocPrint(a, "hostgraph: rollback of {s}: the files are back, not rebooted: {s}; a person is needed: a reboot completes it (hostgraph show {s})", .{ control.shortId(x.tx), why.?, control.shortId(x.rid) }) catch why.?, true);
        } else out(std.fmt.allocPrint(a, "hostgraph: recover: no reboot from the early part: {s}; {s} goes on\n", .{ why.?, LATE_UNIT }) catch "");
    }
    // The early part never fails the boot unit for what the late part
    // resumes; it makes sure the late part runs (a boot unit written by
    // an older binary has no late unit: installed now, started).
    if (boot and left_for_late) ensureLate(a);
    if (boot and worst == EXIT_ERROR and left_for_late) worst = EXIT_OK;
    return worst;
}

/// The reboot of R2: a start job for reboot.target that replaces the
/// boot's own jobs (`systemctl reboot` without logind, which is not
/// running before sysinit.target), not waited for. Null when systemd
/// took it, else why not. SIGTERM follows within moments (the boot
/// units stop with shutdown.target).
fn requestReboot(a: std.mem.Allocator) ?[]const u8 {
    const sc = systemd.systemctlPath() orelse return "no systemctl";
    const argv = [_:null]?[*:0]const u8{ sc, "--no-block", "start", "reboot.target", "--job-mode=replace-irreversibly" };
    const env = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C" };
    const ob = a.alloc(u8, 64 << 10) catch return "out of memory";
    const res = sys.runCapture(@ptrCast(&argv), &env, null, ob, 30_000) catch return "systemctl could not be run";
    if (res.status != 0) return std.fmt.allocPrint(a, "systemctl: {s}", .{std.mem.trim(u8, pkgrb.lastToolLine(res.out), " \n")}) catch "systemctl failed";
    return null;
}

/// The late unit is there and enabled. One written now (the early unit
/// came from an older binary) gets a start job (`--no-block`: it starts
/// after basic.target). Within limits: the early part waits for nothing.
fn ensureLate(a: std.mem.Allocator) void {
    // There and enabled (whatever binary wrote it): nothing to do.
    var lt: [4096]u8 = undefined;
    var lx: sys.Statx = undefined;
    const have_late = if (sys.statx(sys.AT_FDCWD, LATE_PATH, sys.AT_SYMLINK_NOFOLLOW, &lx)) |_| true else |_| false;
    const have_link = if (sys.readlinkat(sys.AT_FDCWD, LATE_WANTS, &lt)) |t| std.mem.eql(u8, t, LATE_PATH) else |_| false;
    if (have_late and have_link) return;
    var bp: [4096]u8 = undefined;
    const bin = sys.readlinkat(sys.AT_FDCWD, "/proc/self/exe", &bp) catch COPY;
    const late = (lateUnitText(a, bin) catch null) orelse return;
    const have = view.readAll(a, UNIT_PATH, 1 << 16) catch "";
    const early_txt = if (have.len > 0) have else ((unitText(a, bin) catch null) orelse return);
    const etc = sys.open("/etc/systemd/system", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return;
    defer sys.close(etc);
    // Only the late unit and its link: the early unit stays as it is.
    const changed = placeUnits(a, etc, early_txt, late) catch false;
    // Installed and enabled before this boot: the boot transaction has
    // it already (and outside a boot, starting it now would run the late
    // part at once).
    if (!changed) return;
    const sc = systemd.systemctlPath() orelse return;
    const ob = a.alloc(u8, 64 << 10) catch return;
    const rl = [_:null]?[*:0]const u8{ sc, "daemon-reload" };
    _ = sys.runCapture(&rl, &unit_env, null, ob, 10_000) catch {};
    const st = [_:null]?[*:0]const u8{ sc, "start", "--no-block", LATE_UNIT };
    const r = sys.runCapture(&st, &unit_env, null, ob, 5_000) catch return;
    if (r.status != 0) sys.stderrPrint("hostgraph: recover: cannot queue {s}: {s}\n", .{ LATE_UNIT, std.mem.trim(u8, r.out, "\n ") });
}

const unit_env = [_:null]?[*:0]const u8{ "PATH=/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL=C", "SYSTEMD_COLORS=0", "SYSTEMD_PAGER=" };

fn emitJson(a: std.mem.Allocator, m: *model.Model, p: planmod.Plan, status: ?[]const planmod.Status, id: []const u8, rid: ?[]const u8, conflicts: usize, verified: ?usize, mism: []const exec.Run.Mismatch, pkgs: ?[]const u8, units: ?[]const u8, sctl: ?[]const u8, netj: ?[]const u8, code: u8) void {
    var buf: std.ArrayList(u8) = .empty;
    var w = json.W{ .buf = &buf, .gpa = a };
    jsonInner(&w, m, p, status, id, rid, conflicts, verified, mism, pkgs, units, sctl, netj, code) catch return;
    buf.append(a, '\n') catch return;
    out(buf.items);
}

/// The run's link notes (exec.Run.linkNotes), for meta.json and --json:
/// set once by execute (one rollback per process).
var link_notes: []const exec.Run.LinkNote = &.{};

/// `links`: [{names, separate, nlink_before, nlink_now}].
fn writeLinks(w: *json.W, notes: []const exec.Run.LinkNote) !void {
    try w.key("links");
    try w.beginArray();
    for (notes) |n| {
        try w.beginObject();
        try w.key("names");
        try w.beginArray();
        for (n.names) |x| try w.str(x);
        try w.endArray();
        try w.key("separate");
        try w.beginArray();
        for (n.separate) |x| try w.str(x);
        try w.endArray();
        try w.fieldInt("nlink_before", n.nlink_before);
        try w.fieldInt("nlink_now", n.nlink_now);
        try w.endObject();
    }
    try w.endArray();
}

fn jsonInner(w: *json.W, m: *model.Model, p: planmod.Plan, status: ?[]const planmod.Status, id: []const u8, rid: ?[]const u8, conflicts: usize, verified: ?usize, mism: []const exec.Run.Mismatch, pkgs: ?[]const u8, units: ?[]const u8, sctl: ?[]const u8, netj: ?[]const u8, code: u8) !void {
    try w.beginObject();
    try w.fieldStr("txid", id);
    try w.fieldOptStr("rollback_txid", rid);
    if (script.checkpointOf(m)) |c| {
        try w.key("to_checkpoint");
        try w.beginObject();
        try w.fieldInt("n", c.n);
        try w.fieldStr("label", c.label);
        try w.fieldInt("seq", c.seq);
        try w.endObject();
    } else try w.fieldNull("to_checkpoint");
    try w.fieldOptStr("refused", p.refused);
    try w.key("steps");
    try w.beginArray();
    for (p.steps, 0..) |s, i| {
        try w.beginObject();
        try w.fieldInt("n", i);
        try w.fieldStr("kind", @tagName(s.kind));
        try w.fieldStr("path", s.path);
        try w.fieldOptStr("from", s.from);
        try w.fieldInt("session_step", s.step);
        try w.fieldInt("of", s.of);
        if (s.held) try w.fieldBool("held", true);
        if (s.kind == .unflag or s.kind == .flag) try w.fieldStr("flags", planmod.flagLetters(s.flags));
        if (s.ext) |x| {
            // From the package archive (D24): the original's content was
            // not recorded.
            const e = p.ext[x];
            try w.key("from_package");
            try w.beginObject();
            try w.fieldStr("package", e.pkg);
            try w.fieldStr("version", e.version);
            try w.fieldStr("deb", e.deb);
            try w.fieldStr("member", e.member);
            try w.fieldStr("sha256", e.sha256);
            try w.endObject();
        }
        if (status) |st| {
            try w.fieldStr("status", @tagName(st[i].tag));
            if (st[i].why.len > 0) try w.fieldStr("why", st[i].why) else try w.fieldNull("why");
            try w.fieldBool("forceable", !st[i].unforceable);
            if (st[i].provisional) try w.fieldBool("provisional", true);
            if (st[i].note.len > 0) try w.fieldStr("note", st[i].note);
        }
        try w.endObject();
    }
    try w.endArray();
    try w.key("left");
    try w.beginArray();
    for (p.left) |l| {
        try w.beginObject();
        try w.fieldStr("path", l.path);
        try w.fieldInt("session_step", l.step);
        try w.fieldStr("why", @tagName(l.why));
        try w.fieldStr("detail", l.detail);
        try w.endObject();
    }
    try w.endArray();
    try planmod.writeAppData(w, p);
    try w.key("not_covered");
    try w.beginArray();
    for (m.notes.items) |n| if (n.kind == .not_covered) {
        try w.beginObject();
        try w.fieldInt("session_step", n.step);
        try w.fieldOptStr("path", n.path);
        try w.fieldStr("text", n.text);
        try w.endObject();
    };
    try w.endArray();
    try w.key("outside");
    try w.beginArray();
    for (m.notes.items) |n| if (n.kind == .outside) {
        try w.beginObject();
        try w.fieldOptStr("path", n.path);
        try w.fieldStr("text", n.text);
        try w.endObject();
    };
    try w.endArray();
    try w.fieldBool("session_ended_cleanly", m.has_final);
    try w.fieldInt("conflicts", conflicts);
    if (verified) |v| try w.fieldInt("verified", v) else try w.fieldNull("verified");
    try w.key("mismatches");
    try w.beginArray();
    for (mism) |x| {
        try w.beginObject();
        try w.fieldStr("path", x.path);
        try w.fieldStr("why", x.why);
        try w.endObject();
    }
    try w.endArray();
    // Names of one file before the session, not all one file now.
    if (link_notes.len > 0) try writeLinks(w, link_notes);
    // Packages after the file steps (the rollback's meta.json `packages`).
    if (pkgs) |pj| {
        try w.key("packages");
        try w.rawValue(pj);
    }
    if (units) |uj| {
        try w.key("units");
        try w.rawValue(uj);
    }
    if (sctl) |sj| {
        try w.key("sysctl");
        try w.rawValue(sj);
    }
    if (netj) |nj| {
        try w.key("network");
        try w.rawValue(nj);
    }
    try w.fieldInt("exit", code);
    try w.endObject();
}

test "findCheckpoint: digits are a number, else a unique label" {
    const cps = [_]model.Checkpoint{
        .{ .n = 1, .label = "port changed", .seq = 9, .step = 2 },
        .{ .n = 2, .label = "7", .seq = 20, .step = 4 },
        .{ .n = 3, .label = "twice", .seq = 30, .step = 5 },
        .{ .n = 4, .label = "twice", .seq = 40, .step = 6 },
    };
    try std.testing.expectEqual(@as(u32, 1), findCheckpoint(&cps, "1").one.n);
    try std.testing.expectEqual(@as(u32, 2), findCheckpoint(&cps, "002").one.n);
    try std.testing.expectEqual(@as(u32, 1), findCheckpoint(&cps, "port changed").one.n);
    // A label of digits is read as a number: checkpoint 7 does not exist.
    try std.testing.expect(findCheckpoint(&cps, "7") == .none);
    try std.testing.expect(findCheckpoint(&cps, "Port changed") == .none);
    try std.testing.expect(findCheckpoint(&cps, "") == .none);
    try std.testing.expectEqual(@as(usize, 2), findCheckpoint(&cps, "twice").many);
}

/// chainFor's source in tests: each rollback's "log" is its id; one with
/// "from" in its id has a `from.jsonl`; one with "nolog" cannot be read.
const StubSource = struct {
    calls: std.ArrayList([]const u8) = .empty,
    fn from(_: *StubSource, a: std.mem.Allocator, pr: Prior) ?[]const u8 {
        return if (std.mem.indexOf(u8, pr.id, "from") != null) a.dupe(u8, pr.id[pr.id.len - 6 ..]) catch null else null;
    }
    fn left(st: *StubSource, a: std.mem.Allocator, pr: Prior, until: ?u64, later: []const []const u8, _: []const []const u8) Left {
        st.calls.append(a, std.fmt.allocPrint(a, "left {s} until={?d} later={d}", .{ control.shortId(pr.id), until, later.len }) catch "") catch {};
        if (std.mem.indexOf(u8, pr.id, "nolog") != null) return .{ .refused = "cannot read it" };
        return .{ .ok = pr.id };
    }
    fn reduce(st: *StubSource, a: std.mem.Allocator, pr: Prior, began: Chain) ChainOr {
        st.calls.append(a, std.fmt.allocPrint(a, "reduce {s} from={s} until={?d} later={d} same={d}", .{ control.shortId(pr.id), began.from orelse "-", began.until, began.later.len, began.same.len }) catch "") catch {};
        return .{ .ok = .{ .from = "reduced" } };
    }
};

test "chainFor: refusals, reruns and chains" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const J = @import("../view/jsonread.zig");
    const full = try J.parse(a, "{\"to_checkpoint\":null}");
    const to1 = try J.parse(a, "{\"to_checkpoint\":{\"n\":1,\"label\":\"first\",\"seq\":10}}");
    const to2 = try J.parse(a, "{\"to_checkpoint\":{\"n\":2,\"label\":\"second\",\"seq\":20}}");
    const only_stopped = try J.parse(a, "{\"to_checkpoint\":null,\"planned\":false}");
    const id = "20261210T091502.114Z-a1b2c3";
    const pr = struct {
        fn mk(rid: []const u8, meta: Value, target: u64, state: Prior.State) Prior {
            return .{ .id = rid, .meta = meta, .target = target, .state = state };
        }
    }.mk;
    var src = StubSource{};

    // Nothing before: a plain plan.
    const c0 = chainFor(a, &src, &.{}, 20, id).ok;
    try t.expect(c0.from == null and c0.until == null and c0.same.len == 0);

    // A running rollback blocks every other.
    const alive = [_]Prior{pr("20261210T100000.000Z-000001", to2, 20, .alive)};
    try t.expect(std.mem.indexOf(u8, chainFor(a, &src, &alive, 0, id).refused, "is running") != null);

    // An unfinished one to another point: resume it first; to the same
    // point: this run resumes it, from what it started from.
    const unf = [_]Prior{pr("20261210T100000.000Z-000002", to2, 20, .unfinished)};
    const r1 = chainFor(a, &src, &unf, 0, id).refused;
    try t.expect(std.mem.indexOf(u8, r1, "resume it first") != null);
    try t.expect(std.mem.indexOf(u8, r1, "'hostgraph rollback a1b2c3 --to 2'") != null);
    const c1 = chainFor(a, &src, &unf, 20, id).ok;
    try t.expect(c1.from == null and c1.until == null and c1.same.len == 1);
    const unf2 = [_]Prior{ alive[0], pr("20261210T100000.000Z-from02", full, 0, .unfinished) };
    var fin = unf2;
    fin[0].state = .finished;
    try t.expectEqualStrings("from02", chainFor(a, &src, &fin, 0, id).ok.from.?);

    // Never forward: after a full rollback, or a rollback to checkpoint
    // 2, a rollback to checkpoint 3 is refused, naming the newest one
    // that went further back.
    const back = [_]Prior{
        pr("20261210T100000.000Z-000003", full, 0, .finished),
        pr("20261210T100000.000Z-000004", to2, 20, .finished),
    };
    const r2 = chainFor(a, &src, &back, 30, id).refused;
    try t.expect(std.mem.indexOf(u8, r2, "already rolled back to checkpoint 2 \"second\" (rollback 000004)") != null);
    try t.expect(std.mem.indexOf(u8, chainFor(a, &src, back[0..1], 20, id).refused, "already rolled back fully") != null);
    try t.expectEqual(@as(usize, 0), src.calls.items.len);

    // Further back: from what the newest one left, incomplete or not, by
    // the binary or the script. To the same point: a finished one is run
    // again, an incomplete one is where this starts.
    for ([_]Prior.State{ .finished, .incomplete, .script_finished, .script_incomplete }) |st| {
        const one = [_]Prior{pr("20261210T100000.000Z-000005", to2, 20, st)};
        src.calls.clearRetainingCapacity();
        try t.expectEqualStrings("reduced", chainFor(a, &src, &one, 0, id).ok.from.?);
        try t.expectEqualStrings("reduce 000005 from=- until=null later=0 same=1", src.calls.items[0]);
        const again = chainFor(a, &src, &one, 20, id).ok;
        const whole = st == .finished or st == .script_finished;
        try t.expect((again.from == null) == whole and again.same.len == @intFromBool(whole));
    }
    // One that only stopped the session's processes has no plan yet.
    const st = [_]Prior{ pr("20261210T100000.000Z-000005", to2, 20, .incomplete), pr("20261210T100000.000Z-000006", only_stopped, 0, .unfinished) };
    try t.expectEqualStrings("reduced", chainFor(a, &src, &st, 0, id).ok.from.?);

    // A chain: only the newest is judged now; those before it are in its
    // `from.jsonl`, or (an older version's) in their logs.
    src.calls.clearRetainingCapacity();
    const new = [_]Prior{ pr("20261210T100000.000Z-000007", to2, 20, .incomplete), pr("20261210T100000.000Z-from08", to1, 10, .incomplete) };
    _ = chainFor(a, &src, &new, 0, id).ok;
    try t.expectEqual(@as(usize, 1), src.calls.items.len);
    try t.expectEqualStrings("reduce from08 from=from08 until=null later=0 same=1", src.calls.items[0]);
    src.calls.clearRetainingCapacity();
    const old = [_]Prior{ pr("20261210T100000.000Z-000007", to2, 20, .script_finished), pr("20261210T100000.000Z-000008", to1, 10, .finished) };
    _ = chainFor(a, &src, &old, 0, id).ok;
    try t.expectEqualStrings("left 000007 until=null later=0", src.calls.items[0]);
    try t.expectEqualStrings("reduce 000008 from=- until=20 later=1 same=1", src.calls.items[1]);
    // An earlier rollback whose state cannot be read stops the chain.
    const nolog = [_]Prior{ pr("20261210T100000.000Z-nolog9", to2, 20, .finished), old[1] };
    try t.expectEqualStrings("cannot read it", chainFor(a, &src, &nolog, 0, id).refused);
}

/// `<rollback txdir>/test-boot-crash`: a boot-crash failpoint fired.
const BOOT_CRASH_MARK = "test-boot-crash";

pub const BootCrash = struct {
    point: enum { early_files, early_reboot, between, late },
    n: usize = 0,
};

/// "early-files:N", "early-reboot", "between", "late:N".
fn bootCrashOf(v: []const u8) ?BootCrash {
    if (std.mem.eql(u8, v, "early-reboot")) return .{ .point = .early_reboot };
    if (std.mem.eql(u8, v, "between")) return .{ .point = .between };
    inline for (.{ .{ "early-files:", .early_files }, .{ "late:", .late } }) |x| if (std.mem.startsWith(u8, v, x[0])) {
        const n = std.fmt.parseInt(usize, v[x[0].len..], 10) catch return null;
        if (n == 0) return null;
        return .{ .point = x[1], .n = n };
    };
    return null;
}

/// The mark's path if rollback `rid`'s meta.json `test.boot_crash` is at
/// `point` (a pending run's, read from its record).
fn bootCrashAt(a: std.mem.Allocator, state_dir: []const u8, rid: []const u8, point: @FieldType(BootCrash, "point")) ?[:0]const u8 {
    const mb = readTxFile(a, state_dir, rid, "meta.json") orelse return null;
    const mv = @import("../view/jsonread.zig").parse(a, mb) catch return null;
    const t = mv.get("test") orelse return null;
    const bc = bootCrashOf(Value.str(t.get("boot_crash")) orelse return null) orelse return null;
    if (bc.point != point) return null;
    return std.fmt.allocPrintSentinel(a, "{s}/tx/{s}/" ++ BOOT_CRASH_MARK, .{ state_dir, rid }, 0) catch null;
}

test "accountsText: an account file that could not be read is not said to be saved" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var txt: std.ArrayList(u8) = .empty;
    accountsText(&txt, a, &.{.{ .path = "/etc/passwd", .names = &.{}, .unread = true }});
    try t.expect(std.mem.indexOf(u8, txt.items, "no copy of it is kept") != null);
    try t.expect(std.mem.indexOf(u8, txt.items, "saved") == null);
    txt.clearRetainingCapacity();
    accountsText(&txt, a, &.{.{ .path = "/etc/passwd", .names = &.{"bob"} }});
    try t.expect(std.mem.indexOf(u8, txt.items, "the line of bob differed (what was there is saved") != null);
}
