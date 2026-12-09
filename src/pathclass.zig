//! Path classes: what a changed path is, how `show` presents it, and what
//! rollback (phase 2) does with it. One table, used by `show` now and by
//! capture and rollback later. Documented in docs/path-classes.md; change
//! both together.
//!
//! First matching rule wins, in the order of `rules`. Paths are canonical
//! absolute paths as in the event log.

const std = @import("std");

pub const Class = enum {
    system,
    dpkg_db,
    log,
    runtime,
    shell_history,
    cache,
    app_data,

    pub fn name(c: Class) []const u8 {
        return switch (c) {
            .system => "system",
            .dpkg_db => "dpkg-db",
            .log => "log",
            .runtime => "runtime",
            .shell_history => "shell-history",
            .cache => "cache",
            .app_data => "app-data",
        };
    }
};

pub const Show = enum {
    /// one line per path
    shown,
    /// one line per class within a step (or the flat list)
    collapsed,
    /// not shown unless --all; counted in a footer
    hidden,
    /// one line per path, with a marker that it is never restored
    marked,
};

pub const Restore = enum {
    yes,
    /// restored together with the packages that own it (phase 2)
    with_packages,
    never,
};

pub const Policy = struct {
    show: Show,
    restore: Restore,
    /// Whether capture saves the original (phase 2 stops copying caches;
    /// phase 1 copies everything).
    copy_original: bool,
    /// Short phrase for `show` (headings, markers).
    note: []const u8,
};

pub fn policy(c: Class) Policy {
    return switch (c) {
        .system => .{ .show = .shown, .restore = .yes, .copy_original = true, .note = "restored" },
        .dpkg_db => .{ .show = .collapsed, .restore = .with_packages, .copy_original = true, .note = "restored with its packages" },
        .log => .{ .show = .collapsed, .restore = .never, .copy_original = true, .note = "never restored" },
        .runtime => .{ .show = .hidden, .restore = .never, .copy_original = true, .note = "never restored" },
        .shell_history => .{ .show = .hidden, .restore = .never, .copy_original = true, .note = "never restored" },
        .cache => .{ .show = .hidden, .restore = .never, .copy_original = false, .note = "never restored, not copied from phase 2" },
        .app_data => .{ .show = .marked, .restore = .never, .copy_original = true, .note = "application data, never restored" },
    };
}

pub const Match = union(enum) {
    /// the path itself or anything below it
    tree: []const u8,
    /// final component, exactly
    basename: []const u8,
    /// final component ends with this
    suffix: []const u8,
    /// relative to a home directory (/root/<rel>, /home/<user>/<rel>):
    /// the path itself or anything below it
    home: []const u8,
};

pub const Rule = struct { class: Class, match: Match };

/// Invariant 6: application data. Changes there are recorded, never restored.
pub const app_data_dirs = [_][]const u8{
    "/var/lib/postgresql", "/var/lib/mysql",      "/var/lib/mongodb",
    "/var/lib/redis",      "/var/lib/docker",     "/var/lib/containerd",
    "/var/lib/elasticsearch", "/var/lib/opensearch", "/var/lib/influxdb",
    "/var/lib/rabbitmq",   "/var/lib/etcd",       "/var/lib/clickhouse",
    "/var/lib/cassandra",  "/var/lib/couchdb",    "/var/lib/prometheus",
    "/var/lib/grafana",    "/var/lib/libvirt/images", "/var/mail",
};

pub const rules = blk: {
    var r: []const Rule = &.{};
    for (app_data_dirs) |d| r = r ++ [_]Rule{.{ .class = .app_data, .match = .{ .tree = d } }};
    r = r ++ [_]Rule{
        // Lock files anywhere (dpkg's lock-frontend, triggers/Lock, *.lock).
        .{ .class = .runtime, .match = .{ .basename = "lock" } },
        .{ .class = .runtime, .match = .{ .basename = "Lock" } },
        .{ .class = .runtime, .match = .{ .basename = "lock-frontend" } },
        .{ .class = .runtime, .match = .{ .suffix = ".lock" } },
        .{ .class = .runtime, .match = .{ .suffix = ".lck" } },
        .{ .class = .runtime, .match = .{ .tree = "/run" } },
        .{ .class = .runtime, .match = .{ .tree = "/var/run" } },
        .{ .class = .runtime, .match = .{ .tree = "/var/lock" } },
        .{ .class = .runtime, .match = .{ .tree = "/dev/shm" } },
        .{ .class = .cache, .match = .{ .tree = "/var/cache" } },
        .{ .class = .cache, .match = .{ .tree = "/var/lib/apt/lists" } },
        .{ .class = .cache, .match = .{ .basename = "pkgcache.bin" } },
        .{ .class = .cache, .match = .{ .basename = "srcpkgcache.bin" } },
        .{ .class = .cache, .match = .{ .home = ".cache" } },
        .{ .class = .log, .match = .{ .tree = "/var/log" } },
        .{ .class = .dpkg_db, .match = .{ .tree = "/var/lib/dpkg" } },
    };
    for ([_][]const u8{
        ".bash_history",     ".lesshst",           ".viminfo",
        ".python_history",   ".mysql_history",     ".psql_history",
        ".sqlite_history",   ".zsh_history",       ".node_repl_history",
        ".rediscli_history", ".wget-hsts",         ".local/share/fish/fish_history",
    }) |h| r = r ++ [_]Rule{.{ .class = .shell_history, .match = .{ .home = h } }};
    break :blk r;
};

fn under(p: []const u8, dir: []const u8) bool {
    return std.mem.eql(u8, p, dir) or (std.mem.startsWith(u8, p, dir) and p.len > dir.len and p[dir.len] == '/');
}

/// The part after a home directory (/root/ or /home/<user>/), if any.
fn homeRel(p: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, p, "/root/")) return p["/root/".len..];
    if (std.mem.startsWith(u8, p, "/home/")) {
        const rest = p["/home/".len..];
        const i = std.mem.findScalar(u8, rest, '/') orelse return null;
        if (i == 0) return null;
        return rest[i + 1 ..];
    }
    return null;
}

pub fn matches(m: Match, p: []const u8) bool {
    const base = if (std.mem.findScalarLast(u8, p, '/')) |i| p[i + 1 ..] else p;
    return switch (m) {
        .tree => |d| under(p, d),
        .basename => |b| std.mem.eql(u8, base, b),
        .suffix => |s| base.len > s.len and std.mem.endsWith(u8, base, s),
        .home => |rel| if (homeRel(p)) |r| under(r, rel) else false,
    };
}

pub fn classify(p: []const u8) Class {
    for (rules) |r| if (matches(r.match, p)) return r.class;
    return .system;
}

test classify {
    const t = std.testing;
    try t.expectEqual(Class.system, classify("/etc/nginx/nginx.conf"));
    try t.expectEqual(Class.system, classify("/usr/share/x/one.txt"));
    try t.expectEqual(Class.dpkg_db, classify("/var/lib/dpkg/status"));
    try t.expectEqual(Class.dpkg_db, classify("/var/lib/dpkg/info/x.list"));
    try t.expectEqual(Class.runtime, classify("/var/lib/dpkg/lock-frontend"));
    try t.expectEqual(Class.runtime, classify("/var/lib/dpkg/triggers/Lock"));
    try t.expectEqual(Class.runtime, classify("/run/needrestart/unpacked"));
    try t.expectEqual(Class.runtime, classify("/var/run/x.pid"));
    try t.expectEqual(Class.log, classify("/var/log/dpkg.log"));
    try t.expectEqual(Class.log, classify("/var/log"));
    try t.expectEqual(Class.system, classify("/var/logs/x")); // not under /var/log
    try t.expectEqual(Class.cache, classify("/var/cache/apt/pkgcache.bin"));
    try t.expectEqual(Class.cache, classify("/var/lib/apt/lists/x_Packages"));
    try t.expectEqual(Class.cache, classify("/home/alice/.cache/pip/x"));
    try t.expectEqual(Class.shell_history, classify("/root/.bash_history"));
    try t.expectEqual(Class.shell_history, classify("/home/alice/.viminfo"));
    try t.expectEqual(Class.system, classify("/home/.bash_history"));
    try t.expectEqual(Class.system, classify("/root/.bashrc"));
    try t.expectEqual(Class.app_data, classify("/var/lib/postgresql/16/main/base/1"));
    try t.expectEqual(Class.app_data, classify("/var/lib/mysql/ibdata1.lock")); // app data first
    try t.expectEqual(Class.system, classify("/var/lib/postgresql-common/x"));
}
