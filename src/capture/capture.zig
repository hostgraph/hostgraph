//! Turns one seccomp notification into events, saving originals first.
//!
//! Rules (see docs/events.md):
//! - The first time a path is touched in a transaction, its original state is
//!   recorded in that event's `before` (content saved to undo/ for regular
//!   files, link target for symlinks, metadata for everything). Later events
//!   on the same path carry `prior` (seq of the first event) instead.
//! - A path that did not exist when first touched is recorded with
//!   `before: null` (rollback deletes it).
//! - If the original cannot be saved, the event is written with op
//!   `uncaptured`, `for` set to the intended op, and a reason (invariant 3).
//! - Events that precede a mutation are fdatasync'ed before the syscall is
//!   allowed to continue when losing them could lose, overwrite or misplace
//!   a pre-session object (invariant 1): originals, and unlink, rmdir,
//!   rename, setxattr unless every object they touch was created in the
//!   session (objset.zig); the rest are group-committed. If the event cannot
//!   be written, the syscall fails with EIO instead of running unrecorded.
//! - Paths in a record-only class (pathclass.zig: never restored) get
//!   their metadata and identity recorded but no content copied, and the
//!   event says `record_only`. Anything that may hold a restorable object
//!   is captured as usual: a hard-linked file, a directory whose subtree
//!   could hold restorable paths, either end of a rename between classes,
//!   and anything moved there from a restorable path in this session.
//! - Events are written before the syscall runs; a syscall that then fails
//!   (permissions, ENOTEMPTY, races) still has its event.

const std = @import("std");
const sys = @import("../linux/sys.zig");
const syscalls = @import("../supervisor/syscalls.zig");
const tracee = @import("../supervisor/tracee.zig");
const procs_mod = @import("../supervisor/procs.zig");
const Procs = procs_mod.Procs;
const event = @import("../events/event.zig");
const Writer = @import("../events/writer.zig").Writer;
const undo = @import("undo.zig");
const resolve = @import("resolve.zig");
const pathutil = @import("pathutil.zig");
const objset = @import("objset.zig");
const meta = @import("meta.zig");
const fsmap = @import("../tx/fsmap.zig");
const Stats = @import("../tx/stats.zig").Stats;
const pathclass = @import("../pathclass.zig");
const sysctl = @import("../sysctl/sysctl.zig");
const zone = @import("../risk/zone.zig");
const systemd = @import("../units/systemd.zig");
const isDaemonClient = @import("../view/model.zig").isDaemonClient;

const Event = event.Event;
const Op = event.Op;
const Target = resolve.Target;
const ESTALE = 116;
const PATH_MAX = resolve.PATH_MAX;

/// Which events are fdatasync'ed before the syscall continues (invariant 1).
pub const FsyncPolicy = enum {
    /// Events that must be durable first (see mustSync) are synced before the
    /// syscall continues; the rest are group-committed by the supervisor loop
    /// (at most --fsync-interval ms later, and at session end). Losing them
    /// in a crash can only leave new files behind after rollback.
    group,
    /// Every event that precedes a mutation is synced before it continues.
    all,
};

pub const Verdict = union(enum) {
    /// Let the syscall run (SECCOMP_USER_NOTIF_FLAG_CONTINUE).
    cont,
    /// Fail the syscall with this errno without running it.
    fail: i32,
    /// The request is no longer valid; do not answer.
    drop,
};

const Status = struct { tgid: i32, ppid: i32, name: []const u8 };

/// Identity of an inode whose original content was saved. Birth time guards
/// against inode number reuse; without it we never deduplicate (safe side).
pub const InodeKey = struct { dev_major: u32, dev_minor: u32, ino: u64, btime_sec: i64, btime_nsec: u32 };

/// A file given a new name in the session (`link`) whose original is not
/// saved yet. Without a birth time, 0: a reused inode number then only
/// costs an extra copy.
pub const LinkKey = struct { dev_major: u32, dev_minor: u32, ino: u64, btime_sec: i64, btime_nsec: u32 };

fn linkKey(stx: *const sys.Statx) LinkKey {
    const bt = stx.mask & sys.STATX_BTIME != 0;
    return .{
        .dev_major = stx.dev_major,
        .dev_minor = stx.dev_minor,
        .ino = stx.ino,
        .btime_sec = if (bt) std.mem.readInt(i64, stx.btime[0..8], .little) else 0,
        .btime_nsec = if (bt) std.mem.readInt(u32, stx.btime[8..12], .little) else 0,
    };
}

fn inodeKey(stx: *const sys.Statx) ?InodeKey {
    if (stx.mask & sys.STATX_BTIME == 0) return null;
    return .{
        .dev_major = stx.dev_major,
        .dev_minor = stx.dev_minor,
        .ino = stx.ino,
        .btime_sec = std.mem.readInt(i64, stx.btime[0..8], .little),
        .btime_nsec = std.mem.readInt(u32, stx.btime[8..12], .little),
    };
}

/// A dpkg file list the session wrote (`/var/lib/dpkg/info/<pkg>.list`).
const PkgList = struct { pkg: []const u8, step: u32 };

/// Caches of one rescan (checkpoint or end): directory states, dpkg file
/// lists read, the unit snapshot (rule (b) of attributeCreated).
const Scan = struct {
    arena: std.heap.ArenaAllocator,
    states: std.StringHashMapUnmanaged(zone.DirState) = .empty,
    /// package -> its file list ("\n"-wrapped, for whole-line search), or
    /// null when unreadable.
    lists: std.StringHashMapUnmanaged(?[]const u8) = .empty,
    /// Every package's list was read (ownerOf).
    all_lists: bool = false,
    units: ?systemd.Snapshot = null,
    units_loaded: bool = false,

    fn list(sc: *Scan, pkg: []const u8) ?[]const u8 {
        if (sc.lists.get(pkg)) |x| return x;
        const a = sc.arena.allocator();
        const name = std.fmt.allocPrintSentinel(a, "/var/lib/dpkg/info/{s}.list", .{pkg}, 0) catch return null;
        const text = readAll(a, sys.AT_FDCWD, name, 64 << 20);
        const wrapped: ?[]const u8 = if (text) |t| (std.mem.concat(a, u8, &.{ "\n", t, if (std.mem.endsWith(u8, t, "\n")) "" else "\n" }) catch null) else null;
        sc.lists.put(a, a.dupe(u8, pkg) catch return wrapped, wrapped) catch {};
        return wrapped;
    }

    /// `path` is a line of `pkg`'s file list.
    fn listHas(sc: *Scan, pkg: []const u8, path: []const u8) bool {
        const l = sc.list(pkg) orelse return false;
        var buf: [PATH_MAX + 2]u8 = undefined;
        if (path.len + 2 > buf.len) return false;
        buf[0] = '\n';
        @memcpy(buf[1 .. path.len + 1], path);
        buf[path.len + 1] = '\n';
        return std.mem.indexOf(u8, l, buf[0 .. path.len + 2]) != null;
    }

    /// The package whose file list has one of `paths` (every list read
    /// once per rescan), or null.
    fn ownerOf(sc: *Scan, paths: []const []const u8) ?[]const u8 {
        if (!sc.all_lists) {
            sc.all_lists = true;
            const fd = sys.open("/var/lib/dpkg/info", sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return null;
            defer sys.close(fd);
            var db: [16384]u8 align(8) = undefined;
            var it = sys.DirIter{ .buf = &db, .fd = fd };
            var names: std.ArrayList([]const u8) = .empty;
            while (it.next() catch null) |e| {
                if (!std.mem.endsWith(u8, e.name, ".list") or e.name.len <= 5) continue;
                names.append(sc.arena.allocator(), sc.arena.allocator().dupe(u8, e.name[0 .. e.name.len - 5]) catch continue) catch {};
            }
            for (names.items) |n| _ = sc.list(n);
        }
        var it = sc.lists.iterator();
        while (it.next()) |kv| for (paths) |p| if (sc.listHas(kv.key_ptr.*, p)) return kv.key_ptr.*;
        return null;
    }
};

fn readAll(a: std.mem.Allocator, dirfd: sys.fd_t, name: [*:0]const u8, max: usize) ?[]u8 {
    const fd = sys.openat(dirfd, name, sys.O_RDONLY | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [65536]u8 = undefined;
    while (true) {
        const n = sys.read(fd, &buf) catch return null;
        if (n == 0) break;
        if (out.items.len + n > max) return null;
        out.appendSlice(a, buf[0..n]) catch return null;
    }
    return out.items;
}

pub const Handler = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    listener: sys.fd_t,
    writer: *Writer,
    store: *undo.Store,
    procs: *Procs,
    /// nf_tables generation listener (step 13), started lazily by the
    /// first NETLINK_NETFILTER socket when nf_tables was not loaded.
    net_hook: ?*@import("../net/listener.zig").Listener = null,
    stats: *Stats,
    fsync_policy: FsyncPolicy = .all,
    /// Canonical state dir. Mutations beneath it are refused (EACCES) and
    /// recorded as `denied`. Best effort: decided on a path read from tracee
    /// memory (invariant 7); Landlock (--landlock) is the kernel-enforced layer.
    state_dir: []const u8 = "",
    /// Canonical path of this binary: an exec of it with argv[1] `_step` is
    /// a bash step hook (internal, gets no step of its own).
    self_exe: []const u8 = "",
    paths: std.StringHashMapUnmanaged(u64) = .empty,
    /// Inodes whose original content is saved -> seq of that event.
    inodes: std.AutoHashMapUnmanaged(InodeKey, u64) = .empty,
    /// Files linked in this interval whose original is not saved yet.
    linked: std.AutoHashMapUnmanaged(LinkKey, void) = .empty,
    /// Objects created in the session (group-commit rule, invariant 1).
    created: objset.Set,
    /// Creates whose object is not known yet, one per thread at most, and
    /// the one of the notification being handled (before its reply).
    pending: std.ArrayList(objset.Pending) = .empty,
    fresh: ?objset.Pending = null,
    /// Session start (realtime): an object born before it is never treated
    /// as created in the session.
    start: sys.timespec,
    warned_log_failure: bool = false,
    /// Per created object whose identity was found: µs from the reply to
    /// the look that found it (what a replacement would have to beat).
    found_us: std.ArrayList(u32) = .empty,
    /// Steps that changed something (for the end-of-session summary).
    changed_steps: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// Every path the session touched (all capture intervals): the paths
    /// that get a `final` event at session end.
    all_paths: std.StringHashMapUnmanaged(void) = .empty,
    /// Devices (major << 32 | minor) named by an `id`, each with the first
    /// path seen on it: meta.json maps them to filesystems (fsmap.zig needs
    /// a path to find a nested btrfs subvolume and its id).
    devs: std.AutoHashMapUnmanaged(u64, DevSeen) = .empty,
    /// A device was added to `devs` since meta.json was last written: the
    /// session writes it again, so a transaction whose supervisor dies still
    /// has the filesystem map rollback needs.
    new_devs: bool = false,
    /// The session cgroup's directory (for `held` captures at checkpoints).
    cgroup: []const u8 = "",
    /// Directories (dev, ino) whose times were recorded in this capture
    /// interval (`parent_before`).
    parents: std.AutoHashMapUnmanaged([2]u64, void) = .empty,
    /// Record-only paths that hold an object moved there from a restorable
    /// path in this session (a file, or a directory and everything beneath
    /// it): captured as restorable. Never shrinks (when in doubt, copy).
    moved: std.ArrayList([]const u8) = .empty,
    /// `moved` hit its cap: every path counts as restorable from now on.
    moved_overflow: bool = false,
    /// Risk zone (phase 2 step 14): the pre-copy's manifest, the runs of
    /// daemon clients, and what the session itself touched beyond
    /// `all_paths` (renamed or removed directories, objects by identity).
    risk: ?*zone.Manifest = null,
    windows: ?*zone.Windows = null,
    ns_dirs: std.StringHashMapUnmanaged(void) = .empty,
    touched_ids: std.AutoHashMapUnmanaged([4]u64, void) = .empty,
    risk_checked: std.StringHashMapUnmanaged(void) = .empty,
    session_paths: std.StringHashMapUnmanaged(void) = .empty,
    /// Paths where the session made a directory (mkdir) or renamed one
    /// to: where the rescans look for the directories it created (their
    /// identity in `created`), to walk them.
    dir_cands: std.StringHashMapUnmanaged(void) = .empty,
    /// New entries an earlier rescan of a created directory reported (not
    /// again at the end), and tops of new subtrees reported over the caps
    /// (never walked again).
    reported_ids: std.AutoHashMapUnmanaged([4]u64, void) = .empty,
    capped_ids: std.AutoHashMapUnmanaged([4]u64, void) = .empty,
    /// dpkg file lists the session wrote, with the step (rule (b): a
    /// package installed in the step of a daemon client).
    pkg_lists: std.ArrayList(PkgList) = .empty,
    /// The transaction directory, and the unit snapshot the next rescan
    /// reads (rule (b): a unit active or failed).
    tx_dirfd: sys.fd_t = -1,
    units_snapshot: ?[*:0]const u8 = null,
    /// Caches of the rescan in progress.
    scan: ?*Scan = null,
    /// CLOCK_REALTIME_COARSE resolution: a ctime is that coarse.
    clock_res_ns: u64 = 4_000_000,
    /// This transaction (concurrent transactions are the others).
    tx_id: []const u8 = "",
    cp_cache: ?zone.Concurrent = null,
    cp_arena: ?std.heap.ArenaAllocator = null,
    cp_at: u64 = 0,
    /// Errnos of failed looks already said on stderr (a bit each).
    look_said: u256 = 0,

    pub fn handle(h: *Handler, n: *const sys.SeccompNotif) void {
        const t0 = sys.clockMonotonic();
        h.stats.notifications += 1;
        _ = h.arena.reset(.retain_capacity);
        const v = h.process(n);
        if (h.fresh) |*it| {
            it.from_ino = inodeCount(it.path);
            it.from = sys.clockRealtimeCoarse();
        }
        const ran = switch (v) {
            .drop => blk: {
                h.stats.stale_notifications += 1;
                break :blk false;
            },
            .cont => h.respond(n.id, 0, sys.SECCOMP_USER_NOTIF_FLAG_CONTINUE),
            .fail => |e| h.respond(n.id, -e, 0) and false,
        };
        if (h.fresh) |*it| h.replied(it, ran);
        const t1 = sys.clockMonotonic();
        const ns: u64 = @intCast((t1.sec - t0.sec) * 1_000_000_000 + (t1.nsec - t0.nsec));
        h.stats.handle_ns += ns;
        h.stats.max_handle_ns = @max(h.stats.max_handle_ns, ns);
    }

    /// False: the call does not run (now).
    fn respond(h: *Handler, id: u64, err: i32, flags: u32) bool {
        var resp = sys.SeccompNotifResp{ .id = id, .val = 0, .err = err, .flags = flags };
        _ = sys.ioctl(h.listener, sys.SECCOMP_IOCTL_NOTIF_SEND, @intFromPtr(&resp)) catch {
            // ENOENT: the tracee died or was interrupted by a signal; the
            // syscall will be restarted and notified again.
            h.stats.stale_notifications += 1;
            return false;
        };
        return true;
    }

    fn readStatus(h: *Handler, pid: i32) ?Status {
        var pbuf: [48]u8 = undefined;
        var sbuf: [4096]u8 = undefined;
        const s = sys.readFile(sys.bufPrintZ(&pbuf, "/proc/{d}/status", .{pid}), &sbuf) catch return null;
        const tgid = std.fmt.parseInt(i32, pathutil.statusField(s, "Tgid") orelse return null, 10) catch return null;
        const ppid = std.fmt.parseInt(i32, pathutil.statusField(s, "PPid") orelse return null, 10) catch return null;
        const name = h.arena.allocator().dupe(u8, pathutil.statusField(s, "Name") orelse "?") catch return null;
        return .{ .tgid = tgid, .ppid = ppid, .name = name };
    }

    /// Creation key of a direct child of the root (see procs.zig); null for
    /// other processes, which do not need it.
    fn startKey(h: *Handler, tgid: i32, ppid: i32) ?procs_mod.Key {
        if (ppid != h.procs.root) return null;
        return readStartKey(tgid);
    }

    fn ensureAncestors(h: *Handler, pid: i32, depth: usize) void {
        if (pid <= 1 or pid == h.procs.supervisor or depth > 32 or h.procs.get(pid) != null) return;
        const st = h.readStatus(pid) orelse return;
        h.ensureAncestors(st.ppid, depth + 1);
        _ = h.procs.observe(st.tgid, st.ppid, st.name, h.startKey(st.tgid, st.ppid)) catch {};
    }

    fn process(h: *Handler, n: *const sys.SeccompNotif) Verdict {
        const kind = syscalls.lookup(n.data.nr) orelse return .cont;
        const tid: i32 = @intCast(n.pid);
        var c = Call{
            .h = h,
            .n = n,
            .tid = tid,
            .tgid = tid,
            .kind = kind,
            .a = n.data.args,
            .res = .{ .tgid = tid, .tid = tid },
        };
        return c.known() catch |e| c.answer(e);
    }

    /// An errno of a look that failed, said once per errno and session: the
    /// program only sees EIO.
    fn sayLook(h: *Handler, errno: u16) void {
        const bit = @as(u256, 1) << @truncate(errno);
        if (h.look_said & bit != 0) return;
        h.look_said |= bit;
        const what: []const u8 = switch (errno) {
            sys.EMFILE => ": the supervisor is out of file descriptors",
            sys.ENFILE => ": the host is out of file descriptors",
            sys.ENOMEM => ": out of memory",
            else => "",
        };
        sys.stderrPrint("hostgraph: could not look at what a call changes (errno {d}{s}); such calls fail with EIO, not because of the disk, so that no original is lost\n", .{ errno, what });
    }

    /// The create of the notification just handled is answered: its window
    /// has begun. `ran` false: the call never ran, it made nothing.
    fn replied(h: *Handler, fresh: *objset.Pending, ran: bool) void {
        var it = fresh.*;
        h.fresh = null;
        if (ran) {
            it.replied = PassStats.monoNs();
            it.later(it.replied);
            if (h.pending.append(h.gpa, it)) return else |_| {}
        }
        h.identityEvent(&it, null, if (ran) "out of memory" else "the call did not run: its thread was gone or interrupted");
        h.gpa.free(it.path);
    }

    /// Why the pending creates are looked at.
    pub const Look = union(enum) {
        /// This thread's next notification: its last call has returned.
        notified: i32,
        /// The poll loop: only those whose time has come.
        timer,
        /// Now, whatever their time (a checkpoint, the command's end, L).
        now,
        /// The session's processes are gone, so is every thread.
        end,
    };

    /// Learn the identity of created objects and record each as an
    /// `identity` event (group-committed: losing it can only make rollback
    /// unable to prove the object is the session's). Every create gets
    /// exactly one: with `id` once its object is found, or with `id: null`
    /// and a reason by the last look, after its call has returned.
    pub fn look(h: *Handler, why: Look) void {
        if (h.pending.items.len == 0) return;
        const now = PassStats.monoNs();
        var i: usize = 0;
        while (i < h.pending.items.len) {
            const it = &h.pending.items[i];
            const due = now >= it.next;
            if (why == .timer and !due) {
                i += 1;
                continue;
            }
            // The proof first, then the clock, then the look: what is born
            // after the proof is not this call's.
            const over = switch (why) {
                .notified => |tid| tid == it.tid or (due and returned(it)),
                .timer, .now => returned(it),
                .end => true,
            };
            const to = sys.clockRealtime();
            const to_ino = if (it.from_ino != null) inodeCount(it.path) else null;
            var rb: [128]u8 = undefined;
            const no = h.lookAt(it, to, to_ino, &rb);
            if (no != null and !over) {
                if (due) it.later(now);
                i += 1;
                continue;
            }
            if (no) |reason| {
                h.stats.created_untracked += 1;
                h.identityEvent(it, null, reason);
            } else h.found_us.append(h.gpa, @intCast(@min((PassStats.monoNs() - it.replied) / 1000, std.math.maxInt(u32)))) catch {};
            h.gpa.free(it.path);
            _ = h.pending.orderedRemove(i);
        }
    }

    /// The looks' numbers for meta.json (once, at session end).
    pub fn foundStats(h: *Handler) void {
        const v = h.found_us.items;
        if (v.len == 0) return;
        std.mem.sort(u32, v, {}, std.sort.asc(u32));
        h.stats.identity_found_p50_us = v[(v.len - 1) / 2];
        h.stats.identity_found_p99_us = v[(v.len - 1) * 99 / 100];
        h.stats.identity_found_max_us = v[v.len - 1];
    }

    /// Milliseconds until a pending create is to be looked at, for poll.
    pub fn lookDue(h: *const Handler) ?i64 {
        var next: u64 = std.math.maxInt(u64);
        for (h.pending.items) |it| next = @min(next, it.next);
        if (next == std.math.maxInt(u64)) return null;
        const now = PassStats.monoNs();
        return if (next <= now) 0 else @intCast((next - now + std.time.ns_per_ms - 1) / std.time.ns_per_ms);
    }

    /// The inode counter of the tmpfs that holds `path`, if that tmpfs has
    /// no birth times: the number of a file without a name, made in the
    /// directory and gone at once (no directory or name changes by it).
    fn inodeCount(path: []const u8) ?objset.InodeCount {
        const dir = pathutil.splitParent(path).dir;
        var zb: [PATH_MAX + 1]u8 = undefined;
        if (dir.len == 0 or dir.len >= zb.len) return null;
        @memcpy(zb[0..dir.len], dir);
        zb[dir.len] = 0;
        const dz: [*:0]const u8 = @ptrCast(&zb);
        if ((sys.statfsType(dz) catch return null) != 0x01021994) return null;
        var stx: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, dz, 0, &stx) catch return null;
        if (stx.mask & sys.STATX_BTIME != 0) return null;
        const fd = sys.open(dz, sys.O_TMPFILE | sys.O_RDWR | sys.O_CLOEXEC, 0o600) catch return null;
        defer sys.close(fd);
        sys.fstatx(fd, &stx) catch return null;
        return .{ .dev_major = stx.dev_major, .dev_minor = stx.dev_minor, .ino = stx.ino };
    }

    /// The create's call is known to have returned: its thread is gone, or
    /// sleeps in another call (objset.callReturned).
    fn returned(it: *const objset.Pending) bool {
        var pb: [48]u8 = undefined;
        var buf: [256]u8 = undefined;
        const text = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/syscall", .{it.tid}), &buf) catch {
            var stx: sys.Statx = undefined;
            sys.statx(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/{d}", .{it.tid}), 0, &stx) catch return sys.last_errno == sys.ENOENT;
            return false;
        };
        return objset.callReturned(text, it.nr);
    }

    /// The object at the created path, if it is the one the call made
    /// (recorded then); else why not.
    fn lookAt(h: *Handler, it: *const objset.Pending, to: sys.timespec, to_ino: ?objset.InodeCount, rb: []u8) ?[]const u8 {
        var zb: [PATH_MAX + 1]u8 = undefined;
        if (it.path.len >= zb.len) return "path too long to look up";
        @memcpy(zb[0..it.path.len], it.path);
        zb[it.path.len] = 0;
        const fd = sys.open(@ptrCast(&zb), sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch {
            if (sys.last_errno == sys.ENOENT or sys.last_errno == sys.ENOTDIR)
                return "absent: the create failed, or the object was removed or moved before it was seen";
            return std.fmt.bufPrint(rb, "unreadable: errno {d}", .{sys.last_errno}) catch "unreadable";
        };
        defer sys.close(fd);
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch return std.fmt.bufPrint(rb, "unreadable: errno {d}", .{sys.last_errno}) catch "unreadable";
        const other = "the object there was not born during the call";
        if (it.from_ino) |f| {
            if (!f.between(to_ino, &stx)) return other;
        } else {
            if (stx.mask & sys.STATX_BTIME == 0)
                return "the filesystem has no birth times: nothing proves that the object there is the session's";
            const gran = objset.birthGranularity(sys.fstatfsType(fd) catch 0) orelse
                return "the filesystem's birth times are not this kernel's: nothing proves that the object there is the session's";
            if (!objset.bornWithin(objset.birthOf(&stx), it.from, to, gran)) return other;
        }
        h.learned(it, meta.idOf(&stx, null), objset.keyOf(&stx, null));
        return null;
    }

    /// An object the session made, by identity: its `identity` event, and
    /// what tells it from others from now on.
    fn learned(h: *Handler, it: *const objset.Pending, id: event.Id, key: ?objset.Key) void {
        h.identityEvent(it, id, null);
        // The session's own object, wherever a rename takes it (the
        // rescans' ownership rule).
        h.touched_ids.put(h.gpa, idKey(id), {}) catch {};
        if (key) |k| {
            h.created.add(k);
            h.stats.created_tracked += 1;
        } else h.stats.created_untracked += 1;
    }

    fn identityEvent(h: *Handler, it: *const objset.Pending, id: ?event.Id, reason: ?[]const u8) void {
        var cb: [64][]const u8 = undefined;
        _ = h.emit(.{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = it.step,
            .pid = it.pid,
            .chain = h.procs.chain(it.pid, &cb),
            .op = .identity,
            .path = it.path,
            .of = it.of,
            .id = id,
            .reason = reason,
        }, false) catch {};
        h.stats.identity_events += 1;
    }

    /// Identity of an existing target (objset.Key), null if not provable.
    fn targetKey(_: *Handler, t: *const Target) ?objset.Key {
        if (!t.exists) return null;
        if (t.stx.mask & sys.STATX_BTIME != 0) return objset.keyOf(&t.stx, null);
        var pb: [48]u8 = undefined;
        return objset.keyOf(&t.stx, meta.generationOf(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{t.fd}), t.stx.mode));
    }

    /// A pre-session object (or a directory holding one) now lives at
    /// `path`: every session-created directory above it holds one too.
    fn markAncestors(h: *Handler, path: []const u8) void {
        if (h.created.map.count() == 0) return;
        var zb: [PATH_MAX + 1]u8 = undefined;
        if (path.len >= zb.len) return;
        var end = path.len;
        while (std.mem.findScalarLast(u8, path[0..end], '/')) |i| {
            end = i;
            const dir = if (i == 0) "/" else path[0..i];
            @memcpy(zb[0..dir.len], dir);
            zb[dir.len] = 0;
            const dz: [*:0]const u8 = @ptrCast(&zb);
            var stx: sys.Statx = undefined;
            sys.statx(sys.AT_FDCWD, dz, sys.AT_SYMLINK_NOFOLLOW, &stx) catch continue;
            h.created.markHoldsPre(objset.keyOf(&stx, if (stx.mask & sys.STATX_BTIME == 0) meta.generationOf(dz, stx.mode) else null));
            if (i == 0) break;
        }
    }

    const moved_cap = 4096;

    /// `path` is, or is beneath, an entry of `moved`; or (`subtree`) an
    /// entry lies beneath it.
    fn holdsMoved(h: *const Handler, path: []const u8, subtree: bool) bool {
        if (h.moved_overflow) return true;
        for (h.moved.items) |m| {
            if (pathutil.isUnder(path, m)) return true;
            if (subtree and pathutil.isUnder(m, path)) return true;
        }
        return false;
    }

    /// A restorable object moved from `from` to record-only `to`; for a
    /// directory, entries of `moved` beneath `from` move along (the old
    /// entries stay: when in doubt, copy).
    fn moveRestorable(h: *Handler, from: []const u8, to: []const u8, is_dir: bool) void {
        h.addMoved(to);
        if (!is_dir) return;
        var i: usize = 0;
        while (i < h.moved.items.len) : (i += 1) {
            const m = h.moved.items[i];
            if (!pathutil.isUnder(m, from) or m.len == from.len) continue;
            const mapped = std.mem.concat(h.gpa, u8, &.{ to, m[from.len..] }) catch {
                h.moved_overflow = true;
                return;
            };
            defer h.gpa.free(mapped);
            h.addMoved(mapped);
        }
    }

    fn addMoved(h: *Handler, path: []const u8) void {
        if (h.moved_overflow) return;
        for (h.moved.items) |m| if (pathutil.isUnder(path, m)) return;
        if (h.moved.items.len >= moved_cap) {
            h.moved_overflow = true;
            return;
        }
        const owned = h.gpa.dupe(u8, path) catch {
            h.moved_overflow = true;
            return;
        };
        h.moved.append(h.gpa, owned) catch {
            h.gpa.free(owned);
            h.moved_overflow = true;
        };
    }

    /// The record-only class of the object at `path` (`stx`: its statx;
    /// null for a path that does not exist), or null when it must be
    /// captured as restorable: its class is restored; it is a file with
    /// other names (one may be restorable); a directory whose subtree may
    /// hold restorable paths; or something moved there from a restorable
    /// path in this session.
    pub fn recordOnlyAt(h: *const Handler, path: []const u8, stx: ?*const sys.Statx) ?pathclass.Class {
        const c = pathclass.classify(path);
        if (!pathclass.recordOnly(c)) return null;
        const is_dir = if (stx) |x| x.mode & sys.S_IFMT == sys.S_IFDIR else false;
        if (h.holdsMoved(path, is_dir)) return null;
        if (stx) |x| {
            if (is_dir) {
                if (!pathclass.subtreeRecordOnly(path)) return null;
            } else if (x.nlink > 1) return null;
        }
        return c;
    }

    pub fn priorOf(h: *Handler, path: []const u8) ?u64 {
        return h.paths.get(path);
    }

    pub fn mark(h: *Handler, path: []const u8, seq: u64) void {
        if (!h.all_paths.contains(path)) {
            if (h.gpa.dupe(u8, path)) |owned| {
                h.all_paths.put(h.gpa, owned, {}) catch h.gpa.free(owned);
            } else |_| {}
        }
        if (h.paths.contains(path)) return;
        const owned = h.gpa.dupe(u8, path) catch return;
        h.paths.put(h.gpa, owned, seq) catch h.gpa.free(owned);
    }

    fn noteDev(h: *Handler, id: event.Id, path: []const u8) void {
        const g = h.devs.getOrPut(h.gpa, devKey(id)) catch return;
        if (g.found_existing) return;
        // The btrfs subvolume id now, while the path exists: a subvolume
        // deleted later in the session would leave nothing to ask.
        g.value_ptr.* = .{ .path = h.gpa.dupe(u8, path) catch "", .subvol_id = fsmap.btrfsSubvolId(path, devKey(id)) };
        h.new_devs = true;
    }

    /// A path written through an inherited fd (recorded as `uncaptured` at
    /// session start, outside `emit`): its device goes into meta.json and it
    /// gets a `final` event. Not marked as captured: a later open of the
    /// path still saves its original.
    pub fn noteInherited(h: *Handler, path: []const u8, id: event.Id) void {
        h.noteDev(id, path);
        // Written through by the session (unseen): its own, not external.
        h.putStr(&h.session_paths, path);
        h.touched_ids.put(h.gpa, idKey(id), {}) catch {};
        if (h.all_paths.contains(path)) return;
        const owned = h.gpa.dupe(u8, path) catch return;
        h.all_paths.put(h.gpa, owned, {}) catch h.gpa.free(owned);
    }

    /// A checkpoint starts a new capture interval (phase 2, D2): the first
    /// touch of a path after it records `before` again, the state at the
    /// checkpoint. Hard links are deduplicated per interval too.
    pub fn newInterval(h: *Handler) void {
        var it = h.paths.keyIterator();
        while (it.next()) |k| h.gpa.free(k.*);
        h.paths.clearRetainingCapacity();
        h.inodes.clearRetainingCapacity();
        h.linked.clearRetainingCapacity();
        h.parents.clearRetainingCapacity();
    }

    /// `path` gets a `final` event at session end (a directory whose times
    /// were recorded: rollback compares it with its end state).
    fn noteFinalPath(h: *Handler, path: []const u8) void {
        if (h.all_paths.contains(path)) return;
        const owned = h.gpa.dupe(u8, path) catch return;
        h.all_paths.put(h.gpa, owned, {}) catch h.gpa.free(owned);
    }

    pub fn emit(h: *Handler, ev_in: Event, sync: bool) !u64 {
        var ev = ev_in;
        if (ev.ppid == null) {
            if (h.procs.get(ev.pid)) |p| ev.ppid = p.ppid;
        }
        if (h.risk != null) h.riskTouch(&ev);
        if (ev.id) |id| if (ev.path) |p| h.noteDev(id, p);
        if (ev.to_id) |id| if (ev.to) |p| h.noteDev(id, p);
        const seq = h.writer.append(ev, sync) catch |e| {
            if (!h.warned_log_failure) {
                sys.stderrPrint("hostgraph: cannot write event log (errno {d}); failing mutating syscalls with EIO\n", .{sys.last_errno});
                h.warned_log_failure = true;
            }
            return e;
        };
        h.noteOwned(&ev);
        if (ev.found != null) {
            // Risk zone: a change of the session's step only when attributed.
            if (ev.attributed orelse false) h.changed_steps.put(h.gpa, ev.step, {}) catch {};
            return seq;
        }
        switch (ev.op) {
            .exec, .denied, .checkpoint, .step, .step_end, .identity, .held, .final, .left => {},
            // Only a commit is a change; a socket is not.
            .net => if (ev.objects != null and ev.outside_pid == null) h.changed_steps.put(h.gpa, ev.step, {}) catch {},
            .netstate => if (ev.steps) |ss| for (ss) |s| {
                h.changed_steps.put(h.gpa, s, {}) catch {};
            },
            else => h.changed_steps.put(h.gpa, ev.step, {}) catch {},
        }
        return seq;
    }

    // -------------------------------------------------------- risk zone

    fn idKey(id: event.Id) [4]u64 {
        var k: [4]u64 = .{ (@as(u64, id.dev_major) << 32) | id.dev_minor, id.ino, 0, 0 };
        if (id.btime) |t| {
            k[2] = @bitCast(t.sec);
            k[3] = @as(u64, t.nsec) | (1 << 40);
        } else if (id.gen) |g| k[3] = @as(u64, g) | (2 << 40);
        return k;
    }

    /// What the session itself touched, for the rescans: its paths,
    /// directories it renamed or removed (their trees), objects by
    /// identity (another name of a file it wrote). A rescan leaves them
    /// to the session's events. Not `all_paths`: that holds the paths of
    /// `external` events too. Also where it made directories, and the
    /// dpkg file lists it wrote.
    fn noteOwned(h: *Handler, ev: *const Event) void {
        if (ev.found != null) return; // not the session's: a rescan's record
        switch (ev.op) {
            .external, .final, .exec, .checkpoint, .step, .step_end, .identity, .denied, .net, .netstate, .sysctl, .left => return,
            else => {},
        }
        if (ev.op == .uncaptured and ev.for_op == null) return;
        if (ev.path) |p| h.putStr(&h.session_paths, p);
        if (ev.to) |p| h.putStr(&h.session_paths, p);
        const eff = if (ev.op == .uncaptured) (ev.for_op orelse ev.op) else ev.op;
        if (eff == .rename or eff == .rmdir) {
            if (ev.path) |p| h.putStr(&h.ns_dirs, p);
            if (ev.to) |p| h.putStr(&h.ns_dirs, p);
        }
        if (ev.id) |id| h.touched_ids.put(h.gpa, idKey(id), {}) catch {};
        if (ev.to_id) |id| h.touched_ids.put(h.gpa, idKey(id), {}) catch {};
        if (eff == .mkdir) {
            if (ev.path) |p| h.putStr(&h.dir_cands, p);
        } else if (eff == .rename) {
            // A directory renamed (its kind from `id`; unknown: looked at).
            const dir = if (ev.id) |id| id.kind == .dir else true;
            if (dir) if (ev.to) |p| h.putStr(&h.dir_cands, p);
        }
        for ([_]?[]const u8{ ev.path, ev.to }) |x| if (x) |p| h.notePkgList(p, ev.step);
    }

    const LISTS = "/var/lib/dpkg/info/";

    fn notePkgList(h: *Handler, path: []const u8, step: u32) void {
        if (!std.mem.startsWith(u8, path, LISTS) or !std.mem.endsWith(u8, path, ".list")) return;
        const name = path[LISTS.len .. path.len - ".list".len];
        if (name.len == 0 or std.mem.findScalar(u8, name, '/') != null) return;
        for (h.pkg_lists.items) |x| if (x.step == step and std.mem.eql(u8, x.pkg, name)) return;
        const owned = h.gpa.dupe(u8, name) catch return;
        h.pkg_lists.append(h.gpa, .{ .pkg = owned, .step = step }) catch h.gpa.free(owned);
    }

    fn putStr(h: *Handler, m: *std.StringHashMapUnmanaged(void), p: []const u8) void {
        if (m.contains(p)) return;
        const owned = h.gpa.dupe(u8, p) catch return;
        m.put(h.gpa, owned, {}) catch h.gpa.free(owned);
    }

    /// Paths other transactions of the state dir logged while this one
    /// ran (zone.concurrentPaths), read again at most once a second.
    fn concurrent(h: *Handler) *const zone.Concurrent {
        const now = PassStats.monoNs();
        if (h.cp_cache == null or now - h.cp_at > 1_000_000_000) {
            if (h.cp_arena) |*ar| ar.deinit();
            h.cp_arena = std.heap.ArenaAllocator.init(h.gpa);
            h.cp_cache = zone.concurrentPaths(h.cp_arena.?.allocator(), h.state_dir, h.tx_id, .{ .sec = h.start.sec, .nsec = @intCast(h.start.nsec) });
            h.cp_at = now;
        }
        return &h.cp_cache.?;
    }

    fn owns(ctx: *anyopaque, path: []const u8, id: event.Id) bool {
        const h: *Handler = @ptrCast(@alignCast(ctx));
        return zone.ownedBy(h, path, id, true);
    }

    /// An object no longer at its path: the session's doing?
    fn ownsGone(ctx: *anyopaque, path: []const u8, id: event.Id) bool {
        const h: *Handler = @ptrCast(@alignCast(ctx));
        return zone.ownedBy(h, path, id, false);
    }

    // zone.ownedBy's questions.
    pub fn sessionPath(h: *Handler, p: []const u8) bool {
        return h.session_paths.contains(p);
    }
    pub fn touchedId(h: *Handler, id: event.Id) bool {
        return h.touched_ids.contains(idKey(id));
    }
    pub fn nsDir(h: *Handler, p: []const u8) bool {
        return h.ns_dirs.contains(p);
    }

    /// The object at `p` now: a directory the session created (and
    /// whether it holds a pre-session object), or anything else. Cached
    /// for the rescan in progress.
    pub fn dirState(h: *Handler, p: []const u8) zone.DirState {
        if (h.scan) |sc| if (sc.states.get(p)) |x| return x;
        const st = h.dirStateNow(p);
        if (h.scan) |sc| {
            const a = sc.arena.allocator();
            sc.states.put(a, a.dupe(u8, p) catch return st, st) catch {};
        }
        return st;
    }

    fn dirStateNow(h: *Handler, p: []const u8) zone.DirState {
        if (h.created.map.count() == 0) return .other;
        var zb: [PATH_MAX + 1]u8 = undefined;
        if (p.len >= zb.len) return .other;
        @memcpy(zb[0..p.len], p);
        zb[p.len] = 0;
        const pz: [*:0]const u8 = @ptrCast(&zb);
        var stx: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, pz, sys.AT_SYMLINK_NOFOLLOW, &stx) catch return .other;
        if (stx.mode & sys.S_IFMT != sys.S_IFDIR) return .other;
        const k = objset.keyOf(&stx, if (stx.mask & sys.STATX_BTIME == 0) meta.generationOf(pz, stx.mode) else null) orelse return .other;
        const holds_pre = h.created.map.get(k) orelse return .other;
        return if (holds_pre) .created_holds_pre else .created;
    }

    /// The nearest directory above `path` that the session created, or
    /// null.
    fn underOf(h: *Handler, path: []const u8) ?[]const u8 {
        var p = path;
        while (std.fs.path.dirname(p)) |up| : (p = up) {
            if (up.len <= 1) return null;
            if (h.dirState(up) != .other) return up;
        }
        return null;
    }

    fn ownsPath(ctx: *anyopaque, path: []const u8) bool {
        const h: *Handler = @ptrCast(@alignCast(ctx));
        return h.session_paths.contains(path);
    }

    /// A walk of created directories: also what an earlier rescan
    /// reported (the checkpoint's new entries are not new at the end).
    fn ownsOrReported(ctx: *anyopaque, path: []const u8, id: event.Id) bool {
        const h: *Handler = @ptrCast(@alignCast(ctx));
        return h.reported_ids.contains(idKey(id)) or zone.ownedBy(h, path, id, true);
    }

    fn prunes(ctx: *anyopaque, id: event.Id) bool {
        const h: *Handler = @ptrCast(@alignCast(ctx));
        return h.capped_ids.contains(idKey(id));
    }

    const Attribution = struct { attributed: bool, step: u32 = 0, by: ?[]const u8 = null, reason: ?[]const u8 = null };

    const NO_CLIENT = "no daemon client of the session ran when it changed";

    /// Whether a daemon client of the session made a change: `t` (the new
    /// object's ctime) falls in the run of one. Never for a unit link (the
    /// unit step's), nor a path another transaction running meanwhile
    /// logged.
    fn attribute(h: *Handler, a: std.mem.Allocator, path: []const u8, link: bool, t: event.Time) Attribution {
        if (h.neverAttributed(a, path, link)) |at| return at;
        const w = h.windows orelse return .{ .attributed = false, .reason = NO_CLIENT };
        const win = w.at(t, h.clock_res_ns) orelse return .{ .attributed = false, .reason = NO_CLIENT };
        return .{ .attributed = true, .step = win.step, .by = win.label };
    }

    /// Never the session's, whatever the times: a unit link, a path
    /// another transaction running meanwhile logged.
    fn neverAttributed(h: *Handler, a: std.mem.Allocator, path: []const u8, link: bool) ?Attribution {
        if (link and systemd.isUnitLinkPath(path)) return .{ .attributed = false, .reason = "a unit link: the unit step rolls it back (unit snapshots)" };
        const cc = h.concurrent();
        if (cc.paths.get(path)) |other| return .{ .attributed = false, .reason = std.fmt.allocPrint(a, "transaction {s}, running at the same time, logged this path", .{other}) catch "another transaction logged this path" };
        if (cc.unread) |f| return .{ .attributed = false, .reason = std.fmt.allocPrint(a, "{s} cannot be read: whether another transaction logged this path is not known", .{f}) catch "another transaction's log cannot be read" };
        return null;
    }

    const NO_CLIENT_BORN = "no daemon client of the session ran when it was made, and no unit the session started explains it";

    /// Whether a new entry (`created`, in the risk zone or in a directory
    /// the session created) is the session's, by its birth time (its
    /// ctime moves whenever a directory's entries change): (a) born in
    /// the run of a daemon client; (b) beneath a directory the session
    /// created (`under`), born at or after the start of a client that
    /// started or restarted a unit that is now active or failed, when
    /// `under` is in the file list of the package that ships the unit's
    /// file or of one installed in that client's step. Never without a
    /// birth time, nor born before the session (moved in), nor a new
    /// subtree over the caps.
    fn attributeCreated(h: *Handler, a: std.mem.Allocator, d: zone.Diff, under: ?[]const u8) Attribution {
        if (d.capped) |why| return .{ .attributed = false, .reason = why };
        const st = d.stx.?;
        if (h.neverAttributed(a, d.path, event.kindFromMode(st.mode) == .symlink)) |at| return at;
        if (st.mask & sys.STATX_BTIME == 0) return .{ .attributed = false, .reason = "no birth time (the filesystem records none): when it was made is unknown" };
        const bt = event.Time.of(&st.btime);
        if (bt.sec < h.start.sec or (bt.sec == h.start.sec and bt.nsec < h.start.nsec))
            return .{ .attributed = false, .reason = "born before the session started: a pre-session object moved in" };
        const w = h.windows orelse return .{ .attributed = false, .reason = NO_CLIENT_BORN };
        if (w.at(bt, h.clock_res_ns)) |win| return .{ .attributed = true, .step = win.step, .by = win.label };
        if (under) |u| if (h.ruleB(a, w, u, bt)) |at| return at;
        return .{ .attributed = false, .reason = NO_CLIENT_BORN };
    }

    fn ruleB(h: *Handler, a: std.mem.Allocator, w: *const zone.Windows, under: []const u8, bt: event.Time) ?Attribution {
        const pad: i128 = @as(i128, h.clock_res_ns) + 1_000_000;
        const btn = @as(i128, bt.sec) * 1_000_000_000 + bt.nsec;
        var i = w.list.items.len;
        while (i > 0) {
            i -= 1;
            const win = &w.list.items[i];
            if (win.units.len == 0) continue;
            if (btn < @as(i128, win.start.sec) * 1_000_000_000 + win.start.nsec - pad) continue;
            const us = h.unitsNow() orelse return null;
            var typed: systemd.Names = .empty;
            for (win.units) |u| typed.put(a, u, {}) catch return null;
            var units = (systemd.meant(a, &typed, &.{us}) catch return null).keyIterator();
            while (units.next()) |k| {
                const u = k.*;
                if (!us.active(u) and !us.failed(u)) continue;
                if (!h.packagedDir(u, win.step, under)) continue;
                return .{ .attributed = true, .step = win.step, .by = std.fmt.allocPrint(a, "{s} (started by {s})", .{ u, win.label }) catch win.label };
            }
        }
        return null;
    }

    /// The unit snapshot of this rescan.
    fn unitsNow(h: *Handler) ?systemd.Snapshot {
        const sc = h.scan orelse return null;
        if (!sc.units_loaded) {
            sc.units_loaded = true;
            const name = h.units_snapshot orelse return null;
            if (h.tx_dirfd < 0) return null;
            const text = readAll(sc.arena.allocator(), h.tx_dirfd, name, 64 << 20) orelse return null;
            sc.units = systemd.parse(sc.arena.allocator(), text) catch null;
        }
        return sc.units;
    }

    /// `dir` is in the file list of the package that ships `unit`'s file,
    /// or of a package whose list the session wrote in `step`.
    fn packagedDir(h: *Handler, unit: []const u8, step: u32, dir: []const u8) bool {
        const sc = h.scan orelse return false;
        for (h.pkg_lists.items) |x| if (x.step == step and sc.listHas(x.pkg, dir)) return true;
        const files = systemd.packagedUnitPaths(sc.arena.allocator(), unit) catch return false;
        // The session's packages first, then every package.
        for (h.pkg_lists.items) |x| for (files) |f| if (sc.listHas(x.pkg, f)) return sc.listHas(x.pkg, dir);
        const owner = sc.ownerOf(files) orelse return false;
        return sc.listHas(owner, dir);
    }

    /// The manifest entry's original into undo/ (from the tar, checked
    /// against its hash; already there after a checkpoint). Null when
    /// there is no content to restore from.
    fn riskOriginal(h: *Handler, a: std.mem.Allocator, e: *const zone.Entry) ?[]const u8 {
        if (e.kind != .file) return "";
        if (e.capped != null) return null;
        if (e.in_undo) return if (e.sha256 != null) "" else null;
        const m = h.risk.?;
        const data = m.content(a, e) orelse return null;
        const mfd = sys.memfdCreate("hostgraph-risk") catch return null;
        defer sys.close(mfd);
        sys.writeAll(mfd, data) catch return null;
        const cf = h.stats.captured_files;
        const df = h.stats.deduplicated_files;
        const bc = h.stats.bytes_copied;
        const r = h.store.save(mfd, data.len);
        h.stats.captured_files = cf;
        h.stats.deduplicated_files = df;
        h.stats.bytes_copied = bc;
        h.stats.risk_originals += 1;
        return switch (r) {
            .saved => "",
            .uncaptured => null,
        };
    }

    /// `but`: a field to leave out (the hash of a content that is not in
    /// `undo/`).
    fn valueText(a: std.mem.Allocator, v: @import("../view/jsonread.zig").Value, but: ?[]const u8) ?[]const u8 {
        var buf: std.ArrayList(u8) = .empty;
        var w = @import("../events/json.zig").W{ .buf = &buf, .gpa = a };
        writeValue(&w, v, but) catch return null;
        return buf.items;
    }

    fn forOp(change: zone.Change, kind: event.FileKind) Op {
        return switch (change) {
            .modified => if (kind == .dir) .chmod else .write,
            .created => switch (kind) {
                .dir => .mkdir,
                .symlink => .symlink,
                else => .create,
            },
            .removed, .replaced => if (kind == .dir) .rmdir else .unlink,
        };
    }

    /// One change outside the session in the risk zone, as events:
    /// `modified` and `removed` with the pre-copy's original copied to
    /// undo/ first, `created` with an `identity`, `replaced` as a
    /// removal and a creation attributed together. A change whose
    /// original has no copy (a cap, an unreadable pre-copy) is
    /// `uncaptured` (for: its op), and the creation of a replace is then
    /// unattributed too. Not synced here: the event the session's syscall
    /// waits for (a first touch), the checkpoint, or the end's flush
    /// makes it durable with the log prefix before it.
    fn external(h: *Handler, a: std.mem.Allocator, d: zone.Diff, found: []const u8) void {
        const e = d.entry;
        const new_kind: ?event.FileKind = if (d.stx) |st| event.kindFromMode(st.mode) else null;
        const under = h.underOf(d.path);
        var at: Attribution = switch (d.change) {
            .removed => .{ .attributed = false, .reason = "a removal: there is no time to attribute it by" },
            .created => h.attributeCreated(a, d, under),
            .modified, .replaced => h.attribute(a, d.path, (new_kind == .symlink) or (e != null and e.?.kind == .symlink), event.Time.of(&d.stx.?.ctime)),
        };
        var uncaptured: ?[]const u8 = null;
        if (d.change != .created) {
            if (h.riskOriginal(a, e.?) == null) {
                const cap = e.?.capped;
                uncaptured = if (cap != null and std.mem.eql(u8, cap.?, "size"))
                    "risk-zone cap: over 1 MiB, no copy at session start"
                else if (cap != null)
                    "risk-zone cap: over 64 MiB in all, no copy at session start"
                else
                    "risk zone: the pre-copy of it is unreadable";
            }
        }
        if (d.change != .created) {
            var ev = h.externalEvent(a, d.path, if (d.change == .replaced) .removed else d.change, e.?.kind, at, found);
            ev.under = under;
            ev.before_raw = valueText(a, e.?.before, if (uncaptured != null) "sha256" else null);
            ev.id_raw = valueText(a, e.?.id, null);
            if (uncaptured) |r| {
                ev.op = .uncaptured;
                ev.attributed = null;
                ev.by = null;
                ev.reason = r;
                ev.step = 0;
                h.stats.uncaptured += 1;
            }
            _ = h.emit(ev, false) catch return;
        }
        if (d.change == .created or d.change == .replaced) {
            if (uncaptured != null) at = .{ .attributed = false, .reason = "it replaced a file with no copy (see the uncaptured event before)" };
            var ev = h.externalEvent(a, d.path, .created, new_kind.?, at, found);
            ev.id = d.id;
            ev.under = under;
            const seq = h.emit(ev, false) catch return;
            if (d.id) |id| {
                _ = h.emit(.{ .seq = 0, .ts_sec = 0, .ts_nsec = 0, .step = ev.step, .pid = h.procs.supervisor, .chain = &.{}, .op = .identity, .path = d.path, .of = seq, .id = id }, false) catch {};
                h.reported_ids.put(h.gpa, idKey(id), {}) catch {};
                if (d.capped != null) h.capped_ids.put(h.gpa, idKey(id), {}) catch {};
            }
        }
        h.noteFinalPath(d.path);
    }

    fn externalEvent(h: *Handler, a: std.mem.Allocator, path: []const u8, change: zone.Change, kind: event.FileKind, at: Attribution, found: []const u8) Event {
        _ = a;
        h.stats.external_events += 1;
        return .{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = if (at.attributed) at.step else 0,
            .pid = h.procs.supervisor,
            .chain = &.{},
            .op = .external,
            .for_op = forOp(change, kind),
            .path = path,
            .change = @tagName(change),
            .attributed = at.attributed,
            .by = at.by,
            .reason = at.reason,
            .found = found,
        };
    }

    /// A first touch by the session of a path in the risk zone: if it is
    /// no longer as the pre-copy has it, something outside the session
    /// changed it before: an `external` event first, so the session's
    /// event finds that state as its `before`.
    fn riskTouch(h: *Handler, ev: *const Event) void {
        if (ev.found != null) return; // a risk-zone record itself
        switch (ev.op) {
            .external, .final, .exec, .checkpoint, .step, .step_end, .identity, .held, .net, .netstate, .denied, .sysctl, .left => return,
            else => {},
        }
        if (ev.op == .uncaptured and ev.for_op == null) return;
        if (ev.path) |p| h.riskTouchOne(p);
        if (ev.to) |p| h.riskTouchOne(p);
    }

    fn riskTouchOne(h: *Handler, path: []const u8) void {
        const m = h.risk.?;
        if (h.session_paths.contains(path) or h.risk_checked.contains(path)) return;
        if (!m.covered(path)) return;
        var ar = std.heap.ArenaAllocator.init(h.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        const pz = a.dupeSentinel(u8, path, 0) catch return;
        const pfd = sys.open(pz, sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch -1;
        defer if (pfd >= 0) sys.close(pfd);
        // Not looked at is not gone: nothing to say about it.
        if (pfd < 0 and sys.last_errno != sys.ENOENT and sys.last_errno != sys.ENOTDIR) return;
        var stx: sys.Statx = undefined;
        if (pfd >= 0) sys.fstatx(pfd, &stx) catch return;
        const exists = pfd >= 0;
        h.putStr(&h.risk_checked, path);
        // What the session made through another name (an inode it wrote,
        // a tree it renamed or removed): its own events, as in a rescan.
        if (m.get(path)) |x| {
            if (!exists) {
                if (ownsGone(h, path, zone.entryId(x))) return;
                return h.external(a, .{ .path = path, .change = .removed, .entry = x }, "touch");
            }
            const id = meta.idOfFd(pfd, &stx);
            if (owns(h, path, id)) return;
            switch (zone.compare(a, x, pfd, path, &stx, zone.isRacy(m, x, h.clock_res_ns))) {
                .same, .unread => {},
                .changed => h.external(a, .{ .path = path, .change = .modified, .entry = x, .stx = stx, .id = id }, "touch"),
                .replaced => h.external(a, .{ .path = path, .change = .replaced, .entry = x, .stx = stx, .id = id }, "touch"),
            }
        } else if (exists) {
            const id = meta.idOfFd(pfd, &stx);
            if (owns(h, path, id)) return;
            h.external(a, .{ .path = path, .change = .created, .stx = stx, .id = id }, "touch");
        }
    }

    /// Walk the risk zone against the pre-copy (at a checkpoint, before
    /// its event; at session end, before the `final` events): every
    /// difference the session did not make becomes an `external` event.
    /// At a checkpoint the changed paths' state now is saved and replaces
    /// their manifest entries: the next interval starts from it.
    pub fn riskRescan(h: *Handler, found: []const u8) void {
        const end = std.mem.eql(u8, found, "end");
        // Identities still pending first: a session object not yet known
        // by its identity would look like someone else's (at the end every
        // one is resolved; at a checkpoint an object not there yet stays
        // pending).
        h.look(if (end) .end else .now);
        var sc = Scan{ .arena = std.heap.ArenaAllocator.init(h.gpa) };
        defer sc.arena.deinit();
        h.scan = &sc;
        defer h.scan = null;
        if (h.risk) |m| {
            const t0 = PassStats.monoNs();
            defer h.stats.risk_rescan_ns += PassStats.monoNs() - t0;
            var ar = std.heap.ArenaAllocator.init(h.gpa);
            defer ar.deinit();
            const a = ar.allocator();
            var unread: zone.Unread = .{};
            const diffs = zone.rescan(m, a, .{ .ctx = h, .f = owns, .by_path = ownsPath, .prune = prunes, .gone = ownsGone }, h.clock_res_ns, &unread) catch &.{};
            h.rescanUnread(a, unread, found);
            for (diffs) |d| {
                h.external(a, d, found);
                if (std.mem.eql(u8, found, "checkpoint")) h.riskAdvance(d);
            }
        }
        const t1 = PassStats.monoNs();
        h.createdRescan(found);
        const dt = PassStats.monoNs() - t1;
        h.stats.created_rescan_ns += dt;
        if (end) h.stats.created_rescan_end_ns += dt;
    }

    /// Walk the directories the session created that are still there
    /// (the topmost, outside what the risk zone's rescan covers): every
    /// entry the session does not own is new outside the session
    /// (`external`, `created`), attributed by attributeCreated.
    fn createdRescan(h: *Handler, found: []const u8) void {
        if (h.dir_cands.count() == 0 or h.created.map.count() == 0) return;
        var ar = std.heap.ArenaAllocator.init(h.gpa);
        defer ar.deinit();
        const a = ar.allocator();
        var live: std.StringHashMapUnmanaged(void) = .empty;
        var it = h.dir_cands.keyIterator();
        while (it.next()) |k| {
            h.stats.created_rescan_candidates += 1;
            if (h.dirState(k.*) != .other) live.put(a, k.*, {}) catch return;
        }
        var roots: std.ArrayList([]const u8) = .empty;
        var li = live.keyIterator();
        outer: while (li.next()) |k| {
            var p = k.*;
            while (std.fs.path.dirname(p)) |up| : (p = up) {
                if (live.contains(up)) continue :outer;
                if (up.len <= 1) break;
            }
            if (h.risk) |m| if (m.covered(k.*)) continue;
            roots.append(a, k.*) catch return;
        }
        if (roots.items.len == 0) return;
        std.mem.sort([]const u8, roots.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        h.stats.created_rescan_dirs += roots.items.len;
        const v0 = zone.visited_count;
        var unread: zone.Unread = .{};
        const diffs = zone.rescanDirs(a, roots.items, .{ .ctx = h, .f = ownsOrReported, .by_path = ownsPath, .prune = prunes }, h.state_dir, h.clock_res_ns, &unread) catch return;
        h.rescanUnread(a, unread, found);
        h.stats.created_rescan_entries += zone.visited_count - v0;
        for (diffs) |d| h.external(a, d, found);
    }

    /// What a rescan could not look at: one event for all of it.
    fn rescanUnread(h: *Handler, a: std.mem.Allocator, u: zone.Unread, found: []const u8) void {
        if (u.n == 0) return;
        h.stats.uncaptured += 1;
        _ = h.emit(.{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = 0,
            .pid = h.procs.supervisor,
            .chain = &.{},
            .op = .uncaptured,
            .path = null,
            .for_op = .external,
            .change = "not compared",
            .found = found,
            .reason = std.fmt.allocPrint(a, "{d} path{s} could not be looked at (errno {d}), the first {s}: what something else changed there is not known", .{ u.n, if (u.n == 1) "" else "s", u.errno, u.first }) catch "paths could not be looked at",
        }, false) catch {};
    }

    /// After a checkpoint's rescan: the path's state now becomes its
    /// manifest entry (content saved to undo/ like a capture).
    fn riskAdvance(h: *Handler, d: zone.Diff) void {
        const m = h.risk.?;
        if (d.change == .removed) {
            if (m.entries.fetchRemove(d.path)) |_| {}
            return;
        }
        const ma = m.arena.allocator();
        const pz = ma.dupeSentinel(u8, d.path, 0) catch return;
        const pfd = sys.open(pz, sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch return;
        defer sys.close(pfd);
        var stx: sys.Statx = undefined;
        sys.fstatx(pfd, &stx) catch return;
        var b = event.Before{ .kind = event.kindFromMode(stx.mode), .mode = stx.mode & 0o7777, .uid = stx.uid, .gid = stx.gid, .size = stx.size, .nlink = stx.nlink, .ino = stx.ino };
        _ = meta.fill(ma, &b, pfd, d.path, &stx);
        var capped: ?[]const u8 = null;
        switch (b.kind) {
            .file => switch (h.store.save(pfd, stx.size)) {
                .saved => |sv| b.sha256 = sv.sha256,
                // Not looked at: `riskOriginal` says there is no copy.
                .uncaptured => if (h.store.look == null) {
                    capped = "size";
                },
            },
            .symlink => {
                const lb = ma.alloc(u8, PATH_MAX) catch return;
                b.link = ma.dupe(u8, sys.readlinkat(pfd, "", lb) catch "") catch null;
            },
            else => {},
        }
        var bt: std.ArrayList(u8) = .empty;
        var w = @import("../events/json.zig").W{ .buf = &bt, .gpa = ma };
        event.writeBefore(&w, b) catch return;
        var it: std.ArrayList(u8) = .empty;
        var wi = @import("../events/json.zig").W{ .buf = &it, .gpa = ma };
        event.writeId(&wi, "x", meta.idOfFd(pfd, &stx)) catch return;
        const jr = @import("../view/jsonread.zig");
        const bv = jr.parse(ma, bt.items) catch return;
        const idv = (jr.parse(ma, std.mem.concat(ma, u8, &.{ "{", it.items, "}" }) catch return) catch return).get("x") orelse return;
        var tb: [32]u8 = undefined;
        var db: [32]u8 = undefined;
        const xs = if (b.xattrs) |x| (event.xattrsHash(ma, x) catch null) else null;
        const e = zone.Entry{
            .zone = m.zoneOf(d.path) orelse 0,
            .kind = b.kind,
            .mode = b.mode,
            .uid = b.uid,
            .gid = b.gid,
            .size = b.size,
            .ino = stx.ino,
            .dev = ma.dupe(u8, std.fmt.bufPrint(&db, "{d}:{d}", .{ stx.dev_major, stx.dev_minor }) catch "") catch "",
            .mtime = ma.dupe(u8, event.Time.of(&stx.mtime).format(&tb)) catch "",
            .ctime = ma.dupe(u8, event.Time.of(&stx.ctime).format(&tb)) catch "",
            .sha256 = if (b.sha256) |hh| (ma.dupe(u8, &hh) catch null) else null,
            .link = b.link,
            .xattrs_sha256 = if (xs) |x| (ma.dupe(u8, &x) catch null) else null,
            .flags = if (b.flags) |f| @intCast(f) else null,
            .id = idv,
            .before = bv,
            .tar_off = null,
            .tar_size = 0,
            .capped = capped,
            .in_undo = true,
        };
        const key = if (m.entries.getKey(d.path)) |k| k else (ma.dupe(u8, d.path) catch return);
        m.entries.put(ma, key, e) catch {};
    }

    /// Open files of the session a checkpoint could not look at: what is
    /// written through them later has no state to go back to, so say so.
    /// A process or fd that is gone is no failure.
    fn heldUnread(h: *Handler, pid: ?i32, errno: u16) void {
        if (errno == sys.ENOENT or errno == sys.ESRCH) return;
        _ = h.arena.reset(.retain_capacity);
        const a = h.arena.allocator();
        var cb: [64][]const u8 = undefined;
        h.stats.uncaptured += 1;
        _ = h.emit(.{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = if (pid) |p| h.procs.stepOf(p) else 0,
            .pid = pid orelse h.procs.root,
            .chain = h.procs.chain(pid orelse h.procs.root, &cb),
            .op = .uncaptured,
            .path = null,
            .for_op = .held,
            .sys = "checkpoint",
            .reason = std.fmt.allocPrint(a, "files held open for writing at the checkpoint could not be looked at (errno {d}): their state then is not saved", .{errno}) catch "files held open for writing at the checkpoint could not be looked at",
        }, true) catch {};
    }

    /// One fd of a session process, for checkpointCapture.
    fn heldOne(h: *Handler, pid: i32, fdn: i32, seen: *std.AutoHashMapUnmanaged([2]u64, void)) void {
        _ = h.arena.reset(.retain_capacity);
        const a = h.arena.allocator();
        var ib: [64]u8 = undefined;
        var info: [512]u8 = undefined;
        const fi = sys.readFile(sys.bufPrintZ(&ib, "/proc/{d}/fdinfo/{d}", .{ pid, fdn }), &info) catch return h.heldUnread(pid, sys.last_errno);
        const fl = pathutil.fdinfoFlags(fi) orelse return;
        if (fl & sys.O_ACCMODE == sys.O_RDONLY) return;
        // O_PATH open through the magic link: exactly the object of the fd.
        const ofd = sys.open(sys.bufPrintZ(&ib, "/proc/{d}/fd/{d}", .{ pid, fdn }), sys.O_PATH | sys.O_CLOEXEC, 0) catch return h.heldUnread(pid, sys.last_errno);
        var t = Target{ .fd = ofd, .exists = true };
        defer t.deinit();
        sys.fstatx(ofd, &t.stx) catch return h.heldUnread(pid, sys.last_errno);
        if (!t.isKind(sys.S_IFREG) or t.stx.nlink == 0) return; // pipes, ttys, deleted files
        const key = [2]u64{ (@as(u64, t.stx.dev_major) << 32) | t.stx.dev_minor, t.stx.ino };
        if (seen.contains(key)) return;
        seen.put(h.gpa, key, {}) catch {}; // looked at twice
        var pb: [48]u8 = undefined;
        const pbuf: []u8 = a.alloc(u8, PATH_MAX) catch return h.heldUnread(pid, sys.ENOMEM);
        t.path = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{ofd}), pbuf) catch return h.heldUnread(pid, sys.last_errno);
        if (t.path.len == 0 or t.path[0] != '/') return;
        if (pathutil.isOwn(t.path, h.state_dir)) return;
        t.fstype = sys.fstatfsType(ofd) catch 0;
        if (h.priorOf(t.path) != null) return; // already captured in this interval
        const ro = h.recordOnlyAt(t.path, &t.stx);
        const s = h.snap(&t, ro == null);
        var cb: [64][]const u8 = undefined;
        var ev = Event{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = h.procs.stepOf(pid),
            .pid = pid,
            .chain = h.procs.chain(pid, &cb),
            .op = .held,
            .path = t.path,
            .sys = "checkpoint",
            .fd = fdn,
            .flags = fl,
            .id = meta.idOfFd(ofd, &t.stx),
            .before = s.before,
            .record_only = if (ro) |c| c.name() else null,
        };
        if (s.uncaptured) |r| {
            h.stats.uncaptured += 1;
            ev.for_op = .held;
            ev.op = .uncaptured;
            ev.reason = r;
            ev.before.?.sha256 = null;
        }
        // Record-only: group-committed (D8); the checkpoint event after the
        // held ones is synced anyway.
        const seq = h.emit(ev, ro == null or h.fsync_policy == .all) catch return;
        h.stats.held_events += 1;
        h.mark(t.path, seq);
        s.commit(h, seq);
    }

    /// At session end (the cgroup is empty): resolve the identities still
    /// pending, then append one `final` event per path the session touched,
    /// with the state found there now (phase 2, D1). Group-committed; the
    /// caller flushes before meta.json says `finished`. An error: not on disk.
    pub fn writeFinal(h: *Handler) !void {
        const t0 = PassStats.monoNs();
        defer h.stats.final_ns += PassStats.monoNs() - t0;
        h.look(.end);
        var list: std.ArrayList([]const u8) = .empty;
        defer list.deinit(h.gpa);
        var it = h.all_paths.keyIterator();
        while (it.next()) |k| try list.append(h.gpa, k.*);
        std.mem.sort([]const u8, list.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        for (list.items) |*p| h.finalOne(p);
        try fsmap.onDisk(h.arena.allocator(), list.items);
    }

    /// What could not be looked at says so, and is not synced (`at` = "").
    fn finalOne(h: *Handler, at: *[]const u8) void {
        const path = at.*;
        _ = h.arena.reset(.retain_capacity);
        const a = h.arena.allocator();
        var ev = Event{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = 0,
            .pid = h.procs.supervisor,
            .chain = &.{},
            .op = .final,
            .path = path,
        };
        defer {
            _ = h.emit(ev, false) catch {};
            h.stats.final_events += 1;
            if (ev.reason != null) at.* = "";
        }
        // A key under /proc/sys: its value now.
        if (sysctl.relOf(path)) |rel| {
            ev.key = sysctl.keyOf(a, rel) catch null;
            ev.value = sysctl.readRel(a, rel);
            if (ev.value == null) ev.reason = "unreadable";
            return;
        }
        const pz = a.dupeSentinel(u8, path, 0) catch return;
        const fd = sys.open(pz, sys.O_PATH | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch {
            if (sys.last_errno != sys.ENOENT and sys.last_errno != sys.ENOTDIR)
                ev.reason = std.fmt.allocPrint(a, "unreadable: errno {d}", .{sys.last_errno}) catch "unreadable";
            return;
        };
        defer sys.close(fd);
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch {
            ev.reason = std.fmt.allocPrint(a, "unreadable: errno {d}", .{sys.last_errno}) catch "unreadable";
            return;
        };
        const fstype = sys.fstatfsType(fd) catch 0;
        const k = event.kindFromMode(stx.mode);
        // Record-only by the path at session end, by the same test as
        // capture: stat fields and identity only, no content hash (show
        // never calls it "edited later"). Anything capture would copy there
        // (moved from a restorable path, a file with other names, a
        // directory whose subtree may hold restorable paths) gets a full
        // state, so rollback compares its content by hash.
        const ro_class = h.recordOnlyAt(path, &stx);
        var b = event.Before{
            .kind = k,
            .mode = stx.mode & 0o7777,
            .uid = stx.uid,
            .gid = stx.gid,
            .size = stx.size,
            .nlink = stx.nlink,
            .ino = stx.ino,
        };
        ev.id = meta.idOfFd(fd, &stx);
        if (ro_class) |ro| {
            ev.record_only = ro.name();
            b.atime = event.Time.of(&stx.atime);
            b.mtime = event.Time.of(&stx.mtime);
            b.ctime = event.Time.of(&stx.ctime);
            ev.state = b;
            h.stats.final_record_only += 1;
            return;
        }
        if (resolve.isPseudoFs(fstype)) {
            b.atime = event.Time.of(&stx.atime);
            b.mtime = event.Time.of(&stx.mtime);
            b.ctime = event.Time.of(&stx.ctime);
        } else {
            _ = meta.fill(a, &b, fd, path, &stx);
            if (b.xattrs) |xs| b.xattrs_sha256 = event.xattrsHash(a, xs) catch null;
            b.xattrs = null;
            b.xattrs_unreadable = &.{};
        }
        switch (k) {
            .file => if (!resolve.isPseudoFs(fstype) and stx.size <= h.store.max_copy_size) {
                // The package database's end state is kept too (the
                // package diff, docs/events.md -> End state), under the
                // hash `final` records; not counted as an original.
                if (std.mem.eql(u8, path, @import("../pkg/txpkg.zig").status_path)) {
                    const cf = h.stats.captured_files;
                    const df = h.stats.deduplicated_files;
                    const bc = h.stats.bytes_copied;
                    const r = h.store.save(fd, stx.size);
                    h.stats.captured_files = cf;
                    h.stats.deduplicated_files = df;
                    h.stats.bytes_copied = bc;
                    switch (r) {
                        .saved => |s| {
                            b.sha256 = s.sha256;
                            h.stats.final_saved += 1;
                        },
                        .uncaptured => b.sha256 = h.hashFile(fd),
                    }
                } else b.sha256 = h.hashFile(fd);
            },
            .symlink => {
                const buf: []u8 = a.alloc(u8, PATH_MAX) catch return;
                b.link = sys.readlinkat(fd, "", buf) catch null;
            },
            else => {},
        }
        ev.state = b;
    }

    /// sha256 of the regular file behind an O_PATH fd (null: unreadable).
    fn hashFile(h: *Handler, opath: sys.fd_t) ?[64]u8 {
        var pb: [48]u8 = undefined;
        const p = sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{opath});
        const fd = sys.open(p, sys.O_RDONLY | sys.O_NOATIME | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch
            sys.open(p, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_CLOEXEC, 0) catch return null;
        defer sys.close(fd);
        var hs = std.crypto.hash.sha2.Sha256.init(.{});
        while (true) {
            const n = sys.read(fd, h.store.buf) catch return null;
            if (n == 0) break;
            hs.update(h.store.buf[0..n]);
            h.stats.final_bytes_hashed += n;
        }
        var d: [32]u8 = undefined;
        hs.final(&d);
        return std.fmt.bytesToHex(d, .lower);
    }

    /// Original state of an existing object: metadata, full metadata
    /// (meta.zig), and the content saved to the undo store (regular files),
    /// or the link target (symlinks). `copy` false: a record-only object,
    /// whose content is not saved. Allocations live in the arena.
    pub fn snap(h: *Handler, t: *Target, copy: bool) Snap {
        const a = h.arena.allocator();
        const k = event.kindFromMode(t.stx.mode);
        var s = Snap{ .before = .{
            .kind = k,
            .mode = t.stx.mode & 0o7777,
            .uid = t.stx.uid,
            .gid = t.stx.gid,
            .size = t.stx.size,
            .nlink = t.stx.nlink,
            .ino = t.stx.ino,
        } };
        if (resolve.isPseudoFs(t.fstype)) {
            // /proc, /sys, cgroupfs: times only; their xattrs and flags are
            // not state we could restore.
            s.before.atime = event.Time.of(&t.stx.atime);
            s.before.mtime = event.Time.of(&t.stx.mtime);
            s.before.ctime = event.Time.of(&t.stx.ctime);
        } else if (meta.fill(a, &s.before, t.fd, t.path, &t.stx)) |e| {
            // A file's content is read below, and says so itself.
            if (copy and !barredBy(e)) s.look = e;
            if (copy and k == .dir) s.uncaptured = std.fmt.allocPrint(a, "inode flags unreadable: errno {d}", .{e}) catch "inode flags unreadable";
        }
        if (!copy) {
            h.stats.record_only += 1;
            if (k == .file) h.stats.record_only_bytes += t.stx.size;
            if (k == .symlink) {
                const buf: []u8 = a.alloc(u8, PATH_MAX) catch &.{};
                s.before.link = sys.readlinkat(t.fd, "", buf) catch null;
            }
            return s;
        }
        switch (k) {
            .file => {
                const key = inodeKey(&t.stx);
                if (key) |ik| if (h.inodes.get(ik)) |seq| {
                    // A hardlink of a file whose original we already saved.
                    s.before.same_inode_as = seq;
                    return s;
                };
                if (resolve.isPseudoFs(t.fstype)) {
                    s.uncaptured = std.fmt.allocPrint(a, "file on {s} filesystem: content not saved", .{resolve.fsName(t.fstype)}) catch "pseudo filesystem";
                } else switch (h.store.save(t.fd, t.stx.size)) {
                    .saved => |r| {
                        s.before.sha256 = r.sha256;
                        s.before.size = r.size;
                        s.inode = key;
                    },
                    .uncaptured => |r| {
                        s.uncaptured = a.dupe(u8, r) catch "copy failed";
                        if (h.store.look) |e| s.look = e;
                    },
                }
            },
            .symlink => {
                const buf: []u8 = a.alloc(u8, PATH_MAX) catch &.{};
                if (sys.readlinkat(t.fd, "", buf)) |l| {
                    s.before.link = l;
                } else |_| {
                    if (!barredBy(sys.last_errno)) s.look = sys.last_errno;
                    s.uncaptured = std.fmt.allocPrint(a, "symlink target unreadable: errno {d}", .{sys.last_errno}) catch "symlink target unreadable";
                }
            },
            .blk => s.uncaptured = "block device",
            else => {},
        }
        return s;
    }
};

pub const PassStats = @import("../tx/stats.zig");

/// The checkpoint part of capture (phase 2, D2): start a new capture
/// interval, then record a `held` event (with the file's state saved now)
/// for every regular file a session process holds open for writing. Writes
/// through such fds are never notified, so without this the file's state at
/// the checkpoint would not exist. A process writing at this moment races
/// with the copy (documented in docs/events.md).
pub fn checkpointCapture(h: *Handler) void {
    const t0 = PassStats.monoNs();
    defer h.stats.held_ns += PassStats.monoNs() - t0;
    h.newInterval();
    if (h.cgroup.len == 0) return;
    var pb: [256]u8 = undefined;
    const pbuf = h.gpa.alloc(u8, 1 << 16) catch return h.heldUnread(null, sys.ENOMEM);
    defer h.gpa.free(pbuf);
    const procs_s = sys.readFile(sys.bufPrintZ(&pb, "{s}/cgroup.procs", .{h.cgroup}), pbuf) catch return h.heldUnread(null, sys.last_errno);
    var seen: std.AutoHashMapUnmanaged([2]u64, void) = .empty;
    defer seen.deinit(h.gpa);
    var lines = std.mem.tokenizeScalar(u8, procs_s, '\n');
    while (lines.next()) |line| {
        const pid = std.fmt.parseInt(i32, std.mem.trim(u8, line, " "), 10) catch continue;
        var db: [64]u8 = undefined;
        const dfd = sys.open(sys.bufPrintZ(&db, "/proc/{d}/fd", .{pid}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch {
            h.heldUnread(pid, sys.last_errno);
            continue;
        };
        defer sys.close(dfd);
        var dbuf: [4096]u8 align(8) = undefined;
        var it = sys.DirIter{ .buf = &dbuf, .fd = dfd };
        while (it.next() catch blk: {
            h.heldUnread(pid, sys.last_errno);
            break :blk null;
        }) |ent| {
            const fdn = std.fmt.parseInt(i32, ent.name, 10) catch continue;
            h.heldOne(pid, fdn, &seen);
        }
    }
}

/// A device seen in the session (Handler.devs).
pub const DevSeen = struct { path: []const u8, subvol_id: ?u64 };

fn devKey(id: event.Id) u64 {
    return (@as(u64, id.dev_major) << 32) | id.dev_minor;
}

const Snap = struct {
    before: event.Before,
    uncaptured: ?[]const u8 = null,
    /// It could not be looked at (errno), and `uncaptured` is no answer
    /// to go on with: a call fails (Call.snapshot), a checkpoint says so.
    look: ?u16 = null,
    /// Register this inode once the event is written (content was saved).
    inode: ?InodeKey = null,

    /// Call after the event carrying this snapshot got `seq`.
    fn commit(s: *const Snap, h: *Handler, seq: u64) void {
        if (s.inode) |k| h.inodes.put(h.gpa, k, seq) catch {};
    }
};

const Call = struct {
    h: *Handler,
    n: *const sys.SeccompNotif,
    tid: i32,
    tgid: i32,
    kind: syscalls.Kind,
    a: [6]u64,
    res: resolve.Resolver,
    chain_buf: [64][]const u8 = undefined,
    chain: []const []const u8 = &.{},
    /// The main event of this call touches only objects created in the
    /// session: an unlink/rmdir/rename/setxattr is group-committed.
    only_new: bool = false,
    /// error.Look: why, and what the call named.
    why: resolve.Why = .{},
    named: ?struct { dirfd: i32, path: []const u8 } = null,
    /// Directories whose times this call's event is the first to record
    /// (`Handler.parents`): taken back when the call fails instead.
    parents_new: [2][2]u64 = undefined,
    parents_n: usize = 0,

    /// Look: the supervisor could not look at something the call is about
    /// (`why`). Gone: the notification is not valid any more.
    const No = error{ Look, Gone };

    /// The call, once its process is known.
    fn known(c: *Call) No!Verdict {
        const h = c.h;
        const st = h.readStatus(c.tid) orelse return c.no(.ours, sys.last_errno);
        if (st.tgid != h.procs.root) h.ensureAncestors(st.ppid, 0);
        _ = h.procs.observe(st.tgid, st.ppid, st.name, h.startKey(st.tgid, st.ppid)) catch return c.no(.ours, sys.ENOMEM);
        h.look(.{ .notified = c.tid });
        c.tgid = st.tgid;
        c.res.tgid = st.tgid;
        c.chain = h.procs.chain(st.tgid, &c.chain_buf);
        return c.run();
    }

    fn no(c: *Call, from: resolve.Why.From, errno: u16) No {
        c.why = .{ .errno = errno, .from = from };
        return error.Look;
    }

    /// The one place that decides what a call gets when the supervisor could
    /// not look at what it is about: "could not look" is never "is not
    /// there" (docs/events.md -> When the supervisor cannot look).
    /// 1. The kernel fails the call for the same reason, or it changes
    ///    nothing that has a name: it goes on, no event.
    /// 2. The supervisor may not look, the program perhaps may (a user's
    ///    FUSE mount, NFS with root_squash): it goes on, recorded as
    ///    `uncaptured`.
    /// 3. Anything else: it fails with EIO. Its original could not be saved.
    fn answer(c: *Call, e: No) Verdict {
        // No event has them: the next one that changes the directory must.
        for (c.parents_new[0..c.parents_n]) |k| _ = c.h.parents.remove(k);
        if (e == error.Gone or !c.valid()) return .drop;
        const w = c.why;
        const barred = w.from == .renamed or barredBy(w.errno);
        if (!barred) switch (w.from) {
            .nameless => return .cont,
            .kernel => switch (w.errno) {
                // Of these arguments, or of a path the program made.
                sys.ENOENT, sys.ENOTDIR, sys.EFAULT, sys.ELOOP, sys.ENAMETOOLONG, sys.EXDEV, sys.EINVAL, sys.EBADF => return .cont,
                else => {},
            },
            .ours, .renamed => {},
        };
        const op: Op = if (c.kind == .ioctl and syscalls.netIoctl(c.u32Arg(1)) != null) .net else opOf(c.kind);
        const path = c.namedPath();
        const raw = if (path == null) (if (c.named) |n| std.fmt.allocPrint(c.arena(), " (named {s})", .{n.path}) catch "" else "") else "";
        if (op == .exec and barred) {
            // Changes nothing: only what ran is to be recorded.
            var ev = c.base(.exec, path);
            ev.argv = &.{};
            ev.argv_truncated = true;
            _ = c.emit(ev, false);
            return .cont;
        }
        var ev = c.base(if (barred) .uncaptured else .denied, path);
        ev.for_op = op;
        if (barred) {
            ev.reason = (if (w.from == .renamed)
                std.fmt.allocPrint(c.arena(), "a file changed through an open descriptor, whose name is gone and that has another one: not known which", .{})
            else
                std.fmt.allocPrint(c.arena(), "the supervisor is not allowed to look there (errno {d}){s}", .{ w.errno, raw })) catch "the supervisor could not look";
            // The path is not marked as touched: beneath a mount we may not
            // look at, it is another object's once that is gone.
            c.h.stats.uncaptured += 1;
            _ = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
            return .cont;
        }
        ev.reason = std.fmt.allocPrint(c.arena(), "the supervisor could not look at it (errno {d}){s}: the call failed with EIO", .{ w.errno, raw }) catch "the supervisor could not look at it: the call failed with EIO";
        _ = c.emit(ev, false);
        c.h.sayLook(w.errno);
        return .{ .fail = sys.EIO };
    }

    /// The path the failed look was for, absolute, as far as it is known:
    /// as the program wrote it (a symbolic link in it is not followed),
    /// null when that names no place without looking.
    fn namedPath(c: *Call) ?[]const u8 {
        const n = c.named orelse return null;
        if (n.path.len == 0) return null;
        const full = if (n.path[0] == '/') n.path else blk: {
            var pb: [64]u8 = undefined;
            const p = if (n.dirfd == sys.AT_FDCWD) sys.bufPrintZ(&pb, "/proc/{d}/cwd", .{c.tid}) else sys.bufPrintZ(&pb, "/proc/{d}/fd/{d}", .{ c.tid, n.dirfd });
            const buf = c.arena().alloc(u8, PATH_MAX) catch return null;
            const dir = sys.readlinkat(sys.AT_FDCWD, p, buf) catch return null;
            if (dir.len == 0 or dir[0] != '/' or std.mem.endsWith(u8, dir, " (deleted)")) return null;
            break :blk std.fmt.allocPrint(c.arena(), "{s}/{s}", .{ if (dir.len == 1) "" else dir, n.path }) catch return null;
        };
        var it = std.mem.splitScalar(u8, full[1..], '/');
        while (it.next()) |x| if (x.len == 0 or std.mem.eql(u8, x, ".") or std.mem.eql(u8, x, "..")) return null;
        return full;
    }

    fn opOf(k: syscalls.Kind) Op {
        return switch (k) {
            .execve, .execveat => .exec,
            .open, .openat, .openat2, .creat, .open_by_handle_at => .write,
            .truncate => .truncate,
            .unlink, .unlinkat => .unlink,
            .rmdir => .rmdir,
            .rename, .renameat, .renameat2 => .rename,
            .mkdir, .mkdirat => .mkdir,
            .mknod, .mknodat => .create,
            .chmod, .fchmodat, .fchmodat2, .fchmod => .chmod,
            .chown, .lchown, .fchownat, .fchown => .chown,
            .link, .linkat => .link,
            .symlink, .symlinkat => .symlink,
            .setxattr, .lsetxattr, .fsetxattr, .removexattr, .lremovexattr, .fremovexattr, .setxattrat, .removexattrat => .setxattr,
            .file_setattr, .ioctl => .setattr,
            .utime, .utimes, .futimesat, .utimensat => .utimes,
            .socket, .setsockopt => .net,
        };
    }

    fn arena(c: *Call) std.mem.Allocator {
        return c.h.arena.allocator();
    }

    fn base(c: *Call, op: Op, path: ?[]const u8) Event {
        return .{
            .seq = 0,
            .ts_sec = 0,
            .ts_nsec = 0,
            .step = 0, // decided in emit()
            .pid = c.tgid,
            .chain = c.chain,
            .op = op,
            .path = path,
            .sys = @tagName(c.kind),
        };
    }

    fn valid(c: *Call) bool {
        return tracee.idValid(c.h.listener, c.n.id);
    }

    fn i32Arg(c: *Call, i: usize) i32 {
        return @bitCast(@as(u32, @truncate(c.a[i])));
    }
    fn u32Arg(c: *Call, i: usize) u32 {
        return @truncate(c.a[i]);
    }

    /// Read a path argument. What the program cannot read either is its
    /// own error (EFAULT, ENAMETOOLONG).
    fn readPath(c: *Call, addr: u64) No![]const u8 {
        const buf = try c.pathBuf();
        return tracee.readString(c.tid, addr, buf) catch |e| c.badRead(e);
    }

    fn readArg(c: *Call, addr: u64, buf: []u8) No!void {
        return tracee.readBytes(c.tid, addr, buf) catch |e| c.badRead(e);
    }

    fn badRead(c: *Call, e: tracee.ReadError) No {
        return switch (e) {
            error.Fault => c.no(.kernel, sys.EFAULT),
            error.TooLong => c.no(.kernel, sys.ENAMETOOLONG),
            error.Look => c.no(.ours, sys.last_errno),
        };
    }

    fn pathBuf(c: *Call) No![]u8 {
        return c.arena().alloc(u8, PATH_MAX) catch c.no(.ours, sys.ENOMEM);
    }

    fn resolveWith(c: *Call, dirfd: i32, path: []const u8, follow: bool, resolve_flags: u64) No!Target {
        c.named = .{ .dirfd = dirfd, .path = path };
        return c.res.resolve(dirfd, path, follow, resolve_flags, try c.pathBuf()) catch {
            c.why = c.res.why;
            return error.Look;
        };
    }

    fn resolvePath(c: *Call, dirfd: i32, path: []const u8, follow: bool) No!Target {
        return c.resolveWith(dirfd, path, follow, 0);
    }

    /// Path argument with *at() flags: AT_EMPTY_PATH + "" means the fd itself.
    fn resolveAt(c: *Call, dirfd: i32, path: []const u8, at_flags: u32, follow_default: bool) No!Target {
        if (path.len == 0 and at_flags & sys.AT_EMPTY_PATH != 0) return c.resolveFdArg(dirfd);
        const follow = follow_default and (at_flags & sys.AT_SYMLINK_NOFOLLOW == 0);
        return c.resolvePath(dirfd, path, follow);
    }

    fn resolveFdArg(c: *Call, fd: i32) No!Target {
        c.named = null;
        return c.res.resolveFd(fd, try c.pathBuf()) catch {
            c.why = c.res.why;
            return error.Look;
        };
    }

    /// The original, saved; or why the call goes on without
    /// (`uncaptured`). One that could not be looked at fails the call.
    fn snapshot(c: *Call, t: *Target, copy: bool) No!Snap {
        const s = c.h.snap(t, copy);
        if (s.look) |e| {
            c.named = .{ .dirfd = sys.AT_FDCWD, .path = t.path };
            return c.no(.ours, e);
        }
        return s;
    }

    fn emit(c: *Call, ev_in: Event, sync: bool) ?u64 {
        // The step is decided only for events that are written: a process-rule
        // step is allocated on first need (procs.zig), and an exec may first
        // mark the process as an internal hook. Events built but not written
        // (an open of /dev/null) must not consume a step.
        var ev = ev_in;
        ev.step = c.h.procs.stepOf(c.tgid);
        const s = sync and (c.h.fsync_policy == .all or c.mustSyncNow(ev));
        return c.h.emit(ev, s) catch null;
    }

    /// Invariant 1 under the group policy: event.syncReason, except that a
    /// removal, rename, xattr or inode flag change of objects that were all
    /// created in the session is group-committed (losing it can only leave
    /// leftovers), and so is every event whose paths are all record-only
    /// (D8: rollback never restores them; losing the event loses only the
    /// record of a change rollback leaves as it is).
    fn mustSyncNow(c: *Call, ev: Event) bool {
        const r = event.syncReason(ev);
        switch (r) {
            .none => return false,
            .unlink, .rmdir, .rename, .setxattr, .setattr => if (c.only_new) {
                c.h.stats.deferred(r);
                return false;
            },
            else => {},
        }
        if (ev.record_only != null) switch (r) {
            .original, .unlink, .rmdir, .rename, .setxattr, .setattr => {
                c.h.stats.deferred_record_only += 1;
                return false;
            },
            else => {},
        };
        return true;
    }

    /// Refuse mutations of the state dir and of Hostgraph's own fixed
    /// directory (`/var/lib/hostgraph`, whatever the state dir: pending
    /// markers, the boot unit's binary). A safety guard, not enforcement
    /// (invariant 7). Returns a verdict if refused.
    fn guard(c: *Call, op: Op, path: []const u8) ?Verdict {
        if (!pathutil.isOwn(path, c.h.state_dir)) return null;
        var ev = c.base(.denied, path);
        ev.for_op = op;
        ev.reason = if (c.h.state_dir.len > 0 and pathutil.isUnder(path, c.h.state_dir))
            "the state dir is off-limits to the session"
        else
            "Hostgraph's own directory is off-limits to the session";
        _ = c.emit(ev, true);
        return .{ .fail = sys.EACCES };
    }

    /// The times of the directory holding `path`, on its first entry
    /// change in this capture interval (phase 2: rollback_data 2). Not for
    /// directories created in the session (rollback removes them) or the
    /// state dir. Read before the syscall runs, like `before`.
    fn parentTimes(c: *Call, path: []const u8) No!?event.ParentTimes {
        const dir = pathutil.splitParent(path).dir;
        if (dir.len == 0 or dir[0] != '/') return null;
        if (pathutil.isOwn(dir, c.h.state_dir)) return null;
        const dz = c.arena().dupeSentinel(u8, dir, 0) catch return c.no(.ours, sys.ENOMEM);
        const fd = sys.open(dz, sys.O_PATH | sys.O_DIRECTORY | sys.O_NOFOLLOW | sys.O_CLOEXEC, 0) catch switch (sys.last_errno) {
            // Another mount namespace's, or gone since: not a directory
            // of this host that rollback could give its times back.
            sys.ENOENT, sys.ENOTDIR => return null,
            else => return c.no(.ours, sys.last_errno),
        };
        defer sys.close(fd);
        var stx: sys.Statx = undefined;
        sys.fstatx(fd, &stx) catch return c.no(.ours, sys.last_errno);
        const k = [2]u64{ (@as(u64, stx.dev_major) << 32) | stx.dev_minor, stx.ino };
        const g = c.h.parents.getOrPut(c.h.gpa, k) catch return c.no(.ours, sys.ENOMEM);
        if (g.found_existing) return null;
        if (c.parents_n < c.parents_new.len) {
            c.parents_new[c.parents_n] = k;
            c.parents_n += 1;
        }
        var pb: [48]u8 = undefined;
        const gen = if (stx.mask & sys.STATX_BTIME == 0) meta.generationOf(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}), stx.mode) else null;
        if (c.h.created.contains(objset.keyOf(&stx, gen))) return null;
        const id = meta.idOfFd(fd, &stx);
        c.h.noteDev(id, dir);
        c.h.noteFinalPath(dir);
        return .{ .id = id, .atime = event.Time.of(&stx.atime), .mtime = event.Time.of(&stx.mtime), .ctime = event.Time.of(&stx.ctime) };
    }

    /// Event for an existing object: first touch records `before`.
    fn touch(c: *Call, ev_in: Event, t: *Target) No!Verdict {
        if (c.guard(ev_in.op, t.path)) |v| return v;
        var ev = ev_in;
        ev.path = t.path;
        ev.id = meta.idOfFd(t.fd, &t.stx);
        const ro = c.h.recordOnlyAt(t.path, &t.stx);
        if (ro) |cl| ev.record_only = cl.name();
        if (c.h.priorOf(t.path)) |p| {
            if (!c.firstChangeOfLinked(ev.op, t, ro)) {
                ev.prior = p;
                _ = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
                return .cont;
            }
            // The path is a name the session linked to a pre-session file
            // that is changed now for the first time: its original, saved
            // now, goes with this event (`before`, no `prior`).
        }
        const s = try c.snapshot(t, ro == null);
        ev.before = s.before;
        if (s.uncaptured) |r| {
            c.h.stats.uncaptured += 1;
            ev.for_op = ev.op;
            ev.op = .uncaptured;
            ev.reason = r;
            if (s.before.kind == .file) ev.before.?.sha256 = null;
        }
        const seq = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        c.h.mark(t.path, seq);
        s.commit(c.h, seq);
        return .cont;
    }

    /// An open for writing under /proc/sys (step 12): op `sysctl` with the
    /// key and, on the first touch per capture interval, the value before
    /// (synced, as an original). A value that cannot be read (a write-only
    /// key: an action such as `vm.drop_caches`), one over 4 KiB, or a writer
    /// in other namespaces than the supervisor's (it would read another
    /// value) is `uncaptured` with the reason (invariant 3).
    fn sysctlWrite(c: *Call, ev_in: Event, t: *Target, rel: []const u8) No!Verdict {
        var ev = ev_in;
        ev.op = .sysctl;
        ev.path = t.path;
        ev.key = sysctl.keyOf(c.arena(), rel) catch null;
        if (c.h.priorOf(t.path)) |p| {
            ev.prior = p;
            _ = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
            return .cont;
        }
        const other = if (sysctl.namespaceOf(rel)) |ns| c.otherNamespace(ns) else false;
        const why: ?[]const u8 = if (other)
            std.fmt.allocPrint(c.arena(), "sysctl written from another {s} namespace: its value is not the host's", .{sysctl.namespaceOf(rel).?}) catch "another namespace"
        else blk: {
            var pb: [48]u8 = undefined;
            const buf = c.arena().alloc(u8, sysctl.max_value + 1) catch return c.no(.ours, sys.ENOMEM);
            switch (sysctl.read(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{t.fd}), buf)) {
                .value => |v| {
                    ev.value_before = c.arena().dupe(u8, v) catch null;
                    break :blk null;
                },
                .unreadable => switch (sys.last_errno) {
                    sys.EMFILE, sys.ENFILE, sys.ENOMEM => return c.no(.ours, sys.last_errno),
                    else => break :blk "write-only sysctl: an action, no value to put back",
                },
                .too_long => break :blk "sysctl value over 4 KiB: not saved",
            }
        };
        if (why) |r| {
            c.h.stats.uncaptured += 1;
            ev.for_op = .sysctl;
            ev.op = .uncaptured;
            ev.reason = r;
        }
        const seq = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        c.h.mark(t.path, seq);
        return .cont;
    }

    /// The calling process is in another namespace of kind `ns` (net,
    /// uts, ipc, user, pid) than the supervisor. Unknown counts as another.
    fn otherNamespace(c: *Call, ns: []const u8) bool {
        var pb: [64]u8 = undefined;
        var pb2: [64]u8 = undefined;
        var mine: sys.Statx = undefined;
        var theirs: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/ns/{s}", .{ns}), 0, &mine) catch return true;
        sys.statx(sys.AT_FDCWD, sys.bufPrintZ(&pb2, "/proc/{d}/ns/{s}", .{ c.tid, ns }), 0, &theirs) catch return true;
        return mine.ino != theirs.ino or mine.dev_major != theirs.dev_major or mine.dev_minor != theirs.dev_minor;
    }

    /// `t` is a file the session gave a new name (`link`) whose original
    /// is not saved yet, and `op` changes it.
    fn firstChangeOfLinked(c: *Call, op: Op, t: *Target, ro: ?pathclass.Class) bool {
        if (op == .unlink or op == .rmdir or ro != null) return false;
        if (!t.isKind(sys.S_IFREG)) return false;
        if (!c.h.linked.remove(linkKey(&t.stx))) return false;
        if (inodeKey(&t.stx)) |k| if (c.h.inodes.contains(k)) return false;
        return true;
    }

    /// Event for a path that does not exist yet (create, mkdir, link, ...).
    /// `new_object`: the syscall brings a new object into existence (not a
    /// link to an existing one): its identity is learned afterwards.
    fn create(c: *Call, ev_in: Event, path: []const u8, new_object: bool) No!Verdict {
        if (c.guard(ev_in.op, path)) |v| return v;
        var ev = ev_in;
        ev.path = path;
        if (c.h.priorOf(path)) |p| ev.prior = p;
        // A new name for an existing object (link) is record-only only if
        // that object is too (the caller says so through ev_in).
        if (ev.op != .link or ev.id == null or ev.record_only != null) {
            ev.record_only = if (c.h.recordOnlyAt(path, null)) |cl| cl.name() else null;
        }
        ev.parent_before = try c.parentTimes(path);
        const seq = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        c.h.mark(path, seq);
        if (new_object) c.h.fresh = .{
            .path = c.h.gpa.dupe(u8, path) catch return .{ .fail = sys.EIO },
            .of = seq,
            .pid = c.tgid,
            .step = c.h.procs.stepOf(c.tgid),
            .tid = c.tid,
            .nr = c.n.data.nr,
        };
        return .cont;
    }

    fn run(c: *Call) No!Verdict {
        return switch (c.kind) {
            .execve => c.exec(sys.AT_FDCWD, c.a[0], c.a[1], 0),
            .execveat => c.exec(c.i32Arg(0), c.a[1], c.a[2], c.u32Arg(4)),
            .open => c.open(sys.AT_FDCWD, c.a[0], c.u32Arg(1), 0),
            .openat => c.open(c.i32Arg(0), c.a[1], c.u32Arg(2), 0),
            .creat => c.open(sys.AT_FDCWD, c.a[0], sys.O_CREAT | sys.O_WRONLY | sys.O_TRUNC, 0),
            .openat2 => c.openat2(),
            .open_by_handle_at => c.openByHandle(),
            .truncate => c.truncate(),
            .unlink => c.unlink(sys.AT_FDCWD, c.a[0], 0),
            .unlinkat => c.unlink(c.i32Arg(0), c.a[1], c.u32Arg(2)),
            .rmdir => c.unlink(sys.AT_FDCWD, c.a[0], sys.AT_REMOVEDIR),
            .rename => c.rename(sys.AT_FDCWD, c.a[0], sys.AT_FDCWD, c.a[1], 0),
            .renameat => c.rename(c.i32Arg(0), c.a[1], c.i32Arg(2), c.a[3], 0),
            .renameat2 => c.rename(c.i32Arg(0), c.a[1], c.i32Arg(2), c.a[3], c.u32Arg(4)),
            .mkdir => c.mknode(.mkdir, sys.AT_FDCWD, c.a[0], c.u32Arg(1)),
            .mkdirat => c.mknode(.mkdir, c.i32Arg(0), c.a[1], c.u32Arg(2)),
            .mknod => c.mknode(.create, sys.AT_FDCWD, c.a[0], c.u32Arg(1)),
            .mknodat => c.mknode(.create, c.i32Arg(0), c.a[1], c.u32Arg(2)),
            .link => c.link(sys.AT_FDCWD, c.a[0], sys.AT_FDCWD, c.a[1], 0),
            .linkat => c.link(c.i32Arg(0), c.a[1], c.i32Arg(2), c.a[3], c.u32Arg(4)),
            .symlink => c.symlink(c.a[0], sys.AT_FDCWD, c.a[1]),
            .symlinkat => c.symlink(c.a[0], c.i32Arg(1), c.a[2]),
            .chmod => c.chmod(sys.AT_FDCWD, c.a[0], c.u32Arg(1), 0, false),
            .fchmodat => c.chmod(c.i32Arg(0), c.a[1], c.u32Arg(2), 0, false),
            .fchmodat2 => c.chmod(c.i32Arg(0), c.a[1], c.u32Arg(2), c.u32Arg(3), false),
            .fchmod => c.chmod(c.i32Arg(0), 0, c.u32Arg(1), 0, true),
            .chown => c.chown(sys.AT_FDCWD, c.a[0], c.u32Arg(1), c.u32Arg(2), 0, false),
            .lchown => c.chown(sys.AT_FDCWD, c.a[0], c.u32Arg(1), c.u32Arg(2), sys.AT_SYMLINK_NOFOLLOW, false),
            .fchownat => c.chown(c.i32Arg(0), c.a[1], c.u32Arg(2), c.u32Arg(3), c.u32Arg(4), false),
            .fchown => c.chown(c.i32Arg(0), 0, c.u32Arg(1), c.u32Arg(2), 0, true),
            .setxattr => c.xattr(sys.AT_FDCWD, c.a[0], 0, c.a[1], .{ .addr = c.a[2], .size = c.a[3] }, false),
            .lsetxattr => c.xattr(sys.AT_FDCWD, c.a[0], sys.AT_SYMLINK_NOFOLLOW, c.a[1], .{ .addr = c.a[2], .size = c.a[3] }, false),
            .fsetxattr => c.xattr(c.i32Arg(0), 0, 0, c.a[1], .{ .addr = c.a[2], .size = c.a[3] }, true),
            .removexattr => c.xattr(sys.AT_FDCWD, c.a[0], 0, c.a[1], null, false),
            .lremovexattr => c.xattr(sys.AT_FDCWD, c.a[0], sys.AT_SYMLINK_NOFOLLOW, c.a[1], null, false),
            .fremovexattr => c.xattr(c.i32Arg(0), 0, 0, c.a[1], null, true),
            .setxattrat => c.xattr(c.i32Arg(0), c.a[1], c.u32Arg(2), c.a[3], c.xattrArgs(), false),
            .removexattrat => c.xattr(c.i32Arg(0), c.a[1], c.u32Arg(2), c.a[3], null, false),
            .file_setattr => c.setattr(),
            .utime => c.utimes(sys.AT_FDCWD, c.a[0], c.a[1], 0, .utimbuf),
            .utimes => c.utimes(sys.AT_FDCWD, c.a[0], c.a[1], 0, .timeval),
            .futimesat => c.utimes(c.i32Arg(0), c.a[1], c.a[2], 0, .timeval),
            .utimensat => c.utimes(c.i32Arg(0), c.a[1], c.a[2], c.u32Arg(3), .timespec),
            .ioctl => c.ioctl(),
            .socket => c.netlinkSocket(),
            .setsockopt => c.legacyTables(),
        };
    }

    // ------------------------------------------------------------ network
    // Attribution of network kernel state changes (phase 2 step 13): which
    // process used an interface that can change it. Group-committed: the
    // state itself is in the snapshots, so losing one of these loses only
    // an attribution. Never denied (invariant 7).

    /// socket(AF_NETLINK, type, NETLINK_ROUTE | NETLINK_NETFILTER): one
    /// `net` event per process (since its exec) and protocol. A netfilter
    /// socket also makes sure the nf_tables generation listener is
    /// subscribed before the process can commit anything.
    fn netlinkSocket(c: *Call) Verdict {
        const proto = c.u32Arg(2);
        const bit: u8 = if (proto == @backingInt(syscalls.NetlinkProto.netfilter)) 2 else 1;
        if (proto == @backingInt(syscalls.NetlinkProto.netfilter)) if (c.h.net_hook) |hk| hk.ensure();
        if (c.h.procs.get(c.tgid)) |p| {
            if (p.netlink & bit != 0) return .cont;
            p.netlink |= bit;
        }
        var ev = c.base(.net, null);
        ev.via = if (bit == 2) "netlink-netfilter" else "netlink-route";
        if (bit == 2) ev.gen = @import("../net/listener.zig").generation();
        _ = c.emit(ev, false);
        return .cont;
    }

    /// setsockopt(fd, SOL_IP | SOL_IPV6, a legacy x_tables replace): the
    /// legacy iptables and ip6tables tables are snapshotted (`net`);
    /// arptables and ebtables are not (`uncaptured`).
    fn legacyTables(c: *Call) Verdict {
        const v = syscalls.sockoptVia(c.u32Arg(1), c.u32Arg(2)) orelse return .cont;
        // The table: the replace struct starts with its name (char[32]).
        var nb: [32]u8 = undefined;
        const tables: ?[]const []const u8 = blk: {
            tracee.readBytes(c.tid, c.a[3], &nb) catch break :blk null;
            const name = std.mem.sliceTo(&nb, 0);
            if (name.len == 0 or name.len == nb.len) break :blk null;
            const fam: []const u8 = if (c.u32Arg(1) == syscalls.SOL_IPV6) "ip6" else if (std.mem.startsWith(u8, v.via, "arp")) "arp" else if (std.mem.startsWith(u8, v.via, "eb")) "bridge" else "ip";
            const t = std.fmt.allocPrint(c.arena(), "{s} {s}", .{ fam, name }) catch break :blk null;
            const l = c.arena().alloc([]const u8, 1) catch break :blk null;
            l[0] = t;
            break :blk l;
        };
        if (v.covered) {
            var ev = c.base(.net, null);
            ev.via = v.via;
            ev.tables = tables;
            _ = c.emit(ev, false);
            return .cont;
        }
        var ev = c.base(.uncaptured, null);
        ev.for_op = .net;
        ev.via = v.via;
        ev.tables = tables;
        ev.reason = std.fmt.allocPrint(c.arena(), "{s} rules: not snapshotted, not rolled back", .{v.via[0 .. v.via.len - "-legacy".len]}) catch "legacy table replace";
        c.h.stats.uncaptured += 1;
        _ = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        return .cont;
    }

    /// A SIOC* socket ioctl that changes routes, links or addresses (`net`,
    /// `via: "ioctl"`), or ARP entries (`uncaptured`: the neighbour table
    /// is not snapshotted). The number means something else on an fd that
    /// is not a socket: no event.
    fn netIoctl(c: *Call, r: *const syscalls.NetIoctl) No!Verdict {
        var pb: [64]u8 = undefined;
        var st: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/{d}/fd/{d}", .{ c.tid, c.i32Arg(0) }), 0, &st) catch
            return c.no(if (sys.last_errno == sys.ENOENT) .kernel else .ours, sys.last_errno);
        if (st.mode & sys.S_IFMT != sys.S_IFSOCK) return .cont;
        if (r.covered) {
            var ev = c.base(.net, null);
            ev.via = "ioctl";
            ev.ioctl = r.name;
            _ = c.emit(ev, false);
            return .cont;
        }
        var ev = c.base(.uncaptured, null);
        ev.for_op = .net;
        ev.via = "ioctl";
        ev.ioctl = r.name;
        ev.reason = std.fmt.allocPrint(c.arena(), "{s}: ARP entries are not snapshotted, not rolled back", .{r.name}) catch r.name;
        c.h.stats.uncaptured += 1;
        _ = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        return .cont;
    }

    // ------------------------------------------------------------ exec

    fn exec(c: *Call, dirfd: i32, path_addr: u64, argv_addr: u64, flags: u32) No!Verdict {
        const path = try c.readPath(path_addr);
        const argv = tracee.readArgv(c.tid, argv_addr, c.arena()) catch tracee.Argv{ .args = &.{}, .truncated = true };
        if (!c.valid()) return .drop;
        var t = try c.resolveAt(dirfd, path, flags, true);
        defer t.deinit();
        if (!t.isKind(sys.S_IFREG)) return .cont; // exec will fail
        const internal = c.h.self_exe.len > 0 and std.mem.eql(u8, t.path, c.h.self_exe) and
            argv.args.len > 1 and std.mem.eql(u8, argv.args[1], "_step");
        c.h.procs.markInternal(c.tgid, internal);
        var ev = c.base(.exec, t.path);
        ev.argv = argv.args;
        ev.argv_truncated = argv.truncated;
        if (internal and argv.args.len > 3) {
            // The step hook passes the typed line; a line kept out of history
            // (and the HISTFILE entry it would repeat) must not reach the log.
            ev.argv = argv.args[0..3];
            ev.argv_redacted = true;
        }
        // Not a mutation: no fdatasync; the next synced event flushes it.
        _ = c.emit(ev, false);
        // A daemon client: what a daemon writes for it until it exits is
        // attributed to its step (risk zone).
        if (c.h.windows) |w| if (!internal and isDaemonClient(argv.args)) w.add(c.tgid, c.h.procs.stepOf(c.tgid), argv.args);
        const name = if (argv.args.len > 0 and argv.args[0].len > 0) pathutil.basename(argv.args[0]) else pathutil.basename(t.path);
        c.h.procs.setName(c.tgid, name) catch {};
        // Refresh the chain cache of this call is not needed: exec is the last action.
        return .cont;
    }

    // ------------------------------------------------------------ open

    fn open(c: *Call, dirfd: i32, path_addr: u64, flags: u32, resolve_flags: u64) No!Verdict {
        if (flags & sys.O_WRITE_MASK == 0) return .cont;
        // O_PATH: the kernel ignores O_CREAT/O_TRUNC/access mode.
        if (flags & sys.O_PATH != 0) return .cont;
        // O_TMPFILE: anonymous until linkat, captured there.
        if (flags & sys.O_TMPFILE_FLAG != 0) return .cont;
        const path = try c.readPath(path_addr);
        if (!c.valid()) return .drop;
        const excl_create = (flags & sys.O_CREAT != 0) and (flags & sys.O_EXCL != 0);
        const follow = (flags & sys.O_NOFOLLOW == 0) and !excl_create;
        var t = try c.resolveWith(dirfd, path, follow, resolve_flags);
        defer t.deinit();
        return c.openTarget(&t, flags);
    }

    fn openTarget(c: *Call, t: *Target, flags: u32) No!Verdict {
        var ev = c.base(.write, t.path);
        ev.flags = flags;
        if (!t.exists) {
            if (flags & sys.O_CREAT == 0) return .cont; // ENOENT
            ev.op = .create;
            return c.create(ev, t.path, true);
        }
        if (flags & sys.O_CREAT != 0 and flags & sys.O_EXCL != 0) return .cont; // EEXIST
        switch (t.stx.mode & sys.S_IFMT) {
            sys.S_IFREG => {
                if (t.fstype == 0x9fa0) if (sysctl.relOf(t.path)) |rel| return c.sysctlWrite(ev, t, rel);
                ev.op = if (flags & sys.O_TRUNC != 0) .truncate else .write;
                return c.touch(ev, t);
            },
            // Devices like /dev/null and ttys, pipes, sockets: not state.
            sys.S_IFCHR, sys.S_IFIFO, sys.S_IFSOCK, sys.S_IFDIR, sys.S_IFLNK => return .cont,
            sys.S_IFBLK => {
                ev.op = .write;
                return c.touch(ev, t); // snapshot marks block devices uncaptured
            },
            else => return .cont,
        }
    }

    fn openat2(c: *Call) No!Verdict {
        const usize_ = c.a[3];
        if (usize_ < @sizeOf(sys.OpenHow)) return .cont; // EINVAL
        var how: sys.OpenHow = undefined;
        try c.readArg(c.a[2], std.mem.asBytes(&how));
        const flags: u32 = @truncate(how.flags);
        if (flags & sys.O_WRITE_MASK == 0) return if (c.valid()) .cont else .drop;
        return c.open(c.i32Arg(0), c.a[1], flags, how.resolve);
    }

    fn openByHandle(c: *Call) No!Verdict {
        const flags = c.u32Arg(2);
        if (flags & sys.O_WRITE_MASK == 0) return .cont;
        var hb: [8 + 128]u8 align(8) = undefined;
        try c.readArg(c.a[1], hb[0..8]);
        const nbytes = std.mem.readInt(u32, hb[0..4], .little);
        if (nbytes > 128) return .cont; // EINVAL
        try c.readArg(c.a[1] + 8, hb[8 .. 8 + nbytes]);
        if (!c.valid()) return .drop;
        var mfd_path_buf: [64]u8 = undefined;
        const mount_fd = c.i32Arg(0);
        const mfd_path = if (mount_fd == sys.AT_FDCWD)
            sys.bufPrintZ(&mfd_path_buf, "/proc/{d}/cwd", .{c.tid})
        else
            sys.bufPrintZ(&mfd_path_buf, "/proc/{d}/fd/{d}", .{ c.tid, mount_fd });
        // open_by_handle_at rejects O_PATH fds (EBADF): reopen for reading.
        const mfd = sys.open(mfd_path, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOCTTY | sys.O_CLOEXEC, 0) catch
            return c.no(if (sys.last_errno == sys.ENOENT) .kernel else .ours, sys.last_errno);
        defer sys.close(mfd);
        const rc = std.os.linux.syscall3(.open_by_handle_at, @bitCast(@as(isize, mfd)), @intFromPtr(&hb), sys.O_PATH | sys.O_CLOEXEC);
        const e = sys.errnoOf(rc);
        // ESTALE: no such file any more, for the program too.
        if (e != 0) return c.no(.kernel, if (e == ESTALE) sys.ENOENT else e);
        const fd: sys.fd_t = @intCast(rc);
        var t = Target{ .fd = fd, .exists = true };
        defer t.deinit();
        sys.fstatx(fd, &t.stx) catch return c.no(.ours, sys.last_errno);
        var pb: [48]u8 = undefined;
        t.path = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}), try c.pathBuf()) catch return c.no(.ours, sys.last_errno);
        t.fstype = sys.fstatfsType(fd) catch 0;
        return c.openTarget(&t, flags);
    }

    // ------------------------------------------------------------ path ops

    fn truncate(c: *Call) No!Verdict {
        const path = try c.readPath(c.a[0]);
        if (!c.valid()) return .drop;
        var t = try c.resolvePath(sys.AT_FDCWD, path, true);
        defer t.deinit();
        if (!t.isKind(sys.S_IFREG)) return .cont;
        return c.touch(c.base(.truncate, t.path), &t);
    }

    fn unlink(c: *Call, dirfd: i32, path_addr: u64, flags: u32) No!Verdict {
        const path = try c.readPath(path_addr);
        if (!c.valid()) return .drop;
        var t = try c.resolvePath(dirfd, path, false);
        defer t.deinit();
        if (!t.exists) return .cont;
        const is_dir = t.isKind(sys.S_IFDIR);
        const key = c.h.targetKey(&t);
        c.only_new = c.h.created.onlyNew(key);
        const op: Op = if (flags & sys.AT_REMOVEDIR != 0) .rmdir else .unlink;
        // Guarded before the parent's times are read (touch guards too).
        if (c.guard(op, t.path)) |v| return v;
        var ev = c.base(op, t.path);
        if (flags & sys.AT_REMOVEDIR != 0) {
            if (!is_dir or !dirIsEmpty(t.fd)) return .cont; // ENOTDIR / ENOTEMPTY
            ev.parent_before = try c.parentTimes(t.path);
            const v = try c.touch(ev, &t);
            if (v == .cont) c.h.created.remove(key);
            return v;
        }
        if (is_dir) return .cont; // EISDIR
        ev.parent_before = try c.parentTimes(t.path);
        const v = try c.touch(ev, &t);
        // Last name gone: the inode number may be reused by another object.
        if (v == .cont and t.stx.nlink <= 1) c.h.created.remove(key);
        return v;
    }

    fn rename(c: *Call, odir: i32, old_addr: u64, ndir: i32, new_addr: u64, flags: u32) No!Verdict {
        const old = try c.readPath(old_addr);
        const new = try c.readPath(new_addr);
        if (!c.valid()) return .drop;
        var src = try c.resolvePath(odir, old, false);
        defer src.deinit();
        if (!src.exists) return .cont;
        var dst = try c.resolvePath(ndir, new, false);
        defer dst.deinit();
        const exchange = flags & sys.RENAME_EXCHANGE != 0;
        if (exchange and !dst.exists) return .cont;
        if (flags & sys.RENAME_NOREPLACE != 0 and dst.exists) return .cont;
        if (std.mem.eql(u8, src.path, dst.path)) return .cont;
        if (c.guard(.rename, src.path)) |v| return v;
        if (c.guard(.rename, dst.path)) |v| return v;

        var ev = c.base(.rename, src.path);
        ev.to = dst.path;
        ev.exchange = exchange;
        ev.id = meta.idOfFd(src.fd, &src.stx);
        if (dst.exists) ev.to_id = meta.idOfFd(dst.fd, &dst.stx);
        const src_key = c.h.targetKey(&src);
        const dst_key = if (dst.exists) c.h.targetKey(&dst) else null;
        const src_new = c.h.created.onlyNew(src_key);
        const dst_new = dst.exists and c.h.created.onlyNew(dst_key);
        c.only_new = src_new and (!dst.exists or dst_new);

        // Record-only only if both ends are; otherwise both sides are
        // captured as restorable (the object's capture follows its
        // restorable end). A directory moving keeps its subtree, so the
        // destination's subtree must be record-only too.
        const src_ro = c.h.recordOnlyAt(src.path, &src.stx);
        var dst_ro = c.h.recordOnlyAt(dst.path, if (dst.exists) &dst.stx else null);
        if (dst_ro != null and src.isKind(sys.S_IFDIR) and !pathclass.subtreeRecordOnly(dst.path)) dst_ro = null;
        const ro = src_ro != null and dst_ro != null;
        if (ro) ev.record_only = src_ro.?.name();

        // Source: original state at its old name.
        var src_snap: ?Snap = null;
        var dst_snap: ?Snap = null;
        if (c.h.priorOf(src.path)) |p| {
            ev.prior = p;
        } else {
            const s = try c.snapshot(&src, !ro);
            if (s.uncaptured) |r| {
                ev.prior = c.uncapturedFor(.rename, src.path, s, r) orelse return .{ .fail = sys.EIO };
            } else {
                ev.before = s.before;
                src_snap = s;
            }
        }
        // Destination: original state of what gets replaced.
        if (c.h.priorOf(dst.path)) |p| {
            ev.to_prior = p;
        } else if (dst.exists) {
            const s = try c.snapshot(&dst, !ro);
            if (s.uncaptured) |r| {
                ev.to_prior = c.uncapturedFor(.rename, dst.path, s, r) orelse return .{ .fail = sys.EIO };
            } else {
                ev.to_before = s.before;
                dst_snap = s;
            }
        } else {
            ev.to_absent = true;
        }
        ev.parent_before = try c.parentTimes(src.path);
        ev.to_parent_before = try c.parentTimes(dst.path);
        const seq = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        if (src_snap) |s| s.commit(c.h, seq);
        if (dst_snap) |s| s.commit(c.h, seq);
        c.h.mark(src.path, seq);
        c.h.mark(dst.path, seq);
        // A restorable pre-session object now at a record-only path (for an
        // exchange also the other way round): later first touches copy it.
        if (!ro) {
            if (!src_new and src_ro == null and pathclass.recordOnly(pathclass.classify(dst.path))) c.h.moveRestorable(src.path, dst.path, src.isKind(sys.S_IFDIR));
            if (exchange and !dst_new and dst_ro == null and pathclass.recordOnly(pathclass.classify(src.path))) c.h.moveRestorable(dst.path, src.path, dst.isKind(sys.S_IFDIR));
        }
        // Pre-session objects moving under session-created directories.
        if (!src_new) c.h.markAncestors(dst.path);
        if (exchange and !dst_new) c.h.markAncestors(src.path);
        // A replaced destination loses its name (its last one, unless linked).
        if (dst.exists and !exchange and (dst.isKind(sys.S_IFDIR) or dst.stx.nlink <= 1)) c.h.created.remove(dst_key);
        return .cont;
    }

    /// Separate `uncaptured` event for one side of a two-path op. Returns its seq.
    fn uncapturedFor(c: *Call, for_op: Op, path: []const u8, s: Snap, reason: []const u8) ?u64 {
        var ev = c.base(.uncaptured, path);
        ev.for_op = for_op;
        ev.reason = reason;
        ev.before = s.before;
        if (s.before.kind == .file) ev.before.?.sha256 = null;
        c.h.stats.uncaptured += 1;
        const seq = c.emit(ev, true) orelse return null;
        c.h.mark(path, seq);
        return seq;
    }

    fn mknode(c: *Call, op: Op, dirfd: i32, path_addr: u64, mode: u32) No!Verdict {
        const path = try c.readPath(path_addr);
        if (!c.valid()) return .drop;
        var t = try c.resolvePath(dirfd, path, false);
        defer t.deinit();
        if (t.exists) return .cont; // EEXIST
        var ev = c.base(op, t.path);
        ev.new_mode = mode & 0o7777;
        if (op == .create) {
            const fmt = mode & sys.S_IFMT;
            ev.node = if (fmt == 0) .file else event.kindFromMode(fmt);
        }
        return c.create(ev, t.path, true);
    }

    fn link(c: *Call, odir: i32, old_addr: u64, ndir: i32, new_addr: u64, flags: u32) No!Verdict {
        const old = try c.readPath(old_addr);
        const new = try c.readPath(new_addr);
        if (!c.valid()) return .drop;
        var dst = try c.resolvePath(ndir, new, false);
        defer dst.deinit();
        if (dst.exists) return .cont; // EEXIST
        var ev = c.base(.link, dst.path);
        if (old.len == 0) {
            // linkat(fd, "", ..., AT_EMPTY_PATH): typically an O_TMPFILE fd.
            if (flags & sys.AT_EMPTY_PATH == 0) return .cont;
            ev.target = c.fdLinkName(odir) orelse "(unknown fd)";
            // Usually an O_TMPFILE inode. Its identity is known from the fd
            // before the call: recorded at once, not looked up at the name
            // (whatever is there later, this is the object the call names).
            // resolveFd takes no fd without a name: opened here.
            var pb: [64]u8 = undefined;
            var src = Target{ .exists = true, .fd = sys.open(sys.bufPrintZ(&pb, "/proc/{d}/fd/{d}", .{ c.tid, odir }), sys.O_PATH | sys.O_CLOEXEC, 0) catch
                return c.no(if (sys.last_errno == sys.ENOENT) .kernel else .ours, sys.last_errno) };
            defer src.deinit();
            sys.fstatx(src.fd, &src.stx) catch return c.no(.ours, sys.last_errno);
            const v = try c.create(ev, dst.path, true);
            if (c.h.fresh) |*it| {
                defer c.h.gpa.free(it.path);
                const key = c.h.targetKey(&src);
                c.h.learned(it, meta.idOfFd(src.fd, &src.stx), if (key) |k| (if (objset.bornAfter(k, c.h.start)) k else null) else null);
                c.h.fresh = null;
            }
            return v;
        }
        var src = try c.resolvePath(odir, old, flags & sys.AT_SYMLINK_FOLLOW != 0);
        defer src.deinit();
        if (!src.exists) return .cont;
        ev.target = src.path;
        ev.id = meta.idOfFd(src.fd, &src.stx);
        const src_ro = c.h.recordOnlyAt(src.path, &src.stx);
        if (src_ro) |cl| ev.record_only = cl.name();
        const pre = !c.h.created.onlyNew(c.h.targetKey(&src));
        const v = try c.create(ev, dst.path, false);
        // A pre-session file gets a name the session may change it through:
        // the first such change finds that name already touched (the link),
        // so remember the inode, and that change saves its original
        // (`touch`). Not now: `cp -al` would copy every file it links.
        if (v == .cont and pre and src_ro == null and src.isKind(sys.S_IFREG))
            c.h.linked.put(c.h.gpa, linkKey(&src.stx), {}) catch {};
        if (v == .cont and pre) c.h.markAncestors(dst.path);
        return v;
    }

    fn fdLinkName(c: *Call, fd: i32) ?[]const u8 {
        var pb: [64]u8 = undefined;
        return sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/{d}/fd/{d}", .{ c.tid, fd }), c.arena().alloc(u8, PATH_MAX) catch return null) catch null;
    }

    fn symlink(c: *Call, target_addr: u64, ndir: i32, new_addr: u64) No!Verdict {
        const target = try c.readPath(target_addr);
        const new = try c.readPath(new_addr);
        if (!c.valid()) return .drop;
        var t = try c.resolvePath(ndir, new, false);
        defer t.deinit();
        if (t.exists) return .cont;
        var ev = c.base(.symlink, t.path);
        ev.target = target;
        return c.create(ev, t.path, true);
    }

    /// Target of a metadata op: fd-based, or path with *at() flags.
    fn metaTarget(c: *Call, dirfd: i32, path_addr: u64, at_flags: u32, fd_based: bool) No!Target {
        if (fd_based) {
            if (!c.valid()) return error.Gone;
            return c.resolveFdArg(dirfd);
        }
        const path = try c.readPath(path_addr);
        if (!c.valid()) return error.Gone;
        return c.resolveAt(dirfd, path, at_flags, true);
    }

    fn chmod(c: *Call, dirfd: i32, path_addr: u64, mode: u32, at_flags: u32, fd_based: bool) No!Verdict {
        var t = try c.metaTarget(dirfd, path_addr, at_flags, fd_based);
        defer t.deinit();
        if (!t.exists) return .cont;
        var ev = c.base(.chmod, t.path);
        ev.new_mode = mode & 0o7777;
        return c.touch(ev, &t);
    }

    fn chown(c: *Call, dirfd: i32, path_addr: u64, uid: u32, gid: u32, at_flags: u32, fd_based: bool) No!Verdict {
        var t = try c.metaTarget(dirfd, path_addr, at_flags, fd_based);
        defer t.deinit();
        if (!t.exists) return .cont;
        var ev = c.base(.chown, t.path);
        ev.new_uid = if (uid == 0xffffffff) -1 else uid;
        ev.new_gid = if (gid == 0xffffffff) -1 else gid;
        return c.touch(ev, &t);
    }

    const XattrValue = struct { addr: u64, size: u64 };

    /// setxattrat's value: struct xattr_args { u64 value; u32 size; u32 flags; }.
    fn xattrArgs(c: *Call) ?XattrValue {
        if (c.a[5] < 16) return null; // EINVAL
        var b: [16]u8 = undefined;
        tracee.readBytes(c.tid, c.a[4], &b) catch return null;
        return .{ .addr = std.mem.readInt(u64, b[0..8], .little), .size = std.mem.readInt(u32, b[8..12], .little) };
    }

    /// `value`: null for removexattr (and a setxattrat whose arguments
    /// could not be read).
    fn xattr(c: *Call, dirfd: i32, path_addr: u64, at_flags: u32, name_addr: u64, value: ?XattrValue, fd_based: bool) No!Verdict {
        const remove = value == null and switch (c.kind) {
            .removexattr, .lremovexattr, .fremovexattr, .removexattrat => true,
            else => false,
        };
        var nbuf: [256]u8 = undefined;
        const name = tracee.readString(c.tid, name_addr, &nbuf) catch |e| return c.badRead(e);
        const name_owned = c.arena().dupe(u8, name) catch return c.no(.ours, sys.ENOMEM);
        // The new value, hashed (XATTR_SIZE_MAX is 64 KiB; larger fails E2BIG).
        var new_hash: ?[64]u8 = null;
        if (value) |v| if (v.size <= 65536) {
            if (c.arena().alloc(u8, @intCast(v.size))) |vb| {
                if (tracee.readBytes(c.tid, v.addr, vb)) |_| {
                    var d: [32]u8 = undefined;
                    std.crypto.hash.sha2.Sha256.hash(vb, &d, .{});
                    new_hash = std.fmt.bytesToHex(d, .lower);
                } else |_| {}
            } else |_| {}
        };
        var t = try c.metaTarget(dirfd, path_addr, at_flags, fd_based);
        defer t.deinit();
        if (!t.exists) return .cont;
        var ev = c.base(.setxattr, t.path);
        ev.xattr = name_owned;
        ev.xattr_remove = remove;
        if (value) |v| {
            ev.xattr_new_size = v.size;
            ev.xattr_new_sha256 = new_hash;
        }
        c.only_new = c.h.created.onlyNew(c.h.targetKey(&t));
        try c.readXattrBefore(&ev, t.path, name_owned);
        return c.touch(ev, &t);
    }

    fn readXattrBefore(c: *Call, ev: *Event, path: []const u8, name: []const u8) No!void {
        const pz = c.arena().dupeSentinel(u8, path, 0) catch return c.no(.ours, sys.ENOMEM);
        const nz = c.arena().dupeSentinel(u8, name, 0) catch return c.no(.ours, sys.ENOMEM);
        const buf = c.arena().alloc(u8, 65536) catch return c.no(.ours, sys.ENOMEM);
        if (sys.lgetxattr(pz, nz, buf)) |n| {
            const enc = std.base64.standard.Encoder;
            const out = c.arena().alloc(u8, enc.calcSize(n)) catch return c.no(.ours, sys.ENOMEM);
            ev.xattr_before = enc.encode(out, buf[0..n]);
        } else |_| {
            ev.xattr_before_state = switch (sys.last_errno) {
                sys.ENODATA => "absent",
                sys.ERANGE => "too large (over 64 KiB), not saved",
                else => std.fmt.allocPrint(c.arena(), "unreadable: errno {d}", .{sys.last_errno}) catch "unreadable",
            };
        }
    }

    fn setattr(c: *Call) No!Verdict {
        // file_setattr(dfd, filename, struct file_attr *, size, at_flags);
        // struct file_attr { u64 fa_xflags; u32 fa_extsize; u32 fa_nextents;
        // u32 fa_projid; u32 fa_cowextsize; } (24 bytes).
        var new: ?event.Fsx = null;
        if (c.a[3] >= 24) {
            var b: [24]u8 = undefined;
            if (tracee.readBytes(c.tid, c.a[2], &b)) |_| {
                new = .{ .xflags = std.mem.readInt(u64, b[0..8], .little), .projid = std.mem.readInt(u32, b[16..20], .little) };
            } else |_| {}
        }
        var t = try c.metaTarget(c.i32Arg(0), c.a[1], c.u32Arg(4), false);
        defer t.deinit();
        if (!t.exists) return .cont;
        var ev = c.base(.setattr, t.path);
        ev.fsx_new = new;
        ev.fsx_before = (try c.currentFlags(&t)).fsx;
        c.only_new = c.h.created.onlyNew(c.h.targetKey(&t));
        return c.touch(ev, &t);
    }

    /// ioctl(fd, FS_IOC_SETFLAGS, int *) or (fd, FS_IOC_FSSETXATTR, struct
    /// fsxattr *): the filter lets only these two requests through.
    fn ioctl(c: *Call) No!Verdict {
        const req = c.u32Arg(1);
        var ev_flags: ?u32 = null;
        var ev_fsx: ?event.Fsx = null;
        if (req == syscalls.FS_IOC_SETFLAGS) {
            var b: [4]u8 = undefined;
            if (tracee.readBytes(c.tid, c.a[2], &b)) |_| {
                ev_flags = std.mem.readInt(u32, &b, .little);
            } else |_| {}
        } else if (req == syscalls.FS_IOC_FSSETXATTR) {
            var x = sys.FsXattr{};
            if (tracee.readBytes(c.tid, c.a[2], std.mem.asBytes(&x))) |_| {
                ev_fsx = .{ .xflags = x.xflags, .projid = x.projid };
            } else |_| {}
        } else if (syscalls.recordOnly(req)) |r| {
            return c.ioctlRecordOnly(r);
        } else if (syscalls.netIoctl(req)) |r| {
            return c.netIoctl(r);
        } else return .cont;
        var t = try c.metaTarget(c.i32Arg(0), 0, 0, true);
        defer t.deinit();
        if (!t.exists) return .cont;
        // Flags of devices, pipes and sockets are not state we track.
        if (!t.isKind(sys.S_IFREG) and !t.isKind(sys.S_IFDIR)) return .cont;
        var ev = c.base(.setattr, t.path);
        const cur = try c.currentFlags(&t);
        if (req == syscalls.FS_IOC_SETFLAGS) {
            ev.flags_before = cur.flags;
            ev.flags_new = ev_flags;
        } else {
            ev.fsx_before = cur.fsx;
            ev.fsx_new = ev_fsx;
        }
        c.only_new = c.h.created.onlyNew(c.h.targetKey(&t));
        return c.touch(ev, &t);
    }

    /// Inode flags of an existing regular file or directory right now.
    fn currentFlags(c: *Call, t: *const Target) No!Flags {
        if (!t.isKind(sys.S_IFREG) and !t.isKind(sys.S_IFDIR)) return .{};
        var pb: [48]u8 = undefined;
        const fd = sys.open(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{t.fd}), sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOCTTY | sys.O_CLOEXEC, 0) catch return c.no(.ours, sys.last_errno);
        defer sys.close(fd);
        return .{ .flags = meta.getFlags(fd), .fsx = meta.getFsx(fd) };
    }

    const TimesFmt = enum { utimbuf, timeval, timespec };

    /// utime(path, struct utimbuf *), utimes(path, struct timeval[2]),
    /// futimesat(dirfd, path, struct timeval[2]), utimensat(dirfd, path,
    /// struct timespec[2], flags). A NULL times pointer means "now" for both;
    /// utimensat with a NULL path acts on dirfd itself (futimens).
    /// An ioctl that changes state we do not capture (syscalls.zig
    /// record_only_ioctls): an `uncaptured` event naming it and the fd's
    /// filesystem, so rollback can list the step as not covered. Never
    /// denied (invariant 7). On an fd of another filesystem the number
    /// means another driver's ioctl: no event.
    fn ioctlRecordOnly(c: *Call, r: *const syscalls.RecordOnly) No!Verdict {
        var t = try c.metaTarget(c.i32Arg(0), 0, 0, true);
        defer t.deinit();
        if (!t.exists) return .cont;
        const fs = for (r.fs) |f| {
            if (t.fstype == @backingInt(f)) break f;
        } else return .cont;
        var ev = c.base(.uncaptured, t.path);
        ev.ioctl = r.name;
        ev.fstype = @tagName(fs);
        ev.id = meta.idOfFd(t.fd, &t.stx);
        ev.reason = std.fmt.allocPrint(c.arena(), "{s} on {s}: state Hostgraph does not capture", .{ r.name, @tagName(fs) }) catch r.name;
        c.h.stats.uncaptured += 1;
        _ = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        return .cont;
    }

    fn utimes(c: *Call, dirfd: i32, path_addr: u64, times_addr: u64, at_flags: u32, fmt: TimesFmt) No!Verdict {
        var at: event.SetTime = .now;
        var mt: event.SetTime = .now;
        if (times_addr != 0) {
            var b: [32]u8 = undefined;
            const n: usize = if (fmt == .utimbuf) 16 else 32;
            try c.readArg(times_addr, b[0..n]);
            const vals = [4]i64{
                std.mem.readInt(i64, b[0..8], .little),
                std.mem.readInt(i64, b[8..16], .little),
                if (n == 32) std.mem.readInt(i64, b[16..24], .little) else 0,
                if (n == 32) std.mem.readInt(i64, b[24..32], .little) else 0,
            };
            switch (fmt) {
                .utimbuf => {
                    at = .{ .at = .{ .sec = vals[0], .nsec = 0 } };
                    mt = .{ .at = .{ .sec = vals[1], .nsec = 0 } };
                },
                .timeval => {
                    at = .{ .at = .{ .sec = vals[0], .nsec = @intCast(@mod(vals[1], 1_000_000) * 1000) } };
                    mt = .{ .at = .{ .sec = vals[2], .nsec = @intCast(@mod(vals[3], 1_000_000) * 1000) } };
                },
                .timespec => {
                    at = setTime(vals[0], vals[1]);
                    mt = setTime(vals[2], vals[3]);
                },
            }
        }
        if (at == .omit and mt == .omit) return .cont; // changes nothing
        const fd_based = fmt == .timespec and path_addr == 0;
        var t = try c.metaTarget(dirfd, path_addr, at_flags, fd_based);
        defer t.deinit();
        if (!t.exists) return .cont;
        var ev = c.base(.utimes, t.path);
        ev.new_atime = at;
        ev.new_mtime = mt;
        return c.touch(ev, &t);
    }
};

fn setTime(sec: i64, nsec: i64) event.SetTime {
    if (nsec == sys.UTIME_NOW) return .now;
    if (nsec == sys.UTIME_OMIT) return .omit;
    return .{ .at = .{ .sec = sec, .nsec = @intCast(std.math.clamp(nsec, 0, 999_999_999)) } };
}

const Flags = struct { flags: ?u32 = null, fsx: ?event.Fsx = null };


/// Creation key of a process (procs.zig), from /proc/<tgid>/stat.
pub fn readStartKey(tgid: i32) ?procs_mod.Key {
    var pb: [48]u8 = undefined;
    var b: [1024]u8 = undefined;
    const s = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/stat", .{tgid}), &b) catch return null;
    const ticks = pathutil.statStartTime(s) orelse return null;
    return .{ .ticks = ticks, .pid = tgid };
}

/// Not permitted: the program may be allowed what the supervisor is not.
fn barredBy(errno: u16) bool {
    return errno == sys.EACCES or errno == sys.EPERM;
}

fn dirIsEmpty(opath_fd: sys.fd_t) bool {
    var pb: [48]u8 = undefined;
    // O_NOATIME: reading a directory updates its atime otherwise.
    const p = sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{opath_fd});
    const fd = sys.open(p, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_NOATIME | sys.O_CLOEXEC, 0) catch
        sys.open(p, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return true;
    defer sys.close(fd);
    var buf: [1024]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &buf, .fd = fd };
    const first = it.next() catch return true;
    return first == null;
}

fn writeValue(w: *@import("../events/json.zig").W, v: @import("../view/jsonread.zig").Value, but: ?[]const u8) !void {
    switch (v) {
        .null => try w.null_(),
        .bool => |b| try w.boolean(b),
        .number => |n| try w.rawValue(n),
        .string => |x| try w.str(x),
        .array => |xs| {
            try w.beginArray();
            for (xs) |x| try writeValue(w, x, null);
            try w.endArray();
        },
        .object, .lazy => {
            if (v == .lazy and (but == null or !v.isObject())) return w.rawValue(v.lazy);
            try w.beginObject();
            var it = @import("../view/jsonread.zig").Fields.of(v);
            while (it.next()) |f| {
                if (but) |x| if (std.mem.eql(u8, x, f.key)) continue;
                try w.key(f.key);
                try writeValue(w, f.value, null);
            }
            try w.endObject();
        },
    }
}
