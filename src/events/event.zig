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
};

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

    before: ?Before = null,
};

/// Under the group policy: must this event be durable before its syscall
/// continues? Yes if it records an original state that exists (its blob was
/// just saved, or its metadata/link target is only in this event), and for
/// every op that moves or removes a name or changes an xattr: if such an
/// event were lost, a rollback could not put an original back where it was.
/// Everything else (exec, new names, changes to already-captured paths) can
/// only leave new files behind if lost, and is group-committed.
pub fn mustSync(ev: Event) bool {
    return syncReason(ev) != .none;
}

/// Why `mustSync` says yes (meta.json stats count synced events by it).
/// `checkpoint` is synced so that a reported checkpoint is durable.
pub const SyncReason = enum { none, original, unlink, rmdir, rename, setxattr, uncaptured, checkpoint };

pub fn syncReason(ev: Event) SyncReason {
    switch (ev.op) {
        .uncaptured => return .uncaptured,
        .checkpoint => return .checkpoint,
        else => {},
    }
    if (ev.before != null or ev.to_before != null) return .original;
    return switch (ev.op) {
        .unlink => .unlink,
        .rmdir => .rmdir,
        .rename => .rename,
        .setxattr => .setxattr,
        else => .none,
    };
}

test "mustSync" {
    const t = std.testing;
    const b = Before{ .kind = .file, .mode = 0o644, .uid = 0, .gid = 0, .size = 1, .nlink = 1, .ino = 1 };
    const base = Event{ .seq = 0, .ts_sec = 0, .ts_nsec = 0, .step = 0, .pid = 1, .chain = &.{}, .op = .write, .path = "/a" };
    var e = base;
    try t.expect(!mustSync(e)); // write to an already-captured path (prior)
    e.before = b;
    try t.expect(mustSync(e)); // first touch of an existing file
    e = base;
    e.op = .create;
    try t.expect(!mustSync(e)); // new file: before null
    e.op = .exec;
    try t.expect(!mustSync(e));
    e.op = .unlink;
    try t.expect(mustSync(e)); // even with prior
    e.op = .rename;
    e.to = "/b";
    e.to_absent = true;
    try t.expect(mustSync(e));
    e = base;
    e.op = .link;
    try t.expect(!mustSync(e));
    e.op = .checkpoint;
    try t.expect(mustSync(e));
    e.op = .step;
    try t.expect(!mustSync(e));
    e.op = .step_end;
    try t.expect(!mustSync(e));
    // Reasons: the op of a removal wins only without an original.
    e = base;
    e.op = .unlink;
    try t.expectEqual(SyncReason.unlink, syncReason(e));
    e.before = b;
    try t.expectEqual(SyncReason.original, syncReason(e));
    e.op = .uncaptured;
    try t.expectEqual(SyncReason.uncaptured, syncReason(e));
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

fn writeBefore(w: *json.W, b: Before) json.W.Error!void {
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
    try w.endObject();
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
    }
    if (e.node) |k| try w.fieldStr("node", @tagName(k));
    if (e.op == .checkpoint) {
        try w.fieldInt("n", e.n orelse 0);
        try w.fieldOptStr("label", e.label);
    }
    if (e.op == .step) {
        try w.fieldOptStr("line", e.line);
        if (e.line_truncated) try w.fieldBool("line_truncated", true);
    }
    if (e.for_op) |o| try w.fieldStr("for", @tagName(o));
    if (e.reason) |r| try w.fieldStr("reason", r);
    if (e.prior) |p| try w.fieldInt("prior", p);
    try w.key("before");
    if (e.before) |b| try writeBefore(&w, b) else try w.null_();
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
