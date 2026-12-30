//! Event model (schema v1). One JSON object per line in events.jsonl.
//!
//! Field order is fixed: v, seq, ts, step, pid, chain, op, path, then
//! op-specific fields, then before, after. Pure code, unit-tested anywhere.
//! The schema is documented in docs/events.md.

const std = @import("std");
const json = @import("json.zig");

pub const SCHEMA_VERSION = 1;

pub const Op = enum {
    exec,
    create,
    write,
    truncate,
    unlink,
    rename,
    mkdir,
    rmdir,
    chmod,
    chown,
    link,
    symlink,
    setxattr,
    setattr,
    denied,
    uncaptured,
    /// `hostgraph checkpoint <label>` inside the session.
    checkpoint,
    /// A typed command line starts (bash step hooks); `step` is its number.
    step,
    /// The typed line of `step` has finished (the prompt came back).
    step_end,
    /// Timestamps set (utime, utimes, futimesat, utimensat).
    utimes,
    /// The identity of an object a create/mkdir/symlink/mknod/link event
    /// (`of`) brought into existence, learned after its syscall ran.
    identity,
    /// At a checkpoint: a regular file a session process holds open for
    /// writing; `before` is its state at the checkpoint.
    held,
    /// At session end: the state of a path the session touched (`state`,
    /// null when nothing is there).
    final,
    /// Rollback transactions: plan step `rb_step` finished (its action is
    /// durable) or was skipped (`reason`).
    rb_done,
    rb_skipped,
    /// A write opened under /proc/sys (phase 2 step 12): `key`, and on the
    /// first touch per capture interval `value_before`. In rollback
    /// transactions also `value`, the value it wrote.
    sysctl,
    /// A process used an interface that changes network kernel state
    /// (phase 2 step 13): `via` says which (a netlink socket, iptables-legacy's
    /// setsockopt, a SIOC* ioctl named in `ioctl`). Attribution only: what
    /// changed is in the snapshots (`net/`) and the `netstate` events.
    net,
    /// At session end: a network object that differs between the start
    /// and end snapshots (`object`, `source`, `change`) and who changed it
    /// (`by`, `steps`, `outside`).
    netstate,
    /// A change in the risk zone (`/etc` by default, phase 2 step 14) that
    /// no session event made: found at the session's first touch of the
    /// path (`found`: "touch"), at a checkpoint or at session end. `for`:
    /// the op it stands for (write, chmod, create, mkdir, symlink, unlink,
    /// rmdir), `change` (modified, created, removed), `before` from the
    /// pre-copy; `attributed` true when a daemon client of the session
    /// (`by`, in `step`) ran when it changed: rollback treats it as that
    /// op; else `reason`, and rollback reports it.
    external,
    /// The session's command has ended and left processes running (once,
    /// synced; docs/events.md -> What the session left running): every
    /// other process of the session had ended by `left.rt_ns`. `left`:
    /// the processes, and what they hold open for writing then.
    left,
};

/// Op `left`.
pub const Left = struct {
    /// The instant, taken after the walk: on CLOCK_REALTIME and
    /// CLOCK_BOOTTIME, ns, and the boot.
    rt_ns: i64,
    bt_ns: i64,
    boot: []const u8,
    pids: []const i32,
    comms: []const []const u8,
    /// "major:minor ino" of each regular file open for writing or mapped
    /// shared and writable.
    held: []const []const u8,
    /// The walk never saw the same twice: anything may be held open.
    unstable: bool = false,
    /// CLOCK_REALTIME, ns, when the snapshots of units, kernel parameters
    /// and network (`*-left.txt`), taken before the walk, began.
    snap_ns: i64 = 0,
    /// Processes that were there then and had ended at the walk.
    snap_pids: []const i32 = &.{},
};

/// Timestamp as "sec.nsec" in JSON.
pub const Time = struct {
    sec: i64,
    nsec: u32,

    pub fn of(t: *const [16]u8) Time {
        return .{ .sec = std.mem.readInt(i64, t[0..8], .little), .nsec = std.mem.readInt(u32, t[8..12], .little) };
    }

    pub fn format(t: Time, out: *[32]u8) []const u8 {
        return std.fmt.bufPrint(out, "{d}.{d:0>9}", .{ t.sec, t.nsec }) catch unreachable;
    }
};

/// A directory's times before the session first changed its entries in a
/// capture interval (`parent_before`, `to_parent_before`), with its
/// identity: rollback puts the times back (rollback_data 2).
pub const ParentTimes = struct {
    id: Id,
    atime: Time,
    mtime: Time,
    ctime: Time,
};

/// A time argument of utime*/utimensat.
pub const SetTime = union(enum) { now, omit, at: Time };

/// Identity of an object: (dev, ino) plus a stamp that changes when the inode
/// number is reused (birth time, or the inode generation where the
/// filesystem has none; null when neither is known), and its kind.
pub const Id = struct {
    dev_major: u32,
    dev_minor: u32,
    ino: u64,
    btime: ?Time = null,
    gen: ?u32 = null,
    kind: FileKind,
};

pub const Xattr = struct {
    name: []const u8,
    /// Raw value (base64 in JSON).
    value: []const u8,
};

pub const XattrError = struct { name: []const u8, errno: u16 };

/// FS_IOC_FSGETXATTR / file_getattr fields we record.
pub const Fsx = struct { xflags: u64, projid: u32 };

pub const FileKind = enum { file, dir, symlink, fifo, socket, chr, blk, unknown };

pub fn kindFromMode(mode: u32) FileKind {
    return switch (mode & 0o170000) {
        0o100000 => .file,
        0o040000 => .dir,
        0o120000 => .symlink,
        0o010000 => .fifo,
        0o140000 => .socket,
        0o020000 => .chr,
        0o060000 => .blk,
        else => .unknown,
    };
}

/// State of a path before the session first touched it.
pub const Before = struct {
    kind: FileKind,
    /// Permission bits including setuid/setgid/sticky (mode & 0o7777).
    mode: u32,
    uid: u32,
    gid: u32,
    size: u64,
    nlink: u32,
    ino: u64,
    /// Hex sha256 of the saved original content (undo/<2>/<64>), regular files only.
    sha256: ?[64]u8 = null,
    /// Symlink target, symlinks only.
    link: ?[]const u8 = null,
    /// Hardlink: this inode's original content was already saved, under
    /// another name, by the event with this seq. Its current content is no
    /// longer original, so it is not copied again.
    same_inode_as: ?u64 = null,

    // Full metadata (phase 2). ctime is for comparison only.
    atime: ?Time = null,
    mtime: ?Time = null,
    ctime: ?Time = null,
    /// Every xattr (null: the list could not be read, see xattrs_error).
    xattrs: ?[]const Xattr = null,
    xattrs_unreadable: []const XattrError = &.{},
    xattrs_error: ?u16 = null,
    /// sha256 over the xattrs (`final` states, see xattrsHash).
    xattrs_sha256: ?[64]u8 = null,
    /// FS_IOC_GETFLAGS (null: not supported for this object or filesystem).
    flags: ?u32 = null,
    fsx: ?Fsx = null,
};

pub const Event = struct {
    seq: u64,
    ts_sec: i64,
    ts_nsec: i64,
    step: u32,
    pid: i32,
    /// Parent tgid of `pid` as the supervisor knew it (null: unknown).
    ppid: ?i32 = null,
    chain: []const []const u8,
    op: Op,
    path: ?[]const u8,

    /// Syscall that produced the event (diagnostics).
    sys: ?[]const u8 = null,
    /// The path was already touched by the event with this seq; its original
    /// state is recorded there. Set instead of `before` on later touches.
    prior: ?u64 = null,

    // exec
    argv: ?[]const []const u8 = null,
    argv_truncated: bool = false,
    /// Exec of Hostgraph's own step hook: argv cut to `<bin> _step start|end`
    /// (the typed line belongs only in the `step` event, or nowhere).
    argv_redacted: bool = false,

    // open-for-write
    flags: ?u32 = null,

    // rename
    to: ?[]const u8 = null,
    to_before: ?Before = null,
    to_prior: ?u64 = null,
    /// Destination did not exist before the rename.
    to_absent: bool = false,
    exchange: bool = false,

    /// Name-changing ops (create, mkdir, mknod, symlink, link, unlink,
    /// rmdir, rename): the times of the directory holding `path` (and,
    /// for renames, `to`), on its first entry change per capture interval.
    parent_before: ?ParentTimes = null,
    to_parent_before: ?ParentTimes = null,

    // link / symlink: what the new name points to
    target: ?[]const u8 = null,

    // chmod / chown
    new_mode: ?u32 = null,
    new_uid: ?i64 = null,
    new_gid: ?i64 = null,

    // setxattr
    xattr: ?[]const u8 = null,
    xattr_remove: bool = false,
    /// Previous value of that xattr, base64; null if it did not exist or
    /// could not be read (see xattr_before_state).
    xattr_before: ?[]const u8 = null,
    xattr_before_state: ?[]const u8 = null,

    // create (mknod): kind of node created
    node: ?FileKind = null,

    // checkpoint
    label: ?[]const u8 = null,
    /// Checkpoint number, 1, 2, ... per transaction.
    n: ?u32 = null,

    // step: the line as typed; null if it never reached the shell's history
    line: ?[]const u8 = null,
    line_truncated: bool = false,

    // uncaptured
    reason: ?[]const u8 = null,
    /// For uncaptured: the op we could not capture.
    for_op: ?Op = null,

    /// Identity of the object at `path` before the syscall (link: the
    /// object the new name will refer to; identity: the new object).
    id: ?Id = null,
    /// Identity of the object at `to` before a rename (replaced or exchanged).
    to_id: ?Id = null,
    /// identity: seq of the event that created the object.
    of: ?u64 = null,

    // utimes
    new_atime: ?SetTime = null,
    new_mtime: ?SetTime = null,

    // setattr: inode flags (FS_IOC_SETFLAGS) or xflags/project id
    // (FS_IOC_FSSETXATTR, file_setattr) right before and as requested.
    flags_before: ?u32 = null,
    flags_new: ?u32 = null,
    fsx_before: ?Fsx = null,
    fsx_new: ?Fsx = null,

    // setxattr: the new value
    xattr_new_sha256: ?[64]u8 = null,
    xattr_new_size: ?u64 = null,

    // held: the holder's fd number
    fd: ?i32 = null,

    // final: state at session end (null: absent). Uses the Before layout
    // with xattrs_sha256 instead of the xattrs themselves.
    /// `uncaptured` for a record-only ioctl: its name and the fd's
    /// filesystem type.
    ioctl: ?[]const u8 = null,
    fstype: ?[]const u8 = null,
    /// net (and uncaptured for net): the interface used.
    via: ?[]const u8 = null,
    /// net via nf_tables (a committed nf_tables transaction, D11): its
    /// generation, the objects it touched (`objects`: "table F T", "chain
    /// F T C", "set F T S", keys as in src/net/diff.zig); `tables`: the
    /// table of a legacy replace ("ip filter"). For a commit by
    /// a process outside the session `outside_pid` and `outside_name`
    /// (the event's pid is then the supervisor's); `pid_from: "proc"` when
    /// the committer was found only through /proc (fallback).
    gen: ?u32 = null,
    tables: ?[]const []const u8 = null,
    objects: ?[]const []const u8 = null,
    outside_pid: ?i32 = null,
    outside_name: ?[]const u8 = null,
    pid_from: ?[]const u8 = null,

    // netstate: the object's key (src/net/diff.zig), its source (nft,
    // iptables_nft, legacy, ipset, link, addr, route, rule), the change
    // (added, removed, changed), the attribution (process, step, steps,
    // external), the steps and the outside processes that also changed it.
    object: ?[]const u8 = null,
    source: ?[]const u8 = null,
    change: ?[]const u8 = null,
    by: ?[]const u8 = null,
    steps: ?[]const u32 = null,
    outside: ?[]const []const u8 = null,
    state: ?Before = null,

    // sysctl: the dotted key, the value before (first touch per capture
    // interval, without the final newline) and, on `final` of a /proc/sys
    // path and on a rollback's write, the value.
    key: ?[]const u8 = null,
    value_before: ?[]const u8 = null,
    value: ?[]const u8 = null,

    /// Every path of the event is in a record-only class (path classes,
    /// phase 2 step 9): the class name of `path`. No content was copied
    /// (`before` has no sha256), and rollback never restores it. On
    /// `final`: the class of the path at session end, and the state has
    /// stat fields only (no content hash, xattrs or flags).
    record_only: ?[]const u8 = null,

    // Rollback transactions: the plan step this event belongs to, the
    // event of the rolled-back transaction it inverts, and (identity) the
    // plan's object number the new object stands for.
    rb_step: ?u32 = null,
    rb_of: ?u64 = null,
    rb_obj: ?u32 = null,

    // external: attribution, where it was found, and `before` / `id` as
    // the pre-copy's manifest has them (JSON, written as they are).
    attributed: ?bool = null,
    found: ?[]const u8 = null,
    /// external: the nearest directory above the path that the session
    /// created (a daemon's entry in it), whichever walk found it.
    under: ?[]const u8 = null,
    before_raw: ?[]const u8 = null,
    id_raw: ?[]const u8 = null,

    /// left: see Left.
    left: ?Left = null,

    before: ?Before = null,
};

/// Under the group policy: must this event be durable before its syscall
/// continues? Yes if it records an original state that exists (its blob was
/// just saved, or its metadata/link target is only in this event), and for
/// every op that moves or removes a name or changes an xattr: if such an
/// event were lost, a rollback could not put an original back where it was.
/// Everything else (exec, new names, changes to already-captured paths) can
/// only leave new files behind if lost, and is group-committed.
/// The answer is the reason (meta.json stats count synced events by it).
/// `checkpoint` is synced so that a reported checkpoint is durable.
pub const SyncReason = enum { none, original, unlink, rmdir, rename, setxattr, setattr, uncaptured, checkpoint, left };

pub fn syncReason(ev: Event) SyncReason {
    switch (ev.op) {
        .uncaptured => return .uncaptured,
        .checkpoint => return .checkpoint,
        // What a rollback judges by, whatever happens next.
        .left => return .left,
        else => {},
    }
    if (ev.before != null or ev.to_before != null) return .original;
    if (ev.op == .sysctl and ev.value_before != null) return .original;
    return switch (ev.op) {
        .unlink => .unlink,
        .rmdir => .rmdir,
        .rename => .rename,
        .setxattr => .setxattr,
        .setattr => .setattr,
        else => .none,
    };
}

test syncReason {
    const t = std.testing;
    const b = Before{ .kind = .file, .mode = 0o644, .uid = 0, .gid = 0, .size = 1, .nlink = 1, .ino = 1 };
    const base = Event{ .seq = 0, .ts_sec = 0, .ts_nsec = 0, .step = 0, .pid = 1, .chain = &.{}, .op = .write, .path = "/a" };
    var e = base;
    try t.expect(syncReason(e) == .none); // write to an already-captured path (prior)
    e.before = b;
    try t.expect(syncReason(e) != .none); // first touch of an existing file
    e = base;
    e.op = .create;
    try t.expect(syncReason(e) == .none); // new file: before null
    e.op = .exec;
    try t.expect(syncReason(e) == .none);
    e.op = .unlink;
    try t.expect(syncReason(e) != .none); // even with prior
    e.op = .rename;
    e.to = "/b";
    e.to_absent = true;
    try t.expect(syncReason(e) != .none);
    e = base;
    e.op = .link;
    try t.expect(syncReason(e) == .none);
    e.op = .setattr; // chattr of an already-captured path: still synced
    try t.expect(syncReason(e) != .none);
    e.op = .utimes;
    try t.expect(syncReason(e) == .none);
    e.op = .identity;
    try t.expect(syncReason(e) == .none);
    e.op = .final;
    try t.expect(syncReason(e) == .none);
    e.op = .checkpoint;
    try t.expect(syncReason(e) != .none);
    e.op = .left;
    try t.expect(syncReason(e) != .none);
    e.op = .step;
    try t.expect(syncReason(e) == .none);
    e.op = .step_end;
    try t.expect(syncReason(e) == .none);
    // Reasons: the op of a removal wins only without an original.
    e = base;
    e.op = .unlink;
    try t.expectEqual(SyncReason.unlink, syncReason(e));
    e.before = b;
    try t.expectEqual(SyncReason.original, syncReason(e));
    e.op = .uncaptured;
    try t.expectEqual(SyncReason.uncaptured, syncReason(e));
}

test "encode parent_before" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const pt = ParentTimes{ .id = .{ .dev_major = 253, .dev_minor = 1, .ino = 7, .btime = .{ .sec = 1, .nsec = 2 }, .kind = .dir }, .atime = .{ .sec = 3, .nsec = 4 }, .mtime = .{ .sec = 5, .nsec = 6 }, .ctime = .{ .sec = 7, .nsec = 8 } };
    try encode(&buf, gpa, .{ .seq = 1, .ts_sec = 0, .ts_nsec = 0, .step = 1, .pid = 7, .chain = &.{}, .op = .create, .path = "/e/n", .parent_before = pt });
    try std.testing.expect(std.mem.find(u8, buf.items, "\"parent_before\":{\"id\":{\"dev\":\"253:1\",\"ino\":7,\"btime\":\"1.000000002\",\"kind\":\"dir\"},\"atime\":\"3.000000004\",\"mtime\":\"5.000000006\",\"ctime\":\"7.000000008\"},\"before\":null") != null);
    try std.testing.expect(syncReason(.{ .seq = 1, .ts_sec = 0, .ts_nsec = 0, .step = 1, .pid = 7, .chain = &.{}, .op = .create, .path = "/e/n", .parent_before = pt }) == .none);
}

test "encode left" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(&buf, gpa, .{ .seq = 9, .ts_sec = 0, .ts_nsec = 0, .step = 0, .pid = 2, .chain = &.{}, .op = .left, .path = null, .left = .{ .rt_ns = 5, .bt_ns = 3, .boot = "b", .pids = &.{12}, .comms = &.{"sleep"}, .held = &.{"253:1 77"} } });
    try std.testing.expect(std.mem.find(u8, buf.items, "\"op\":\"left\",\"path\":null,\"rt_ns\":5,\"bt_ns\":3,\"boot\":\"b\",\"procs\":[{\"pid\":12,\"comm\":\"sleep\"}],\"held\":[\"253:1 77\"]") != null);
}

test "encode checkpoint and step" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(&buf, gpa, .{ .seq = 5, .ts_sec = 0, .ts_nsec = 0, .step = 3, .pid = 7, .chain = &.{ "bash", "hostgraph" }, .op = .checkpoint, .path = null, .n = 1, .label = "after mv" });
    try std.testing.expect(std.mem.find(u8, buf.items, "\"op\":\"checkpoint\",\"path\":null,\"n\":1,\"label\":\"after mv\",\"before\":null") != null);
    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{ .seq = 6, .ts_sec = 0, .ts_nsec = 0, .step = 4, .pid = 8, .chain = &.{}, .op = .step, .path = null });
    try std.testing.expect(std.mem.find(u8, buf.items, "\"op\":\"step\",\"path\":null,\"line\":null,\"before\"") != null);
}

fn writeTime(w: *json.W, k: []const u8, t: ?Time) json.W.Error!void {
    var b: [32]u8 = undefined;
    if (t) |x| try w.fieldStr(k, x.format(&b));
}

fn writeFsx(w: *json.W, k: []const u8, f: Fsx) json.W.Error!void {
    try w.key(k);
    try w.beginObject();
    try w.fieldInt("xflags", f.xflags);
    try w.fieldInt("projid", f.projid);
    try w.endObject();
}

fn writeSetTime(w: *json.W, k: []const u8, t: ?SetTime) json.W.Error!void {
    const x = t orelse return;
    var b: [32]u8 = undefined;
    switch (x) {
        .now => try w.fieldStr(k, "now"),
        .omit => try w.fieldStr(k, "omit"),
        .at => |v| try w.fieldStr(k, v.format(&b)),
    }
}

pub fn writeId(w: *json.W, k: []const u8, id: Id) json.W.Error!void {
    var b: [32]u8 = undefined;
    try w.key(k);
    try w.beginObject();
    try w.fieldStr("dev", std.fmt.bufPrint(&b, "{d}:{d}", .{ id.dev_major, id.dev_minor }) catch unreachable);
    try w.fieldInt("ino", id.ino);
    if (id.btime) |t| try w.fieldStr("btime", t.format(&b));
    if (id.gen) |g| try w.fieldInt("gen", g);
    try w.fieldStr("kind", @tagName(id.kind));
    try w.endObject();
}

fn writeParent(w: *json.W, k: []const u8, p: ParentTimes) json.W.Error!void {
    try w.key(k);
    try w.beginObject();
    try writeId(w, "id", p.id);
    try writeTime(w, "atime", p.atime);
    try writeTime(w, "mtime", p.mtime);
    try writeTime(w, "ctime", p.ctime);
    try w.endObject();
}

pub fn writeBefore(w: *json.W, b: Before) json.W.Error!void {
    try w.beginObject();
    try w.fieldStr("kind", @tagName(b.kind));
    try w.fieldInt("mode", b.mode);
    try w.fieldInt("uid", b.uid);
    try w.fieldInt("gid", b.gid);
    try w.fieldInt("size", b.size);
    try w.fieldInt("nlink", b.nlink);
    try w.fieldInt("ino", b.ino);
    if (b.sha256) |h| try w.fieldStr("sha256", &h);
    if (b.link) |l| try w.fieldStr("link", l);
    if (b.same_inode_as) |s| try w.fieldInt("same_inode_as", s);
    try writeTime(w, "atime", b.atime);
    try writeTime(w, "mtime", b.mtime);
    try writeTime(w, "ctime", b.ctime);
    if (b.xattrs) |xs| {
        try w.key("xattrs");
        try w.beginObject();
        const enc = std.base64.standard.Encoder;
        for (xs) |x| {
            try w.key(x.name);
            const out = w.gpa.alloc(u8, enc.calcSize(x.value.len)) catch return error.OutOfMemory;
            defer w.gpa.free(out);
            try w.str(enc.encode(out, x.value));
        }
        try w.endObject();
    }
    if (b.xattrs_unreadable.len > 0) {
        try w.key("xattrs_unreadable");
        try w.beginObject();
        for (b.xattrs_unreadable) |x| try w.fieldInt(x.name, x.errno);
        try w.endObject();
    }
    if (b.xattrs_error) |e| try w.fieldInt("xattrs_error", e);
    if (b.xattrs_sha256) |h| try w.fieldStr("xattrs_sha256", &h);
    if (b.flags) |f| try w.fieldInt("flags", f);
    if (b.fsx) |f| try writeFsx(w, "fsx", f);
    try w.endObject();
}

/// sha256 over a set of xattrs, independent of their order: for each xattr
/// sorted by name, the name, a NUL byte, the value length as 4 bytes
/// little-endian, and the value. Hex.
pub fn xattrsHash(gpa: std.mem.Allocator, xs: []const Xattr) ![64]u8 {
    const sorted = try gpa.dupe(Xattr, xs);
    defer gpa.free(sorted);
    std.mem.sort(Xattr, sorted, {}, struct {
        fn lt(_: void, a: Xattr, b: Xattr) bool {
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    }.lt);
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    for (sorted) |x| {
        h.update(x.name);
        h.update(&.{0});
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(x.value.len), .little);
        h.update(&len);
        h.update(x.value);
    }
    var d: [32]u8 = undefined;
    h.final(&d);
    return std.fmt.bytesToHex(d, .lower);
}

test "xattrsHash ignores order" {
    const gpa = std.testing.allocator;
    const a = try xattrsHash(gpa, &.{ .{ .name = "user.a", .value = "1" }, .{ .name = "user.b", .value = "" } });
    const b = try xattrsHash(gpa, &.{ .{ .name = "user.b", .value = "" }, .{ .name = "user.a", .value = "1" } });
    try std.testing.expectEqualStrings(&a, &b);
    const c = try xattrsHash(gpa, &.{});
    try std.testing.expect(!std.mem.eql(u8, &a, &c));
}

/// Append the event as one JSON line (with trailing newline) to buf.
pub fn encode(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, e: Event) json.W.Error!void {
    var w = json.W{ .buf = buf, .gpa = gpa };
    var tsbuf: [24]u8 = undefined;
    try w.beginObject();
    try w.fieldInt("v", SCHEMA_VERSION);
    try w.fieldInt("seq", e.seq);
    try w.fieldStr("ts", json.formatTs(&tsbuf, e.ts_sec, e.ts_nsec));
    try w.fieldInt("step", e.step);
    try w.fieldInt("pid", e.pid);
    if (e.ppid) |pp| try w.fieldInt("ppid", pp) else try w.fieldNull("ppid");
    try w.key("chain");
    try w.beginArray();
    for (e.chain) |c| try w.str(c);
    try w.endArray();
    try w.fieldStr("op", @tagName(e.op));
    try w.fieldOptStr("path", e.path);
    if (e.sys) |s| try w.fieldStr("sys", s);
    if (e.id_raw) |r| {
        try w.key("id");
        try w.rawValue(r);
    } else if (e.id) |id| try writeId(&w, "id", id) else if (e.op == .identity) try w.fieldNull("id");
    if (e.of) |o| try w.fieldInt("of", o);
    if (e.fd) |f| try w.fieldInt("fd", f);
    if (e.argv) |argv| {
        try w.key("argv");
        try w.beginArray();
        for (argv) |a| try w.str(a);
        try w.endArray();
        if (e.argv_truncated) try w.fieldBool("argv_truncated", true);
        if (e.argv_redacted) try w.fieldBool("argv_redacted", true);
    }
    if (e.flags) |f| try w.fieldInt("flags", f);
    if (e.to) |t| {
        try w.fieldStr("to", t);
        if (e.to_before) |b| {
            try w.key("to_before");
            try writeBefore(&w, b);
        } else if (e.to_prior) |p| {
            try w.fieldInt("to_prior", p);
        } else if (e.to_absent) {
            try w.fieldNull("to_before");
        }
        if (e.to_id) |id| try writeId(&w, "to_id", id);
        if (e.exchange) try w.fieldBool("exchange", true);
    }
    if (e.target) |t| try w.fieldStr("target", t);
    if (e.new_mode) |m| try w.fieldInt("new_mode", m);
    if (e.new_uid) |u| try w.fieldInt("new_uid", u);
    if (e.new_gid) |g| try w.fieldInt("new_gid", g);
    if (e.xattr) |x| {
        try w.fieldStr("xattr", x);
        if (e.xattr_remove) try w.fieldBool("xattr_remove", true);
        try w.fieldOptStr("xattr_before", e.xattr_before);
        if (e.xattr_before_state) |s| try w.fieldStr("xattr_before_state", s);
        if (e.xattr_new_sha256) |h| try w.fieldStr("xattr_new_sha256", &h);
        if (e.xattr_new_size) |n| try w.fieldInt("xattr_new_size", n);
    }
    try writeSetTime(&w, "new_atime", e.new_atime);
    try writeSetTime(&w, "new_mtime", e.new_mtime);
    if (e.flags_before) |f| try w.fieldInt("flags_before", f);
    if (e.flags_new) |f| try w.fieldInt("flags_new", f);
    if (e.fsx_before) |f| try writeFsx(&w, "fsx_before", f);
    if (e.fsx_new) |f| try writeFsx(&w, "fsx_new", f);
    if (e.op == .final) {
        try w.key("state");
        if (e.state) |s| try writeBefore(&w, s) else try w.null_();
    }
    if (e.node) |k| try w.fieldStr("node", @tagName(k));
    if (e.op == .checkpoint) {
        try w.fieldInt("n", e.n orelse 0);
        try w.fieldOptStr("label", e.label);
    }
    if (e.left) |l| {
        try w.fieldInt("rt_ns", l.rt_ns);
        try w.fieldInt("bt_ns", l.bt_ns);
        try w.fieldStr("boot", l.boot);
        try w.key("procs");
        try w.beginArray();
        for (l.pids, l.comms) |p, c| {
            try w.beginObject();
            try w.fieldInt("pid", p);
            try w.fieldStr("comm", c);
            try w.endObject();
        }
        try w.endArray();
        try w.key("held");
        try w.beginArray();
        for (l.held) |h| try w.str(h);
        try w.endArray();
        if (l.unstable) try w.fieldBool("unstable", true);
        if (l.snap_ns > 0) try w.fieldInt("snap_ns", l.snap_ns);
        if (l.snap_pids.len > 0) {
            try w.key("snap_pids");
            try w.beginArray();
            for (l.snap_pids) |p| try w.int(p);
            try w.endArray();
        }
    }
    if (e.op == .step) {
        try w.fieldOptStr("line", e.line);
        if (e.line_truncated) try w.fieldBool("line_truncated", true);
    }
    if (e.key) |x| try w.fieldStr("key", x);
    if (e.value_before) |x| try w.fieldStr("value_before", x);
    if (e.value) |x| try w.fieldStr("value", x);
    if (e.via) |x| try w.fieldStr("via", x);
    if (e.gen) |x| try w.fieldInt("gen", x);
    if (e.tables) |ts| {
        try w.key("tables");
        try w.beginArray();
        for (ts) |x| try w.str(x);
        try w.endArray();
    }
    if (e.objects) |ts| {
        try w.key("objects");
        try w.beginArray();
        for (ts) |x| try w.str(x);
        try w.endArray();
    }
    if (e.object) |x| try w.fieldStr("object", x);
    if (e.source) |x| try w.fieldStr("source", x);
    if (e.change) |x| try w.fieldStr("change", x);
    if (e.by) |x| try w.fieldStr("by", x);
    if (e.steps) |xs| {
        try w.key("steps");
        try w.beginArray();
        for (xs) |x| try w.int(x);
        try w.endArray();
    }
    if (e.outside) |xs| {
        try w.key("outside");
        try w.beginArray();
        for (xs) |x| try w.str(x);
        try w.endArray();
    }
    if (e.outside_pid) |x| try w.fieldInt("outside_pid", x);
    if (e.outside_name) |x| try w.fieldStr("outside_name", x);
    if (e.pid_from) |x| try w.fieldStr("pid_from", x);
    if (e.ioctl) |x| try w.fieldStr("ioctl", x);
    if (e.fstype) |x| try w.fieldStr("fstype", x);
    if (e.for_op) |o| try w.fieldStr("for", @tagName(o));
    if (e.reason) |r| try w.fieldStr("reason", r);
    if (e.record_only) |c| try w.fieldStr("record_only", c);
    if (e.parent_before) |p| try writeParent(&w, "parent_before", p);
    if (e.to_parent_before) |p| try writeParent(&w, "to_parent_before", p);
    if (e.prior) |p| try w.fieldInt("prior", p);
    if (e.rb_step) |x| try w.fieldInt("rb_step", x);
    if (e.rb_of) |x| try w.fieldInt("rb_of", x);
    if (e.rb_obj) |x| try w.fieldInt("rb_obj", x);
    if (e.attributed) |x| try w.fieldBool("attributed", x);
    if (e.found) |x| try w.fieldStr("found", x);
    if (e.under) |x| try w.fieldStr("under", x);
    try w.key("before");
    if (e.before_raw) |r| try w.rawValue(r) else if (e.before) |b| try writeBefore(&w, b) else try w.null_();
    try w.fieldNull("after");
    try w.endObject();
    try buf.append(gpa, '\n');
}

test "encode write event" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var h: [64]u8 = @splat('a');
    h[0] = 'b';
    try encode(&buf, gpa, .{
        .seq = 41,
        .ts_sec = 1796755212,
        .ts_nsec = 345_000_000,
        .step = 7,
        .pid = 2231,
        .ppid = 2230,
        .chain = &.{ "claude", "bash", "sed" },
        .op = .write,
        .path = "/etc/nginx/sites-enabled/default",
        .sys = "openat",
        .flags = 0o1101,
        .before = .{ .kind = .file, .mode = 420, .uid = 0, .gid = 0, .size = 3, .nlink = 1, .ino = 9, .sha256 = h },
    });
    try std.testing.expectEqualStrings(
        "{\"v\":1,\"seq\":41,\"ts\":\"2026-12-08T18:40:12.345Z\",\"step\":7,\"pid\":2231,\"ppid\":2230," ++
            "\"chain\":[\"claude\",\"bash\",\"sed\"],\"op\":\"write\",\"path\":\"/etc/nginx/sites-enabled/default\"," ++
            "\"sys\":\"openat\",\"flags\":577,\"before\":{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":3," ++
            "\"nlink\":1,\"ino\":9,\"sha256\":\"b" ++ @as([63]u8, @splat('a')) ++ "\"},\"after\":null}\n",
        buf.items,
    );
}

test "encode rename with absent destination" {
    const gpa = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try encode(&buf, gpa, .{ .seq = 1, .ts_sec = 0, .ts_nsec = 0, .step = 0, .pid = 1, .chain = &.{}, .op = .rename, .path = "/a", .to = "/b", .to_absent = true, .prior = 0 });
    try std.testing.expect(std.mem.find(u8, buf.items, "\"to\":\"/b\",\"to_before\":null,\"prior\":0,\"before\":null,\"after\":null}") != null);
}

test "encode identity, metadata, utimes, setattr and final" {
    const gpa = std.testing.allocator;
    const t = std.testing;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const id = Id{ .dev_major = 259, .dev_minor = 1, .ino = 42, .btime = .{ .sec = 1796755212, .nsec = 5 }, .kind = .file };
    // utimes on an object with identity; the first touch carries full metadata.
    try encode(&buf, gpa, .{
        .seq = 3, .ts_sec = 0, .ts_nsec = 0, .step = 1, .pid = 9, .chain = &.{}, .op = .utimes, .path = "/etc/a",
        .sys = "utimensat", .id = id, .new_atime = .now, .new_mtime = .{ .at = .{ .sec = 10, .nsec = 0 } },
        .before = .{
            .kind = .file, .mode = 0o600, .uid = 0, .gid = 0, .size = 0, .nlink = 1, .ino = 42,
            .atime = .{ .sec = 1, .nsec = 2 }, .mtime = .{ .sec = 3, .nsec = 4 }, .ctime = .{ .sec = 5, .nsec = 6 },
            .xattrs = &.{.{ .name = "security.capability", .value = "\x01\x02" }},
            .xattrs_unreadable = &.{.{ .name = "trusted.x", .errno = 1 }},
            .flags = 0x10, .fsx = .{ .xflags = 0x8, .projid = 7 },
        },
    });
    try t.expect(std.mem.find(u8, buf.items, "\"sys\":\"utimensat\",\"id\":{\"dev\":\"259:1\",\"ino\":42,\"btime\":\"1796755212.000000005\",\"kind\":\"file\"}") != null);
    try t.expect(std.mem.find(u8, buf.items, "\"new_atime\":\"now\",\"new_mtime\":\"10.000000000\"") != null);
    try t.expect(std.mem.find(u8, buf.items, "\"atime\":\"1.000000002\",\"mtime\":\"3.000000004\",\"ctime\":\"5.000000006\"") != null);
    try t.expect(std.mem.find(u8, buf.items, "\"xattrs\":{\"security.capability\":\"AQI=\"},\"xattrs_unreadable\":{\"trusted.x\":1}") != null);
    try t.expect(std.mem.find(u8, buf.items, "\"flags\":16,\"fsx\":{\"xflags\":8,\"projid\":7}}") != null);

    // setattr (chattr): old and new flags, inode generation instead of btime.
    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{
        .seq = 4, .ts_sec = 0, .ts_nsec = 0, .step = 1, .pid = 9, .chain = &.{}, .op = .setattr, .path = "/etc/a",
        .sys = "ioctl", .id = .{ .dev_major = 8, .dev_minor = 1, .ino = 42, .gen = 77, .kind = .file },
        .flags_before = 0, .flags_new = 0x10, .fsx_before = .{ .xflags = 0, .projid = 0 }, .fsx_new = .{ .xflags = 8, .projid = 0 }, .prior = 3,
    });
    try t.expect(std.mem.find(u8, buf.items, "\"id\":{\"dev\":\"8:1\",\"ino\":42,\"gen\":77,\"kind\":\"file\"}") != null);
    try t.expect(std.mem.find(u8, buf.items, "\"flags_before\":0,\"flags_new\":16,\"fsx_before\":{\"xflags\":0,\"projid\":0},\"fsx_new\":{\"xflags\":8,\"projid\":0},\"prior\":3") != null);

    // identity: learned after a create, points at the create's seq.
    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{ .seq = 5, .ts_sec = 0, .ts_nsec = 0, .step = 1, .pid = 9, .chain = &.{}, .op = .identity, .path = "/etc/new", .id = id, .of = 2 });
    try t.expect(std.mem.find(u8, buf.items, "\"op\":\"identity\",\"path\":\"/etc/new\",\"id\":{") != null);
    try t.expect(std.mem.find(u8, buf.items, "\"of\":2,\"before\":null") != null);

    // final: the state at session end, or null when nothing is there.
    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{ .seq = 6, .ts_sec = 0, .ts_nsec = 0, .step = 0, .pid = 1, .chain = &.{}, .op = .final, .path = "/etc/gone" });
    try t.expect(std.mem.find(u8, buf.items, "\"op\":\"final\",\"path\":\"/etc/gone\",\"state\":null,\"before\":null") != null);
    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{ .seq = 7, .ts_sec = 0, .ts_nsec = 0, .step = 0, .pid = 1, .chain = &.{}, .op = .final, .path = "/etc/a", .id = id, .state = .{ .kind = .file, .mode = 0o644, .uid = 0, .gid = 0, .size = 0, .nlink = 1, .ino = 42, .xattrs_sha256 = @splat('c') } });
    try t.expect(std.mem.find(u8, buf.items, "\"state\":{\"kind\":\"file\",\"mode\":420") != null);
    try t.expect(std.mem.find(u8, buf.items, "\"xattrs_sha256\":\"cccc") != null);

    // held: a file open for writing at a checkpoint, with its fd.
    buf.clearRetainingCapacity();
    try encode(&buf, gpa, .{ .seq = 8, .ts_sec = 0, .ts_nsec = 0, .step = 2, .pid = 9, .chain = &.{}, .op = .held, .path = "/var/lib/x/db", .id = id, .fd = 4 });
    try t.expect(std.mem.find(u8, buf.items, "\"op\":\"held\",\"path\":\"/var/lib/x/db\",\"id\":{") != null);
    try t.expect(std.mem.find(u8, buf.items, "\"fd\":4,\"before\":null") != null);
}
