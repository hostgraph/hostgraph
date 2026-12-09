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
const Stats = @import("../tx/stats.zig").Stats;

const Event = event.Event;
const Op = event.Op;
const Target = resolve.Target;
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

pub const Handler = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    listener: sys.fd_t,
    writer: *Writer,
    store: *undo.Store,
    procs: *Procs,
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
    /// Objects created in the session (group-commit rule, invariant 1).
    created: objset.Set,
    /// Created paths whose object is stat'ed at the next notification.
    pending: objset.Pending,
    /// Session start (realtime): an object born before it is never treated
    /// as created in the session.
    start: sys.timespec,
    warned_log_failure: bool = false,
    /// Steps that changed something (for the end-of-session summary).
    changed_steps: std.AutoHashMapUnmanaged(u32, void) = .empty,

    pub fn handle(h: *Handler, n: *const sys.SeccompNotif) void {
        const t0 = sys.clockMonotonic();
        h.stats.notifications += 1;
        _ = h.arena.reset(.retain_capacity);
        const v = h.process(n);
        switch (v) {
            .drop => h.stats.stale_notifications += 1,
            .cont => h.respond(n.id, 0, sys.SECCOMP_USER_NOTIF_FLAG_CONTINUE),
            .fail => |e| h.respond(n.id, -e, 0),
        }
        const t1 = sys.clockMonotonic();
        const ns: u64 = @intCast((t1.sec - t0.sec) * 1_000_000_000 + (t1.nsec - t0.nsec));
        h.stats.handle_ns += ns;
        h.stats.max_handle_ns = @max(h.stats.max_handle_ns, ns);
    }

    fn respond(h: *Handler, id: u64, err: i32, flags: u32) void {
        var resp = sys.SeccompNotifResp{ .id = id, .val = 0, .err = err, .flags = flags };
        _ = sys.ioctl(h.listener, sys.SECCOMP_IOCTL_NOTIF_SEND, @intFromPtr(&resp)) catch {
            // ENOENT: the tracee died or was interrupted by a signal; the
            // syscall will be restarted and notified again.
            h.stats.stale_notifications += 1;
        };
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
        const st = h.readStatus(tid) orelse {
            // The thread is gone (or /proc is not readable): nothing to record.
            return if (tracee.idValid(h.listener, n.id)) .cont else .drop;
        };
        if (st.tgid != h.procs.root) h.ensureAncestors(st.ppid, 0);
        _ = h.procs.observe(st.tgid, st.ppid, st.name, h.startKey(st.tgid, st.ppid)) catch return .cont;
        if (h.pending.items.items.len > 0) h.pending.resolve(h, lookupPending);
        var c = Call{
            .h = h,
            .n = n,
            .tid = tid,
            .tgid = st.tgid,
            .kind = kind,
            .a = n.data.args,
            .res = .{ .tgid = st.tgid, .tid = tid },
        };
        c.chain = h.procs.chain(st.tgid, &c.chain_buf);
        return c.run();
    }

    /// A created path: learn its object's identity (objset.Pending).
    fn lookupPending(h: *Handler, path: []const u8) objset.Lookup {
        var zb: [PATH_MAX + 1]u8 = undefined;
        if (path.len >= zb.len) return .gone;
        @memcpy(zb[0..path.len], path);
        zb[path.len] = 0;
        const pz: [*:0]const u8 = @ptrCast(&zb);
        var stx: sys.Statx = undefined;
        sys.statx(sys.AT_FDCWD, pz, sys.AT_SYMLINK_NOFOLLOW, &stx) catch
            return if (sys.last_errno == sys.ENOENT) .missing else .gone;
        const k = objset.keyOf(&stx, if (stx.mask & sys.STATX_BTIME == 0) generationOf(pz, stx.mode) else null);
        if (k) |key| {
            if (objset.bornAfter(key, h.start)) {
                h.created.add(key);
                h.stats.created_tracked += 1;
                return .found;
            }
        }
        h.stats.created_untracked += 1;
        return .found;
    }

    /// Identity of an existing target (objset.Key), null if not provable.
    fn targetKey(_: *Handler, t: *const Target) ?objset.Key {
        if (!t.exists) return null;
        if (t.stx.mask & sys.STATX_BTIME != 0) return objset.keyOf(&t.stx, null);
        var pb: [48]u8 = undefined;
        return objset.keyOf(&t.stx, generationOf(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{t.fd}), t.stx.mode));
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
            h.created.markHoldsPre(objset.keyOf(&stx, if (stx.mask & sys.STATX_BTIME == 0) generationOf(dz, stx.mode) else null));
            if (i == 0) break;
        }
    }

    pub fn priorOf(h: *Handler, path: []const u8) ?u64 {
        return h.paths.get(path);
    }

    pub fn mark(h: *Handler, path: []const u8, seq: u64) void {
        if (h.paths.contains(path)) return;
        const owned = h.gpa.dupe(u8, path) catch return;
        h.paths.put(h.gpa, owned, seq) catch h.gpa.free(owned);
    }

    pub fn emit(h: *Handler, ev_in: Event, sync: bool) !u64 {
        var ev = ev_in;
        if (ev.ppid == null) {
            if (h.procs.get(ev.pid)) |p| ev.ppid = p.ppid;
        }
        const seq = h.writer.append(ev, sync) catch |e| {
            if (!h.warned_log_failure) {
                sys.stderrPrint("hostgraph: cannot write event log (errno {d}); failing mutating syscalls with EIO\n", .{sys.last_errno});
                h.warned_log_failure = true;
            }
            return e;
        };
        switch (ev.op) {
            .exec, .denied, .checkpoint, .step, .step_end => {},
            else => h.changed_steps.put(h.gpa, ev.step, {}) catch {},
        }
        return seq;
    }
};

const Snap = struct {
    before: event.Before,
    uncaptured: ?[]const u8 = null,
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

    /// Read a path argument. null: unreadable (the syscall will fail with
    /// EFAULT or ENAMETOOLONG itself).
    fn readPath(c: *Call, addr: u64) ?[]const u8 {
        const buf = c.arena().alloc(u8, PATH_MAX) catch return null;
        return tracee.readString(c.tid, addr, buf) catch null;
    }

    fn pathBuf(c: *Call) []u8 {
        return c.arena().alloc(u8, PATH_MAX) catch &.{};
    }

    fn resolvePath(c: *Call, dirfd: i32, path: []const u8, follow: bool) ?Target {
        return c.res.resolve(dirfd, path, follow, 0, c.pathBuf()) catch null;
    }

    /// Path argument with *at() flags: AT_EMPTY_PATH + "" means the fd itself.
    fn resolveAt(c: *Call, dirfd: i32, path: []const u8, at_flags: u32, follow_default: bool) ?Target {
        if (path.len == 0) {
            if (at_flags & sys.AT_EMPTY_PATH != 0) return c.res.resolveFd(dirfd, c.pathBuf()) catch null;
            return null;
        }
        const follow = follow_default and (at_flags & sys.AT_SYMLINK_NOFOLLOW == 0);
        return c.resolvePath(dirfd, path, follow);
    }

    fn resolveFdArg(c: *Call, fd: i32) ?Target {
        return c.res.resolveFd(fd, c.pathBuf()) catch null;
    }

    fn snapshot(c: *Call, t: *Target) Snap {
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
        switch (k) {
            .file => {
                const key = inodeKey(&t.stx);
                if (key) |ik| if (c.h.inodes.get(ik)) |seq| {
                    // A hardlink of a file whose original we already saved.
                    s.before.same_inode_as = seq;
                    return s;
                };
                if (resolve.isPseudoFs(t.fstype)) {
                    s.uncaptured = std.fmt.allocPrint(c.arena(), "file on {s} filesystem: content not saved", .{resolve.fsName(t.fstype)}) catch "pseudo filesystem";
                } else switch (c.h.store.save(t.fd, t.stx.size)) {
                    .saved => |r| {
                        s.before.sha256 = r.sha256;
                        s.before.size = r.size;
                        s.inode = key;
                    },
                    .uncaptured => |r| s.uncaptured = c.arena().dupe(u8, r) catch "copy failed",
                }
            },
            .symlink => {
                const buf = c.pathBuf();
                if (sys.readlinkat(t.fd, "", buf)) |l| {
                    s.before.link = l;
                } else |_| {
                    s.uncaptured = std.fmt.allocPrint(c.arena(), "symlink target unreadable: errno {d}", .{sys.last_errno}) catch "symlink target unreadable";
                }
            },
            .blk => s.uncaptured = "block device",
            else => {},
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
    /// removal, rename or xattr change of objects that were all created in
    /// the session is group-committed (losing it can only leave leftovers).
    fn mustSyncNow(c: *Call, ev: Event) bool {
        const r = event.syncReason(ev);
        switch (r) {
            .none => return false,
            .unlink, .rmdir, .rename, .setxattr => if (c.only_new) {
                c.h.stats.deferred(r);
                return false;
            },
            else => {},
        }
        return true;
    }

    /// Refuse mutations of the state dir. Returns a verdict if refused.
    fn guard(c: *Call, op: Op, path: []const u8) ?Verdict {
        if (c.h.state_dir.len == 0 or !pathutil.isUnder(path, c.h.state_dir)) return null;
        var ev = c.base(.denied, path);
        ev.for_op = op;
        ev.reason = "the state dir is off-limits to the session";
        _ = c.emit(ev, true);
        return .{ .fail = sys.EACCES };
    }

    /// Event for an existing object: first touch records `before`.
    fn touch(c: *Call, ev_in: Event, t: *Target) Verdict {
        if (c.guard(ev_in.op, t.path)) |v| return v;
        var ev = ev_in;
        ev.path = t.path;
        if (c.h.priorOf(t.path)) |p| {
            ev.prior = p;
            _ = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
            return .cont;
        }
        const s = c.snapshot(t);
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

    /// Event for a path that does not exist yet (create, mkdir, link, ...).
    fn create(c: *Call, ev_in: Event, path: []const u8) Verdict {
        if (c.guard(ev_in.op, path)) |v| return v;
        var ev = ev_in;
        ev.path = path;
        if (c.h.priorOf(path)) |p| ev.prior = p;
        const seq = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        c.h.mark(path, seq);
        // A new object (a link adds a name to an existing one, see link()).
        if (ev.op != .link) c.h.pending.add(path);
        return .cont;
    }

    fn uncapturedNoPath(c: *Call, for_op: Op, reason: []const u8) Verdict {
        var ev = c.base(.uncaptured, null);
        ev.for_op = for_op;
        ev.reason = reason;
        c.h.stats.uncaptured += 1;
        _ = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        return .cont;
    }

    fn run(c: *Call) Verdict {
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
            .setxattr => c.xattr(sys.AT_FDCWD, c.a[0], 0, c.a[1], false, false),
            .lsetxattr => c.xattr(sys.AT_FDCWD, c.a[0], sys.AT_SYMLINK_NOFOLLOW, c.a[1], false, false),
            .fsetxattr => c.xattr(c.i32Arg(0), 0, 0, c.a[1], false, true),
            .removexattr => c.xattr(sys.AT_FDCWD, c.a[0], 0, c.a[1], true, false),
            .lremovexattr => c.xattr(sys.AT_FDCWD, c.a[0], sys.AT_SYMLINK_NOFOLLOW, c.a[1], true, false),
            .fremovexattr => c.xattr(c.i32Arg(0), 0, 0, c.a[1], true, true),
            .setxattrat => c.xattr(c.i32Arg(0), c.a[1], c.u32Arg(2), c.a[3], false, false),
            .removexattrat => c.xattr(c.i32Arg(0), c.a[1], c.u32Arg(2), c.a[3], true, false),
            .file_setattr => c.setattr(),
        };
    }

    // ------------------------------------------------------------ exec

    fn exec(c: *Call, dirfd: i32, path_addr: u64, argv_addr: u64, flags: u32) Verdict {
        const path = c.readPath(path_addr) orelse return .cont;
        const argv = tracee.readArgv(c.tid, argv_addr, c.arena()) catch tracee.Argv{ .args = &.{}, .truncated = true };
        if (!c.valid()) return .drop;
        var t = c.resolveAt(dirfd, path, flags, true) orelse return .cont;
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
        const name = if (argv.args.len > 0 and argv.args[0].len > 0) pathutil.basename(argv.args[0]) else pathutil.basename(t.path);
        c.h.procs.setName(c.tgid, name) catch {};
        // Refresh the chain cache of this call is not needed: exec is the last action.
        return .cont;
    }

    // ------------------------------------------------------------ open

    fn open(c: *Call, dirfd: i32, path_addr: u64, flags: u32, resolve_flags: u64) Verdict {
        if (flags & sys.O_WRITE_MASK == 0) return .cont;
        // O_PATH: the kernel ignores O_CREAT/O_TRUNC/access mode.
        if (flags & sys.O_PATH != 0) return .cont;
        // O_TMPFILE: anonymous until linkat, captured there.
        if (flags & sys.O_TMPFILE_FLAG != 0) return .cont;
        const path = c.readPath(path_addr) orelse return .cont;
        if (!c.valid()) return .drop;
        const excl_create = (flags & sys.O_CREAT != 0) and (flags & sys.O_EXCL != 0);
        const follow = (flags & sys.O_NOFOLLOW == 0) and !excl_create;
        var t = c.res.resolve(dirfd, path, follow, resolve_flags, c.pathBuf()) catch return .cont;
        defer t.deinit();
        return c.openTarget(&t, flags);
    }

    fn openTarget(c: *Call, t: *Target, flags: u32) Verdict {
        var ev = c.base(.write, t.path);
        ev.flags = flags;
        if (!t.exists) {
            if (flags & sys.O_CREAT == 0) return .cont; // ENOENT
            ev.op = .create;
            return c.create(ev, t.path);
        }
        if (flags & sys.O_CREAT != 0 and flags & sys.O_EXCL != 0) return .cont; // EEXIST
        switch (t.stx.mode & sys.S_IFMT) {
            sys.S_IFREG => {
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

    fn openat2(c: *Call) Verdict {
        const usize_ = c.a[3];
        if (usize_ < @sizeOf(sys.OpenHow)) return .cont; // EINVAL
        var how: sys.OpenHow = undefined;
        tracee.readBytes(c.tid, c.a[2], std.mem.asBytes(&how)) catch return .cont;
        const flags: u32 = @truncate(how.flags);
        if (flags & sys.O_WRITE_MASK == 0) return if (c.valid()) .cont else .drop;
        return c.open(c.i32Arg(0), c.a[1], flags, how.resolve);
    }

    fn openByHandle(c: *Call) Verdict {
        const flags = c.u32Arg(2);
        if (flags & sys.O_WRITE_MASK == 0) return .cont;
        var hb: [8 + 128]u8 align(8) = undefined;
        tracee.readBytes(c.tid, c.a[1], hb[0..8]) catch return .cont;
        const nbytes = std.mem.readInt(u32, hb[0..4], .little);
        if (nbytes > 128) return .cont; // EINVAL
        tracee.readBytes(c.tid, c.a[1] + 8, hb[8 .. 8 + nbytes]) catch return .cont;
        if (!c.valid()) return .drop;
        var mfd_path_buf: [64]u8 = undefined;
        const mount_fd = c.i32Arg(0);
        const mfd_path = if (mount_fd == sys.AT_FDCWD)
            sys.bufPrintZ(&mfd_path_buf, "/proc/{d}/cwd", .{c.tid})
        else
            sys.bufPrintZ(&mfd_path_buf, "/proc/{d}/fd/{d}", .{ c.tid, mount_fd });
        // open_by_handle_at rejects O_PATH fds (EBADF): reopen for reading.
        const mfd = sys.open(mfd_path, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOCTTY | sys.O_CLOEXEC, 0) catch {
            const r = std.fmt.allocPrint(c.arena(), "open_by_handle_at: cannot open mount fd (errno {d})", .{sys.last_errno}) catch "open_by_handle_at";
            return c.uncapturedNoPath(if (flags & sys.O_TRUNC != 0) .truncate else .write, r);
        };
        defer sys.close(mfd);
        const rc = std.os.linux.syscall3(.open_by_handle_at, @bitCast(@as(isize, mfd)), @intFromPtr(&hb), sys.O_PATH | sys.O_CLOEXEC);
        const e = sys.errnoOf(rc);
        if (e != 0) {
            const r = std.fmt.allocPrint(c.arena(), "open_by_handle_at: cannot resolve handle (errno {d})", .{e}) catch "open_by_handle_at";
            return c.uncapturedNoPath(if (flags & sys.O_TRUNC != 0) .truncate else .write, r);
        }
        const fd: sys.fd_t = @intCast(rc);
        var t = Target{ .fd = fd, .exists = true };
        defer t.deinit();
        sys.fstatx(fd, &t.stx) catch return .cont;
        var pb: [48]u8 = undefined;
        t.path = sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{fd}), c.pathBuf()) catch return .cont;
        t.fstype = sys.fstatfsType(fd) catch 0;
        return c.openTarget(&t, flags);
    }

    // ------------------------------------------------------------ path ops

    fn truncate(c: *Call) Verdict {
        const path = c.readPath(c.a[0]) orelse return .cont;
        if (!c.valid()) return .drop;
        var t = c.resolvePath(sys.AT_FDCWD, path, true) orelse return .cont;
        defer t.deinit();
        if (!t.isKind(sys.S_IFREG)) return .cont;
        return c.touch(c.base(.truncate, t.path), &t);
    }

    fn unlink(c: *Call, dirfd: i32, path_addr: u64, flags: u32) Verdict {
        const path = c.readPath(path_addr) orelse return .cont;
        if (!c.valid()) return .drop;
        var t = c.resolvePath(dirfd, path, false) orelse return .cont;
        defer t.deinit();
        if (!t.exists) return .cont;
        const is_dir = t.isKind(sys.S_IFDIR);
        const key = c.h.targetKey(&t);
        c.only_new = c.h.created.onlyNew(key);
        if (flags & sys.AT_REMOVEDIR != 0) {
            if (!is_dir or !dirIsEmpty(t.fd)) return .cont; // ENOTDIR / ENOTEMPTY
            const v = c.touch(c.base(.rmdir, t.path), &t);
            if (v == .cont) c.h.created.remove(key);
            return v;
        }
        if (is_dir) return .cont; // EISDIR
        const v = c.touch(c.base(.unlink, t.path), &t);
        // Last name gone: the inode number may be reused by another object.
        if (v == .cont and t.stx.nlink <= 1) c.h.created.remove(key);
        return v;
    }

    fn rename(c: *Call, odir: i32, old_addr: u64, ndir: i32, new_addr: u64, flags: u32) Verdict {
        const old = c.readPath(old_addr) orelse return .cont;
        const new = c.readPath(new_addr) orelse return .cont;
        if (!c.valid()) return .drop;
        var src = c.resolvePath(odir, old, false) orelse return .cont;
        defer src.deinit();
        if (!src.exists) return .cont;
        var dst = c.resolvePath(ndir, new, false) orelse return .cont;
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
        const src_key = c.h.targetKey(&src);
        const dst_key = if (dst.exists) c.h.targetKey(&dst) else null;
        const src_new = c.h.created.onlyNew(src_key);
        const dst_new = dst.exists and c.h.created.onlyNew(dst_key);
        c.only_new = src_new and (!dst.exists or dst_new);

        // Source: original state at its old name.
        var src_snap: ?Snap = null;
        var dst_snap: ?Snap = null;
        if (c.h.priorOf(src.path)) |p| {
            ev.prior = p;
        } else {
            const s = c.snapshot(&src);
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
            const s = c.snapshot(&dst);
            if (s.uncaptured) |r| {
                ev.to_prior = c.uncapturedFor(.rename, dst.path, s, r) orelse return .{ .fail = sys.EIO };
            } else {
                ev.to_before = s.before;
                dst_snap = s;
            }
        } else {
            ev.to_absent = true;
        }
        const seq = c.emit(ev, true) orelse return .{ .fail = sys.EIO };
        if (src_snap) |s| s.commit(c.h, seq);
        if (dst_snap) |s| s.commit(c.h, seq);
        c.h.mark(src.path, seq);
        c.h.mark(dst.path, seq);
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

    fn mknode(c: *Call, op: Op, dirfd: i32, path_addr: u64, mode: u32) Verdict {
        const path = c.readPath(path_addr) orelse return .cont;
        if (!c.valid()) return .drop;
        var t = c.resolvePath(dirfd, path, false) orelse return .cont;
        defer t.deinit();
        if (t.exists) return .cont; // EEXIST
        var ev = c.base(op, t.path);
        ev.new_mode = mode & 0o7777;
        if (op == .create) {
            const fmt = mode & sys.S_IFMT;
            ev.node = if (fmt == 0) .file else event.kindFromMode(fmt);
        }
        return c.create(ev, t.path);
    }

    fn link(c: *Call, odir: i32, old_addr: u64, ndir: i32, new_addr: u64, flags: u32) Verdict {
        const old = c.readPath(old_addr) orelse return .cont;
        const new = c.readPath(new_addr) orelse return .cont;
        if (!c.valid()) return .drop;
        var dst = c.resolvePath(ndir, new, false) orelse return .cont;
        defer dst.deinit();
        if (dst.exists) return .cont; // EEXIST
        var ev = c.base(.link, dst.path);
        if (old.len == 0) {
            // linkat(fd, "", ..., AT_EMPTY_PATH): typically an O_TMPFILE fd.
            if (flags & sys.AT_EMPTY_PATH == 0) return .cont;
            ev.target = c.fdLinkName(odir) orelse "(unknown fd)";
            const v = c.create(ev, dst.path);
            // Usually an O_TMPFILE inode, created in the session (if not,
            // its birth time says so and it is not tracked).
            if (v == .cont) c.h.pending.add(dst.path);
            return v;
        }
        var src = c.resolvePath(odir, old, flags & sys.AT_SYMLINK_FOLLOW != 0) orelse return .cont;
        defer src.deinit();
        if (!src.exists) return .cont;
        ev.target = src.path;
        const v = c.create(ev, dst.path);
        if (v == .cont and !c.h.created.onlyNew(c.h.targetKey(&src))) c.h.markAncestors(dst.path);
        return v;
    }

    fn fdLinkName(c: *Call, fd: i32) ?[]const u8 {
        var pb: [64]u8 = undefined;
        return sys.readlinkat(sys.AT_FDCWD, sys.bufPrintZ(&pb, "/proc/{d}/fd/{d}", .{ c.tid, fd }), c.pathBuf()) catch null;
    }

    fn symlink(c: *Call, target_addr: u64, ndir: i32, new_addr: u64) Verdict {
        const target = c.readPath(target_addr) orelse return .cont;
        const new = c.readPath(new_addr) orelse return .cont;
        if (!c.valid()) return .drop;
        var t = c.resolvePath(ndir, new, false) orelse return .cont;
        defer t.deinit();
        if (t.exists) return .cont;
        var ev = c.base(.symlink, t.path);
        ev.target = target;
        return c.create(ev, t.path);
    }

    /// Target of a metadata op: fd-based, or path with *at() flags.
    fn metaTarget(c: *Call, dirfd: i32, path_addr: u64, at_flags: u32, fd_based: bool) ?Target {
        if (fd_based) {
            if (!c.valid()) return null;
            return c.resolveFdArg(dirfd);
        }
        const path = c.readPath(path_addr) orelse return null;
        if (!c.valid()) return null;
        return c.resolveAt(dirfd, path, at_flags, true);
    }

    fn chmod(c: *Call, dirfd: i32, path_addr: u64, mode: u32, at_flags: u32, fd_based: bool) Verdict {
        var t = c.metaTarget(dirfd, path_addr, at_flags, fd_based) orelse return if (c.valid()) .cont else .drop;
        defer t.deinit();
        if (!t.exists) return .cont;
        var ev = c.base(.chmod, t.path);
        ev.new_mode = mode & 0o7777;
        return c.touch(ev, &t);
    }

    fn chown(c: *Call, dirfd: i32, path_addr: u64, uid: u32, gid: u32, at_flags: u32, fd_based: bool) Verdict {
        var t = c.metaTarget(dirfd, path_addr, at_flags, fd_based) orelse return if (c.valid()) .cont else .drop;
        defer t.deinit();
        if (!t.exists) return .cont;
        var ev = c.base(.chown, t.path);
        ev.new_uid = if (uid == 0xffffffff) -1 else uid;
        ev.new_gid = if (gid == 0xffffffff) -1 else gid;
        return c.touch(ev, &t);
    }

    fn xattr(c: *Call, dirfd: i32, path_addr: u64, at_flags: u32, name_addr: u64, remove: bool, fd_based: bool) Verdict {
        var nbuf: [256]u8 = undefined;
        const name = tracee.readString(c.tid, name_addr, &nbuf) catch return .cont;
        const name_owned = c.arena().dupe(u8, name) catch return .cont;
        var t = c.metaTarget(dirfd, path_addr, at_flags, fd_based) orelse return if (c.valid()) .cont else .drop;
        defer t.deinit();
        if (!t.exists) return .cont;
        var ev = c.base(.setxattr, t.path);
        ev.xattr = name_owned;
        ev.xattr_remove = remove;
        c.only_new = c.h.created.onlyNew(c.h.targetKey(&t));
        c.readXattrBefore(&ev, t.path, name_owned);
        return c.touch(ev, &t);
    }

    fn readXattrBefore(c: *Call, ev: *Event, path: []const u8, name: []const u8) void {
        const pz = c.arena().dupeSentinel(u8, path, 0) catch return;
        const nz = c.arena().dupeSentinel(u8, name, 0) catch return;
        const buf = c.arena().alloc(u8, 65536) catch return;
        if (sys.lgetxattr(pz, nz, buf)) |n| {
            const enc = std.base64.standard.Encoder;
            const out = c.arena().alloc(u8, enc.calcSize(n)) catch return;
            ev.xattr_before = enc.encode(out, buf[0..n]);
        } else |_| {
            ev.xattr_before_state = switch (sys.last_errno) {
                sys.ENODATA => "absent",
                sys.ERANGE => "too large (over 64 KiB), not saved",
                else => std.fmt.allocPrint(c.arena(), "unreadable: errno {d}", .{sys.last_errno}) catch "unreadable",
            };
        }
    }

    fn setattr(c: *Call) Verdict {
        // file_setattr(dfd, filename, struct file_attr *, size, at_flags)
        var t = c.metaTarget(c.i32Arg(0), c.a[1], c.u32Arg(4), false) orelse return if (c.valid()) .cont else .drop;
        defer t.deinit();
        if (!t.exists) return .cont;
        return c.touch(c.base(.setattr, t.path), &t);
    }
};


/// Creation key of a process (procs.zig), from /proc/<tgid>/stat.
pub fn readStartKey(tgid: i32) ?procs_mod.Key {
    var pb: [48]u8 = undefined;
    var b: [1024]u8 = undefined;
    const s = sys.readFile(sys.bufPrintZ(&pb, "/proc/{d}/stat", .{tgid}), &b) catch return null;
    const ticks = pathutil.statStartTime(s) orelse return null;
    return .{ .ticks = ticks, .pid = tgid };
}

/// Inode generation (FS_IOC_GETVERSION) of a regular file or directory, for
/// filesystems without birth time. Other kinds are not opened (opening a
/// device can have side effects): null, never provably session-created.
/// `path` is a real path (not followed if it is a symlink now) or one of our
/// /proc/self/fd magic links (followed: that is the object).
fn generationOf(path: [*:0]const u8, mode: u32) ?u32 {
    const fmt = mode & sys.S_IFMT;
    if (fmt != sys.S_IFREG and fmt != sys.S_IFDIR) return null;
    const magic = std.mem.startsWith(u8, std.mem.span(path), "/proc/self/fd/");
    const nofollow: u32 = if (magic) 0 else sys.O_NOFOLLOW;
    const fd = sys.open(path, sys.O_RDONLY | sys.O_NONBLOCK | sys.O_NOCTTY | nofollow | sys.O_CLOEXEC, 0) catch return null;
    defer sys.close(fd);
    var gen: u64 = 0;
    _ = sys.ioctl(fd, sys.FS_IOC_GETVERSION, @intFromPtr(&gen)) catch return null;
    return @truncate(gen);
}

fn dirIsEmpty(opath_fd: sys.fd_t) bool {
    var pb: [48]u8 = undefined;
    const fd = sys.open(sys.bufPrintZ(&pb, "/proc/self/fd/{d}", .{opath_fd}), sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0) catch return true;
    defer sys.close(fd);
    var buf: [1024]u8 align(8) = undefined;
    var it = sys.DirIter{ .buf = &buf, .fd = fd };
    const first = it.next() catch return true;
    return first == null;
}
