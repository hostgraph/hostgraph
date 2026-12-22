//! Kernel parameters under /proc/sys (phase 2 step 12, docs/rollback.md ->
//! Sysctl): keys and paths, value comparison, and the snapshot a session
//! takes at start, end and each checkpoint, for changes made outside its
//! tree (PID 1 running systemd-sysctl for a `systemctl` of the session,
//! D6).
//!
//! A snapshot (`sysctl-before.txt`, `sysctl-after.txt`, `sysctl-cp-N.txt`
//! in the transaction directory) is plain text, one key per line, sorted:
//!
//!     hostgraph sysctl snapshot 1
//!     PATH<TAB>VALUE
//!
//! PATH is relative to /proc/sys (`net/ipv4/ip_forward`); VALUE is the
//! text the kernel gives without its final newline, with `\` as `\\`,
//! newline as `\n` and tab as `\t`. Volatile keys (counters, random
//! values) and unreadable ones (write-only keys such as `vm.drop_caches`)
//! are left out, so are values over 4 KiB and `fs/binfmt_misc` (another
//! filesystem).
const std = @import("std");
const sys = @import("../linux/sys.zig");

pub const header = "hostgraph sysctl snapshot 1";
pub const root = "/proc/sys";
/// Values longer than this are not captured or snapshotted.
pub const max_value = 4096;

/// Keys that change on an idle host (dotted; a trailing `.` is a prefix).
/// Keep in step with the sysctl lines of test/e2e/fingerprint.ignore.
pub const volatile_keys = [_][]const u8{
    "fs.dentry-state",           "fs.inode-nr",       "fs.inode-state", "fs.file-nr", "fs.quota.", "fs.aio-nr",
    "kernel.ns_last_pid",        "kernel.pty.nr",     "net.netfilter.nf_conntrack_count",
    "kernel.random.uuid",        "kernel.random.entropy_avail",
};

pub fn isVolatile(key: []const u8) bool {
    for (volatile_keys) |v| {
        if (std.mem.endsWith(u8, v, ".")) {
            if (std.mem.startsWith(u8, key, v)) return true;
        } else if (std.mem.eql(u8, key, v)) return true;
    }
    return false;
}

/// `net/ipv4/conf/eth0.100/forwarding` -> `net.ipv4.conf.eth0/100.forwarding`
/// (sysctl(8)'s notation: a dot inside a component is shown as `/`).
pub fn keyOf(a: std.mem.Allocator, rel: []const u8) ![]const u8 {
    const out = try a.dupe(u8, rel);
    for (out) |*c| c.* = switch (c.*) {
        '/' => '.',
        '.' => '/',
        else => c.*,
    };
    return out;
}

/// The path relative to /proc/sys of an absolute path beneath it, or null.
pub fn relOf(path: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, root ++ "/")) return null;
    const rel = path[root.len + 1 ..];
    return if (rel.len == 0) null else rel;
}

/// The value as the kernel gives it, without one final newline.
pub fn trimValue(v: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, v, "\n")) v[0 .. v.len - 1] else v;
}

/// Two values are the same setting: equal after collapsing whitespace
/// (the kernel prints `4096\t131072\t6291456`, `sysctl -w` takes spaces).
pub fn same(x: []const u8, y: []const u8) bool {
    var ix = std.mem.tokenizeAny(u8, x, " \t\n");
    var iy = std.mem.tokenizeAny(u8, y, " \t\n");
    while (true) {
        const a = ix.next();
        const b = iy.next();
        if (a == null or b == null) return a == null and b == null;
        if (!std.mem.eql(u8, a.?, b.?)) return false;
    }
}

pub const Entry = struct { rel: []const u8, value: []const u8 };

pub const Snapshot = struct {
    entries: []const Entry = &.{},

    /// The value of `rel`, or null (not in the snapshot).
    pub fn get(s: Snapshot, rel: []const u8) ?[]const u8 {
        var lo: usize = 0;
        var hi: usize = s.entries.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            switch (std.mem.order(u8, s.entries[mid].rel, rel)) {
                .eq => return s.entries[mid].value,
                .lt => lo = mid + 1,
                .gt => hi = mid,
            }
        }
        return null;
    }
};

pub fn write(a: std.mem.Allocator, s: Snapshot) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, header ++ "\n");
    for (s.entries) |e| {
        try out.appendSlice(a, e.rel);
        try out.append(a, '\t');
        for (e.value) |c| switch (c) {
            '\\' => try out.appendSlice(a, "\\\\"),
            '\n' => try out.appendSlice(a, "\\n"),
            '\t' => try out.appendSlice(a, "\\t"),
            else => try out.append(a, c),
        };
        try out.append(a, '\n');
    }
    return out.items;
}

pub fn parse(a: std.mem.Allocator, text: []const u8) !Snapshot {
    var it = std.mem.splitScalar(u8, text, '\n');
    const first = it.next() orelse return error.BadSnapshot;
    if (!std.mem.eql(u8, first, header)) return error.BadSnapshot;
    var out: std.ArrayList(Entry) = .empty;
    while (it.next()) |line| {
        if (line.len == 0) continue;
        const tab = std.mem.findScalar(u8, line, '\t') orelse return error.BadSnapshot;
        var v: std.ArrayList(u8) = .empty;
        var k: usize = tab + 1;
        while (k < line.len) : (k += 1) {
            if (line[k] == '\\' and k + 1 < line.len) {
                k += 1;
                try v.append(a, switch (line[k]) {
                    'n' => '\n',
                    't' => '\t',
                    else => line[k],
                });
            } else try v.append(a, line[k]);
        }
        try out.append(a, .{ .rel = line[0..tab], .value = v.items });
    }
    sortEntries(out.items);
    return .{ .entries = out.items };
}

fn sortEntries(es: []Entry) void {
    std.mem.sort(Entry, es, {}, struct {
        fn lt(_: void, x: Entry, y: Entry) bool {
            return std.mem.lessThan(u8, x.rel, y.rel);
        }
    }.lt);
}

/// Read every key under /proc/sys (the supervisor's namespaces).
pub fn take(a: std.mem.Allocator) !Snapshot {
    var out: std.ArrayList(Entry) = .empty;
    const fd = try sys.open(root, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC, 0);
    defer sys.close(fd);
    var rel: std.ArrayList(u8) = .empty;
    const vbuf = try a.alloc(u8, max_value + 1);
    try walk(a, fd, &rel, vbuf, &out);
    sortEntries(out.items);
    return .{ .entries = out.items };
}

fn walk(a: std.mem.Allocator, dfd: sys.fd_t, rel: *std.ArrayList(u8), vbuf: []u8, out: *std.ArrayList(Entry)) !void {
    var dbuf: [16 << 10]u8 = undefined;
    var di = sys.DirIter{ .buf = &dbuf, .fd = dfd };
    const DT_DIR = 4;
    const DT_REG = 8;
    while (di.next() catch null) |e| {
        const base = rel.items.len;
        defer rel.shrinkRetainingCapacity(base);
        if (base > 0) try rel.append(a, '/');
        try rel.appendSlice(a, e.name);
        const nz = try a.dupeSentinel(u8, e.name, 0);
        if (e.kind == DT_DIR) {
            if (std.mem.eql(u8, rel.items, "fs/binfmt_misc")) continue;
            const sub = sys.openat(dfd, nz, sys.O_RDONLY | sys.O_DIRECTORY | sys.O_CLOEXEC | sys.O_NOFOLLOW, 0) catch continue;
            defer sys.close(sub);
            try walk(a, sub, rel, vbuf, out);
            continue;
        }
        if (e.kind != DT_REG) continue;
        if (std.mem.findAny(u8, rel.items, "\t\n\\") != null) continue;
        const key = try keyOf(a, rel.items);
        if (isVolatile(key)) continue;
        const v = readValue(dfd, nz, vbuf) orelse continue;
        try out.append(a, .{ .rel = try a.dupe(u8, rel.items), .value = try a.dupe(u8, v) });
    }
}

/// The value of `name` in directory `dfd`, or null: unreadable
/// (write-only), or longer than max_value.
pub fn readValue(dfd: sys.fd_t, name: [*:0]const u8, buf: []u8) ?[]const u8 {
    return switch (read(dfd, name, buf)) {
        .value => |v| v,
        else => null,
    };
}

/// The namespace whose copy of key `rel` a process reads and writes
/// (namespaces(7), proc_sys(5)), or null for a key of the whole host.
/// Net keys count as per network namespace even where a kernel keeps one
/// global (conservative: such a write is reported, not restored).
pub fn namespaceOf(rel: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, rel, "net/")) return "net";
    if (std.mem.eql(u8, rel, "kernel/hostname") or std.mem.eql(u8, rel, "kernel/domainname")) return "uts";
    if (std.mem.startsWith(u8, rel, "fs/mqueue/")) return "ipc";
    for ([_][]const u8{ "kernel/shm", "kernel/msg", "kernel/sem" }) |p|
        if (std.mem.startsWith(u8, rel, p)) return "ipc";
    if (std.mem.startsWith(u8, rel, "user/")) return "user";
    if (std.mem.eql(u8, rel, "kernel/ns_last_pid")) return "pid";
    return null;
}

test "namespaceOf" {
    try t.expectEqualStrings("net", namespaceOf("net/ipv4/ip_forward").?);
    try t.expectEqualStrings("uts", namespaceOf("kernel/hostname").?);
    try t.expectEqualStrings("ipc", namespaceOf("kernel/shmmax").?);
    try t.expectEqualStrings("ipc", namespaceOf("kernel/sem").?);
    try t.expectEqualStrings("ipc", namespaceOf("fs/mqueue/msg_max").?);
    try t.expectEqualStrings("user", namespaceOf("user/max_user_namespaces").?);
    try t.expectEqualStrings("pid", namespaceOf("kernel/ns_last_pid").?);
    try t.expect(namespaceOf("vm/swappiness") == null);
    try t.expect(namespaceOf("kernel/printk") == null);
}

pub const Read = union(enum) { value: []const u8, unreadable, too_long };

pub fn read(dfd: sys.fd_t, name: [*:0]const u8, buf: []u8) Read {
    const fd = sys.openat(dfd, name, sys.O_RDONLY | sys.O_CLOEXEC | sys.O_NONBLOCK, 0) catch return .unreadable;
    defer sys.close(fd);
    var n: usize = 0;
    while (n < buf.len) {
        const r = sys.read(fd, buf[n..]) catch return .unreadable;
        if (r == 0) break;
        n += r;
    }
    if (n > max_value) return .too_long;
    return .{ .value = trimValue(buf[0..n]) };
}

/// The live value of /proc/sys/`rel`, or null (see readValue).
pub fn readRel(a: std.mem.Allocator, rel: []const u8) ?[]const u8 {
    const p = std.fmt.allocPrintSentinel(a, root ++ "/{s}", .{rel}, 0) catch return null;
    const buf = a.alloc(u8, max_value + 1) catch return null;
    const v = readValue(sys.AT_FDCWD, p, buf) orelse return null;
    return a.dupe(u8, v) catch null;
}

/// Take a snapshot and save it as `name` in the transaction directory,
/// synced. Returns null, or why there is none.
pub fn save(gpa: std.mem.Allocator, dirfd: sys.fd_t, name: [*:0]const u8) ?[]const u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const s = take(a) catch return "cannot read /proc/sys";
    const text = write(a, s) catch return "out of memory";
    // Through a temp name: a supervisor killed while it writes (an
    // unattended rollback's bound, B) or a crash never leaves half a
    // snapshot under its name (the end state rollback trusts).
    const tmp = std.fmt.allocPrintSentinel(a, ".{s}.{d}.tmp", .{ std.mem.span(name), sys.getpid() }, 0) catch return "out of memory";
    {
        const fd = sys.openat(dirfd, tmp, sys.O_WRONLY | sys.O_CREAT | sys.O_TRUNC | sys.O_CLOEXEC, 0o600) catch return "cannot write the snapshot";
        defer sys.close(fd);
        sys.writeAll(fd, text) catch return "cannot write the snapshot";
        sys.fsync(fd) catch return "cannot sync the snapshot";
    }
    sys.renameat(dirfd, tmp, dirfd, name) catch return "cannot write the snapshot";
    sys.fsync(dirfd) catch return "cannot sync the snapshot";
    return null;
}

const t = std.testing;

test "keys and paths" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("net.ipv4.conf.eth0/100.forwarding", try keyOf(a, "net/ipv4/conf/eth0.100/forwarding"));
    try t.expectEqualStrings("vm/swappiness", relOf("/proc/sys/vm/swappiness").?);
    try t.expect(relOf("/proc/sysrq-trigger") == null);
    try t.expect(relOf("/proc/sys/") == null);
    try t.expect(isVolatile("fs.quota.lookups"));
    try t.expect(isVolatile("kernel.random.uuid"));
    try t.expect(!isVolatile("kernel.random.boot_id_x"));
}

test "same value" {
    try t.expect(same("4096\t131072\t6291456", "4096 131072 6291456"));
    try t.expect(same("4096  131072", "4096 131072"));
    try t.expect(same("1", "1"));
    try t.expect(!same("1", "10"));
    try t.expect(!same("4096 131072", "4096131072"));
    try t.expect(!same("a b", "ab"));
    try t.expect(same("|/usr/share/apport %p", "|/usr/share/apport %p"));
    try t.expect(same("", ""));
    try t.expect(!same("", "0"));
}

test "snapshot round trip" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var es = [_]Entry{
        .{ .rel = "vm/swappiness", .value = "60" },
        .{ .rel = "net/ipv4/tcp_rmem", .value = "4096\t131072\t6291456" },
        .{ .rel = "kernel/core_pattern", .value = "|/x \\ y\nz" },
    };
    sortEntries(&es);
    const text = try write(a, .{ .entries = &es });
    try t.expect(std.mem.indexOf(u8, text, "net/ipv4/tcp_rmem\t4096\\t131072\\t6291456\n") != null);
    const s = try parse(a, text);
    try t.expectEqual(@as(usize, 3), s.entries.len);
    try t.expectEqualStrings("|/x \\ y\nz", s.get("kernel/core_pattern").?);
    try t.expectEqualStrings("60", s.get("vm/swappiness").?);
    try t.expect(s.get("vm/nope") == null);
}
