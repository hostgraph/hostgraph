//! Path classes: what a changed path is, how `show` presents it, what
//! rollback does with it, and whether capture copies its original. One
//! table, used by capture, `show` and rollback. Documented in
//! docs/path-classes.md; change both together.
//!
//! First matching rule wins, in the order of `rules`. Paths are canonical
//! absolute paths as in the event log.

const std = @import("std");

pub const Class = enum {
    system,
    dpkg_db,
    log,
    runtime,
    /// Configuration in /run (`systemctl --runtime`, generated units):
    /// restored only while the host has not rebooted since the session.
    run_config,
    shell_history,
    cache,
    app_data,
    /// Hostgraph's own fixed directory, `/var/lib/hostgraph` (spike 1d,
    /// invariant 10): guarded at capture, never restored, record-only,
    /// whatever `--state-dir` is.
    hostgraph,

    pub fn name(c: Class) []const u8 {
        return switch (c) {
            .system => "system",
            .dpkg_db => "dpkg-db",
            .log => "log",
            .runtime => "runtime",
            .run_config => "run-config",
            .shell_history => "shell-history",
            .cache => "cache",
            .app_data => "app-data",
            .hostgraph => "hostgraph",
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
    /// restored while the boot is the session's (`boot_id`); after a
    /// reboot the boot rebuilt it
    same_boot,
    never,
};

pub const Policy = struct {
    show: Show,
    restore: Restore,
    /// Short phrase for `show` (headings, markers).
    note: []const u8,
};

pub fn policy(c: Class) Policy {
    return switch (c) {
        .system => .{ .show = .shown, .restore = .yes, .note = "restored" },
        .dpkg_db => .{ .show = .collapsed, .restore = .with_packages, .note = "restored with its packages" },
        .log => .{ .show = .collapsed, .restore = .never, .note = "never restored" },
        .runtime => .{ .show = .hidden, .restore = .never, .note = "never restored" },
        .run_config => .{ .show = .shown, .restore = .same_boot, .note = "restored within the same boot" },
        .shell_history => .{ .show = .hidden, .restore = .never, .note = "never restored" },
        .cache => .{ .show = .hidden, .restore = .never, .note = "never restored" },
        .app_data => .{ .show = .marked, .restore = .never, .note = "application data, never restored" },
        .hostgraph => .{ .show = .marked, .restore = .never, .note = "Hostgraph's own state, never restored" },
    };
}

/// Record-only classes (phase 2 step 9): never restored, so capture records
/// their events (metadata, identity) without copying content.
pub fn recordOnly(c: Class) bool {
    return policy(c).restore == .never;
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

/// Package state that lives outside /var/lib/dpkg (D5): restored with the
/// packages, never treated as cache.
pub const package_state = [_][]const u8{
    "/var/cache/debconf", // the debconf database (config.dat, templates.dat, passwords.dat)
    "/var/lib/apt/extended_states", // apt's automatically-installed marks
    "/var/lib/ucf", // ucf's registry and hashes of the conffiles it manages
    "/var/lib/systemd/deb-systemd-helper-enabled", // what maintainer scripts enabled
    "/var/lib/systemd/deb-systemd-helper-masked", // and masked
};

/// Configuration in /run that rollback restores within the same boot
/// (docs/path-classes.md -> run-config). Daemon state in /run (pid files,
/// sockets, generated units) is not configuration and stays runtime.
pub const run_config_dirs = [_][]const u8{
    "/run/systemd/system", // `systemctl --runtime`, runtime unit files and drop-ins
    "/run/sysctl.d", // runtime sysctl settings (systemd-sysctl reads them)
    "/run/systemd/network", // networkd configuration (.network, .netdev, .link)
};

/// Dependency lock files of software projects (`<name>.lock`): content,
/// not locks. Matched before the runtime `*.lock` rule.
pub const project_lockfiles = [_][]const u8{
    "Cargo.lock",   "Gemfile.lock", "composer.lock", "poetry.lock",
    "yarn.lock",    "flake.lock",   "Pipfile.lock",  "mix.lock",
    "pubspec.lock", "Podfile.lock", "uv.lock",       "pdm.lock",
    "bun.lock",     "deno.lock",    "conan.lock",
};

pub const rules = blk: {
    // Hostgraph's own directory first: no other rule decides a path in it
    // (`rollback.lock`, the `.lock` name rules).
    var r: []const Rule = &.{.{ .class = .hostgraph, .match = .{ .tree = "/var/lib/hostgraph" } }};
    for (app_data_dirs) |d| r = r ++ [_]Rule{.{ .class = .app_data, .match = .{ .tree = d } }};
    // Trees first, then names: a lock file in a cache or log tree belongs
    // to that tree, and a name rule never decides a path inside a
    // record-only tree (capture relies on it: subtreeRecordOnly).
    for (run_config_dirs) |d| r = r ++ [_]Rule{.{ .class = .run_config, .match = .{ .tree = d } }};
    r = r ++ [_]Rule{
        .{ .class = .runtime, .match = .{ .tree = "/run" } },
        .{ .class = .runtime, .match = .{ .tree = "/var/run" } },
        .{ .class = .runtime, .match = .{ .tree = "/var/lock" } },
        .{ .class = .runtime, .match = .{ .tree = "/dev/shm" } },
    };
    for (package_state) |d| r = r ++ [_]Rule{.{ .class = .dpkg_db, .match = .{ .tree = d } }};
    r = r ++ [_]Rule{
        .{ .class = .cache, .match = .{ .tree = "/var/cache" } },
        .{ .class = .cache, .match = .{ .tree = "/var/lib/apt/lists" } },
        .{ .class = .cache, .match = .{ .home = ".cache" } },
        .{ .class = .log, .match = .{ .tree = "/var/log" } },
    };
    for (project_lockfiles) |n| r = r ++ [_]Rule{.{ .class = .system, .match = .{ .basename = n } }};
    // /usr is read-only shared data (FHS): no lock files there, so the
    // name rules below never decide a path in it (packages ship e.g. a
    // directory `.../rcutorture/configs/lock` in linux-headers).
    r = r ++ [_]Rule{.{ .class = .system, .match = .{ .tree = "/usr" } }};
    r = r ++ [_]Rule{
        // Lock files anywhere (dpkg's lock-frontend, triggers/Lock, *.lock).
        .{ .class = .runtime, .match = .{ .basename = "lock" } },
        .{ .class = .runtime, .match = .{ .basename = "Lock" } },
        .{ .class = .runtime, .match = .{ .basename = "lock-frontend" } },
        .{ .class = .runtime, .match = .{ .suffix = ".lock" } },
        .{ .class = .runtime, .match = .{ .suffix = ".lck" } },
        .{ .class = .cache, .match = .{ .basename = "pkgcache.bin" } },
        .{ .class = .cache, .match = .{ .basename = "srcpkgcache.bin" } },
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

/// Whether `dir` and every path that is or could be beneath it are in a
/// record-only class: `dir` is decided by a record-only tree rule (or home
/// rule), and no restorable rule ahead of it can decide a path beneath it
/// (first match wins, so rules after it never do). Capture uses this for
/// removals and renames of directories: a subtree that may hold restorable
/// objects is captured and synced as before.
pub fn subtreeRecordOnly(dir: []const u8) bool {
    const at = for (rules, 0..) |r, i| {
        if (matches(r.match, dir)) break i;
    } else return false; // system
    if (!recordOnly(rules[at].class)) return false;
    switch (rules[at].match) {
        .tree, .home => {},
        .basename, .suffix => return false,
    }
    for (rules[0..at]) |r| {
        if (recordOnly(r.class)) continue;
        switch (r.match) {
            // A restorable tree at or beneath dir (debconf in /var/cache).
            .tree => |t| if (under(t, dir)) return false,
            else => return false,
        }
    }
    return true;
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
    // D5: package state outside /var/lib/dpkg.
    try t.expectEqual(Class.dpkg_db, classify("/var/cache/debconf/config.dat"));
    try t.expectEqual(Class.dpkg_db, classify("/var/cache/debconf"));
    try t.expectEqual(Class.dpkg_db, classify("/var/lib/apt/extended_states"));
    try t.expectEqual(Class.cache, classify("/var/cache/debconfx"));
    try t.expectEqual(Class.cache, classify("/var/cache/apt/archives/x.deb"));
    try t.expectEqual(Class.system, classify("/var/lib/apt/periodic/update-success-stamp"));
    // Project lock files are content; locks in record-only trees keep the tree's class.
    try t.expectEqual(Class.system, classify("/srv/app/Cargo.lock"));
    try t.expectEqual(Class.system, classify("/var/www/app/composer.lock"));
    try t.expectEqual(Class.runtime, classify("/etc/.pwd.lock"));
    try t.expectEqual(Class.system, classify("/usr/src/linux-headers-7.0.0-38/tools/testing/selftests/rcutorture/configs/lock"));
    try t.expectEqual(Class.system, classify("/usr/lib/x/Lock"));
    try t.expectEqual(Class.runtime, classify("/etc/x.lock"));
    try t.expectEqual(Class.cache, classify("/var/cache/apt/archives/lock"));
    try t.expectEqual(Class.cache, classify("/var/lib/apt/lists/lock"));
    try t.expectEqual(Class.log, classify("/var/log/x.lock"));
    try t.expectEqual(Class.runtime, classify("/run/x/Cargo.lock"));
    try t.expectEqual(Class.cache, classify("/var/cache/x/Cargo.lock"));
    // Step 11: ucf and deb-systemd-helper state are package state; runtime
    // unit configuration is restored within the same boot.
    try t.expectEqual(Class.dpkg_db, classify("/var/lib/ucf/hashfile"));
    try t.expectEqual(Class.dpkg_db, classify("/var/lib/systemd/deb-systemd-helper-enabled/multi-user.target.wants/x.service"));
    try t.expectEqual(Class.dpkg_db, classify("/var/lib/systemd/deb-systemd-helper-masked/x.service"));
    try t.expectEqual(Class.system, classify("/var/lib/systemd/timers/stamp-x.timer"));
    try t.expectEqual(Class.run_config, classify("/run/systemd/system/x.service.d/override.conf"));
    try t.expectEqual(Class.run_config, classify("/run/sysctl.d/99-x.conf"));
    try t.expectEqual(Class.run_config, classify("/run/systemd/network/10-x.network"));
    try t.expectEqual(Class.runtime, classify("/run/systemd/transient/run-x.service"));
    try t.expectEqual(Class.runtime, classify("/run/systemd/generator/x.mount"));
    try t.expect(!recordOnly(.run_config));
    // Spike 1d: Hostgraph's own directory, whatever the state dir.
    try t.expectEqual(Class.hostgraph, classify("/var/lib/hostgraph"));
    try t.expectEqual(Class.hostgraph, classify("/var/lib/hostgraph/pending/x"));
    try t.expectEqual(Class.hostgraph, classify("/var/lib/hostgraph/rollback.lock"));
    try t.expectEqual(Class.hostgraph, classify("/var/lib/hostgraph/bin/hostgraph"));
    try t.expectEqual(Class.system, classify("/var/lib/hostgraphx/y"));
    try t.expect(recordOnly(.hostgraph));
    try t.expect(!subtreeRecordOnly("/run"));
    try t.expect(subtreeRecordOnly("/run/user"));
}

test subtreeRecordOnly {
    const t = std.testing;
    try t.expect(subtreeRecordOnly("/var/log"));
    try t.expect(subtreeRecordOnly("/var/log/apt"));
    try t.expect(subtreeRecordOnly("/run/x"));
    try t.expect(subtreeRecordOnly("/var/cache/apt"));
    try t.expect(subtreeRecordOnly("/var/lib/apt/lists/partial"));
    try t.expect(subtreeRecordOnly("/root/.cache/pip"));
    try t.expect(subtreeRecordOnly("/var/lib/mysql/db1"));
    try t.expect(subtreeRecordOnly("/var/lib/hostgraph"));
    try t.expect(subtreeRecordOnly("/var/lib/hostgraph/bin"));
    try t.expect(!subtreeRecordOnly("/var/lib"));
    // debconf (dpkg-db) lives beneath /var/cache.
    try t.expect(!subtreeRecordOnly("/var/cache"));
    try t.expect(!subtreeRecordOnly("/var/cache/debconf"));
    try t.expect(!subtreeRecordOnly("/var/cache/debconf/tmp.ci"));
    // A directory named like a lock file holds system paths.
    try t.expect(!subtreeRecordOnly("/etc/x.lock"));
    try t.expect(!subtreeRecordOnly("/var/lib/dpkg/lock"));
    // A history rule comes after the name rules: a directory of that name
    // could hold a project lock file (system).
    try t.expect(!subtreeRecordOnly("/root/.bash_history"));
    try t.expect(!subtreeRecordOnly("/etc"));
    try t.expect(!subtreeRecordOnly("/var/lib/dpkg"));
    for (rules) |r| switch (r.match) {
        // No restorable home rule exists (subtreeRecordOnly checks trees only).
        .home => try t.expect(recordOnly(r.class)),
        else => {},
    };
}
