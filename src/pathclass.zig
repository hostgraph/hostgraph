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

/// The directory of `app_data_dirs` that `p` is in (or `p`).
pub fn appDataDir(p: []const u8) []const u8 {
    for (app_data_dirs) |d| if (std.mem.startsWith(u8, p, d) and (p.len == d.len or p[d.len] == '/')) return d;
    return p;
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
    /// a history file, relative to a home directory like `home`, or the
    /// temp name readline (bash, python, psql, ...) writes it through
    history: []const u8,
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
    // docs/notes.md -> Where database packages keep their data
    "/var/lib/mariadb",    "/var/lib/mysql-files", "/var/lib/mysql-keyring", "/var/lib/valkey",
    "/var/lib/redict",     "/var/lib/firebird",   "/var/lib/groonga",    "/var/lib/siridb",
    "/var/lib/sphinxsearch", "/var/lib/tarantool", "/var/lib/victoria-metrics", "/var/lib/virtuoso-opensource-7",
    // Directory and coordination servers, metrics.
    "/var/lib/ldap",       "/var/lib/dirsrv",     "/var/lib/apacheds",   "/var/lib/zookeeper", "/var/lib/graphite",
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

/// What a login reads in /run (D17's "login control" and "ssh"): restored
/// within the same boot as the other run-config paths, and access objects.
/// A session that creates /run/nologin blocks every non-root login
/// (pam_nologin); one that removes sshd's privilege separation directory
/// fails every new connection ("Missing privilege separation directory").
pub const run_config_login = [_][]const u8{
    "/run/nologin", "/var/run/nologin",
    "/run/sshd",    "/var/run/sshd",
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
    for (run_config_login) |d| r = r ++ [_]Rule{.{ .class = .run_config, .match = .{ .tree = d } }};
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
    }) |h| r = r ++ [_]Rule{.{ .class = .shell_history, .match = .{ .history = h } }};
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

/// Whether `p` is readline's temp name of the history file `file`
/// (histfile.c, history_tempname): the name, `-`, exactly five digits (of
/// the pid), `.tmp`, in the same directory. A history at its limit
/// (HISTFILESIZE) is written there and renamed over the file.
fn isHistoryTemp(p: []const u8, file: []const u8) bool {
    if (p.len != file.len + "-00000.tmp".len or !std.mem.startsWith(u8, p, file)) return false;
    const t = p[file.len..];
    if (t[0] != '-' or !std.mem.eql(u8, t[6..], ".tmp")) return false;
    for (t[1..6]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub fn matches(m: Match, p: []const u8) bool {
    const base = if (std.mem.findScalarLast(u8, p, '/')) |i| p[i + 1 ..] else p;
    return switch (m) {
        .tree => |d| under(p, d),
        .basename => |b| std.mem.eql(u8, base, b),
        .suffix => |s| base.len > s.len and std.mem.endsWith(u8, base, s),
        .home => |rel| if (homeRel(p)) |r| under(r, rel) else false,
        .history => |rel| if (homeRel(p)) |r| under(r, rel) or isHistoryTemp(r, rel) else false,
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
        .tree, .home, .history => {},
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
    try t.expectEqual(Class.app_data, classify("/var/lib/mariadb/tc.log"));
    try t.expectEqual(Class.app_data, classify("/var/lib/valkey/dump.rdb"));
    try t.expectEqual(Class.system, classify("/var/lib/mysql-upgrade/x"));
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
    // What a login reads in /run: run-config, access objects.
    for ([_][]const u8{ "/run/nologin", "/var/run/nologin", "/run/sshd", "/var/run/sshd", "/run/sshd/x" }) |x| {
        try t.expectEqual(Class.run_config, classify(x));
        try t.expect(isAccess(x));
    }
    try t.expectEqual(Class.runtime, classify("/run/sshd.pid"));
    try t.expectEqual(Class.runtime, classify("/run/nologin.d/x"));
    try t.expect(!isAccess("/run/sshd.pid"));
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

test "readline's temp name of a history file" {
    const t = std.testing;
    for ([_][]const u8{
        "/root/.bash_history-78658.tmp",
        "/home/alice/.bash_history-78658.tmp",
        "/home/alice/.python_history-00042.tmp",
        "/root/.local/share/fish/fish_history-00042.tmp",
    }) |x| try t.expectEqual(Class.shell_history, classify(x));
    for ([_][]const u8{
        "/root/.bash_history-7865.tmp", // four digits
        "/root/.bash_history-786580.tmp", // six
        "/root/.bash_history-7865a.tmp",
        "/root/.bash_history-abcde.tmp",
        "/root/.bash_history-78658.tmpx",
        "/root/.bash_history-78658",
        "/root/.bash_history78658.tmp",
        "/root/x.bash_history-78658.tmp",
        "/root/.bashrc-78658.tmp", // not a history file
        "/root/d/.bash_history-78658.tmp", // not in the home directory itself
        "/etc/.bash_history-78658.tmp", // no home directory
        "/home/.bash_history-78658.tmp",
    }) |x| try t.expectEqual(Class.system, classify(x));
    try t.expect(!subtreeRecordOnly("/root/.bash_history-78658.tmp"));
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
        .home, .history => try t.expect(recordOnly(r.class)),
        else => {},
    };
}

// ------------------------------------------------------------ access

/// Access objects (phase 3 step 4, D17): what decides whether anyone can
/// still log in. A flag next to the class, not a class: the class still
/// decides whether a path is restored. An unattended rollback forces a
/// conflicting step on these instead of skipping it
/// (`docs/path-classes.md` -> Access objects).
pub const Access = union(enum) {
    /// The path itself, and with `tree` everything beneath it.
    path: struct { p: []const u8, tree: bool = false },
    /// A name in `dir` starting with `prefix` (`/root/.ssh/authorized_keys*`).
    prefix: struct { dir: []const u8, prefix: []const u8 },
    /// `/home/<user>/.ssh/<prefix>*`.
    home_ssh: []const u8,
};

pub const access_table = [_]Access{
    .{ .path = .{ .p = "/etc/ssh", .tree = true } },
    // sshd's privilege separation directory (run-config).
    .{ .path = .{ .p = "/run/sshd", .tree = true } },
    .{ .path = .{ .p = "/var/run/sshd", .tree = true } },
    // ssh.service's EnvironmentFile (SSHD_OPTS).
    .{ .path = .{ .p = "/etc/default/ssh" } },
    .{ .prefix = .{ .dir = "/root/.ssh", .prefix = "authorized_keys" } },
    .{ .home_ssh = "authorized_keys" },
    .{ .path = .{ .p = "/etc/pam.d", .tree = true } },
    .{ .path = .{ .p = "/etc/security", .tree = true } },
    .{ .path = .{ .p = "/etc/passwd" } },
    .{ .path = .{ .p = "/etc/shadow" } },
    .{ .path = .{ .p = "/etc/group" } },
    .{ .path = .{ .p = "/etc/gshadow" } },
    .{ .path = .{ .p = "/etc/sudoers" } },
    .{ .path = .{ .p = "/etc/sudoers.d", .tree = true } },
    .{ .path = .{ .p = "/etc/nologin" } },
    .{ .path = .{ .p = "/run/nologin" } },
    .{ .path = .{ .p = "/var/run/nologin" } },
    .{ .path = .{ .p = "/etc/hosts.allow" } },
    .{ .path = .{ .p = "/etc/hosts.deny" } },
    .{ .path = .{ .p = "/etc/nsswitch.conf" } },
    .{ .path = .{ .p = "/etc/netplan", .tree = true } },
    .{ .path = .{ .p = "/etc/network/interfaces" } },
    .{ .path = .{ .p = "/etc/network/interfaces.d", .tree = true } },
    .{ .path = .{ .p = "/etc/systemd/network", .tree = true } },
    .{ .path = .{ .p = "/etc/systemd/networkd.conf" } },
    .{ .path = .{ .p = "/etc/ufw", .tree = true } },
    .{ .path = .{ .p = "/etc/default/ufw" } },
    .{ .path = .{ .p = "/etc/nftables.conf" } },
    .{ .path = .{ .p = "/etc/nftables.d", .tree = true } },
    .{ .path = .{ .p = "/etc/iptables", .tree = true } },
    .{ .path = .{ .p = "/etc/network/if-pre-up.d", .tree = true } },
    .{ .path = .{ .p = "/etc/network/if-up.d", .tree = true } },
    .{ .path = .{ .p = "/etc/networkd-dispatcher", .tree = true } },
    .{ .path = .{ .p = "/etc/sysctl.conf" } },
    .{ .path = .{ .p = "/etc/sysctl.d", .tree = true } },
    // What the boot needs before sshd (R2', R5): the mounts, and the
    // encrypted disks (also R5's passphrase check reads it).
    .{ .path = .{ .p = "/etc/fstab" } },
    .{ .path = .{ .p = "/etc/crypttab" } },
};

/// Units that load the firewall at boot, and the ssh units: their unit
/// files, drop-ins (`<unit>.d/`) and links (`*.wants/<unit>`, ...) in
/// every unit directory are access objects.
pub const access_units = [_][]const u8{
    "ssh.service",     "ssh.socket",              "sshd.service", "ssh@.service",
    "ufw.service",     "nftables.service",        "netfilter-persistent.service",
};

pub const unit_dirs = [_][]const u8{
    "/etc/systemd/system", "/run/systemd/system", "/usr/lib/systemd/system", "/lib/systemd/system",
};

pub fn accessMatches(x: Access, p: []const u8) bool {
    switch (x) {
        .path => |q| return std.mem.eql(u8, p, q.p) or (q.tree and under(p, q.p)),
        .prefix => |q| {
            if (!under(p, q.dir) or p.len == q.dir.len) return false;
            const name = p[q.dir.len + 1 ..];
            return std.mem.indexOfScalar(u8, name, '/') == null and std.mem.startsWith(u8, name, q.prefix);
        },
        .home_ssh => |pre| {
            if (!std.mem.startsWith(u8, p, "/home/")) return false;
            var it = std.mem.splitScalar(u8, p["/home/".len..], '/');
            const user = it.next() orelse return false;
            const dot = it.next() orelse return false;
            const name = it.next() orelse return false;
            return user.len > 0 and std.mem.eql(u8, dot, ".ssh") and it.next() == null and std.mem.startsWith(u8, name, pre);
        },
    }
}

/// The access unit a path in a unit directory belongs to, if any.
fn accessUnitPath(p: []const u8) bool {
    for (unit_dirs) |d| {
        if (!under(p, d) or p.len == d.len) continue;
        var it = std.mem.splitScalar(u8, p[d.len + 1 ..], '/');
        const first = it.next() orelse return false;
        const second = it.next();
        if (second != null and it.next() != null) return false;
        for (access_units) |u| {
            if (second == null) {
                if (std.mem.eql(u8, first, u)) return true;
            } else {
                // <unit>.d/<drop-in>
                if (first.len == u.len + 2 and std.mem.startsWith(u8, first, u) and std.mem.endsWith(u8, first, ".d")) return true;
                // <target>.wants/<unit>, .requires, .upholds
                if (std.mem.eql(u8, second.?, u)) for ([_][]const u8{ ".wants", ".requires", ".upholds" }) |sfx| {
                    if (std.mem.endsWith(u8, first, sfx)) return true;
                };
            }
        }
    }
    return false;
}

/// Whether `p` is an access object (D17).
pub fn isAccess(p: []const u8) bool {
    if (isTestSshd(p)) return true;
    if (test_ssh) |t| if (testUnitPath(p, t)) return true;
    for (access_table) |x| if (accessMatches(x, p)) return true;
    return accessUnitPath(p);
}

/// Whether the path itself says what the file is: then it is no copy of
/// application data, whatever its name (invariant 6, `plan.lastCopies`; an
/// image layer holds a whole system, so it has every name).
pub fn isKnown(p: []const u8) bool {
    if (classify(p) != .system or isAccess(p)) return true;
    for ([_][]const u8{ "/etc", "/boot", "/usr", "/var/spool/cron" }) |d| if (under(p, d)) return !under(p, "/usr/local");
    return false;
}

test isKnown {
    const t = std.testing;
    for ([_][]const u8{
        "/etc/hosts",            "/boot/x",                          "/usr/lib/x",                 "/var/spool/cron/crontabs/root",
        "/var/lib/dpkg/status",  "/var/cache/debconf/config.dat",    "/run/nologin",               "/run/systemd/system/x.service",
        "/var/lib/ucf/hashfile", "/home/alice/.ssh/authorized_keys", "/root/.ssh/authorized_keys",
    }) |p| t.expect(isKnown(p)) catch |e| {
        std.debug.print("not known: {s}\n", .{p});
        return e;
    };
    for ([_][]const u8{
        "/usr/local/data/x", "/usr/local",    "/srv/x",         "/mnt/etc/x",        "/mnt/x/var/lib/dpkg/status",
        "/var/lib/x/hosts",  "/etcetera/x",   "/root/.profile", "/var/lib/pam/auth", "/var/lib/shells.state",
        "/var/spool/x",      "/home/a/hosts",
    }) |p| t.expect(!isKnown(p)) catch |e| {
        std.debug.print("known: {s}\n", .{p});
        return e;
    };
}

/// Hidden test options (`rollback --test-ssh-units SOCKET,SERVICE`,
/// `--test-sshd-config PATH`, recorded in the rollback's meta.json and
/// adopted on resume): a test sshd stands for the host's in the access
/// rules (D17), so a test can move it, break it and reboot without the
/// host's own sshd ever being the subject. Its config is an access object
/// followed by the ssh reload, its units are the ssh units; the host's
/// `ssh.*` units are then left to the other rules.
pub var test_ssh: ?TestSsh = null;
pub var test_sshd_config: ?[]const u8 = null;
pub const TestSsh = struct { socket: []const u8, service: []const u8 };

fn isTestSshd(p: []const u8) bool {
    const c = test_sshd_config orelse return false;
    if (std.mem.eql(u8, p, c)) return true;
    if (std.mem.startsWith(u8, p, c) and std.mem.startsWith(u8, p[c.len..], ".d/")) return true;
    return false;
}

/// A test ssh unit's file, drop-in or link in a unit directory.
fn testUnitPath(p: []const u8, t: TestSsh) bool {
    for (unit_dirs) |d| {
        if (!under(p, d) or p.len == d.len) continue;
        var it = std.mem.splitScalar(u8, p[d.len + 1 ..], '/');
        const first = it.next() orelse return false;
        const second = it.next();
        if (second != null and it.next() != null) return false;
        for ([_][]const u8{ t.socket, t.service }) |u| {
            if (second == null and std.mem.eql(u8, first, u)) return true;
            if (second != null and first.len == u.len + 2 and std.mem.startsWith(u8, first, u) and std.mem.endsWith(u8, first, ".d")) return true;
            if (second != null and std.mem.eql(u8, second.?, u)) return true;
        }
    }
    return false;
}

/// The ssh units the access rules act on: the host's, or the test's.
pub fn sshSocket() []const u8 {
    return if (test_ssh) |t| t.socket else "ssh.socket";
}
pub fn sshService() []const u8 {
    return if (test_ssh) |t| t.service else "ssh.service";
}
pub fn isSshUnit(u: []const u8) bool {
    if (test_ssh) |t| return std.mem.eql(u8, u, t.socket) or std.mem.eql(u8, u, t.service);
    return std.mem.eql(u8, u, "ssh.service") or std.mem.eql(u8, u, "ssh.socket") or std.mem.eql(u8, u, "sshd.service");
}

/// The account files: forced like any access object, and the report
/// names the accounts and groups whose lines differed.
pub fn isAccount(p: []const u8) bool {
    for ([_][]const u8{ "/etc/passwd", "/etc/shadow", "/etc/group", "/etc/gshadow" }) |x| if (std.mem.eql(u8, p, x)) return true;
    return false;
}

/// sshd's configuration and PAM's: forced back, they are followed by the
/// ssh reload (D17). `/etc/security` is PAM modules' configuration, read
/// per login: no reload.
pub fn isSshdOrPam(p: []const u8) bool {
    if (isTestSshd(p)) return true;
    return std.mem.eql(u8, p, "/etc/ssh/sshd_config") or under(p, "/etc/ssh/sshd_config.d") or under(p, "/etc/pam.d");
}

test isAccess {
    const t = std.testing;
    for ([_][]const u8{
        "/etc/ssh/sshd_config",                      "/etc/ssh/sshd_config.d/50-x.conf", "/etc/ssh",
        "/root/.ssh/authorized_keys",                "/root/.ssh/authorized_keys2",      "/home/alice/.ssh/authorized_keys",
        "/etc/pam.d/sshd",                           "/etc/security/limits.conf",        "/etc/passwd",
        "/etc/gshadow",                              "/etc/sudoers.d/90-x",              "/etc/nologin",
        "/etc/netplan/50-cloud-init.yaml",           "/etc/network/interfaces",          "/etc/network/interfaces.d/eth0",
        "/etc/systemd/network/10-x.network",         "/etc/ufw/user.rules",              "/etc/default/ufw",
        "/etc/nftables.conf",                        "/etc/iptables/rules.v4",           "/etc/network/if-up.d/x",
        "/etc/networkd-dispatcher/routable.d/x",     "/etc/sysctl.conf",                 "/etc/sysctl.d/99-x.conf",
        "/etc/fstab",                                "/etc/crypttab",                    "/etc/default/ssh",
        "/etc/systemd/networkd.conf",
        "/etc/systemd/system/ssh.service.d/x.conf",  "/usr/lib/systemd/system/ssh.socket", "/etc/systemd/system/multi-user.target.wants/ufw.service",
        "/etc/systemd/system/sockets.target.wants/ssh.socket", "/lib/systemd/system/nftables.service", "/run/systemd/system/ssh.socket.d/x.conf",
    }) |p| t.expect(isAccess(p)) catch |e| {
        std.debug.print("not access: {s}\n", .{p});
        return e;
    };
    for ([_][]const u8{
        "/etc/sshx",                           "/root/.ssh/id_rsa",                 "/root/.ssh/known_hosts",
        "/home/alice/.ssh/config",             "/home/alice/x/.ssh/authorized_keys", "/home/.ssh/authorized_keys",
        "/etc/passwd-",                        "/etc/shadow-",                      "/etc/subuid",
        "/etc/network/if-down.d/x",            "/etc/networks",                     "/etc/sysctl.d.bak",
        "/etc/systemd/system/nginx.service",   "/etc/systemd/system/ssh.servicex",   "/etc/systemd/system/multi-user.target.wants/nginx.service",
        "/etc/hostgraph-test/x",               "/etc/cloud/cloud.cfg.d/x",           "/etc/systemd/system/ssh.service.d/x/y",
        "/etc/fstab.bak",                      "/etc/crypttab.d/x",                 "/etc/default/sshx",
        "/etc/systemd/networkd.conf.d/x.conf", "/etc/systemd/resolved.conf",        "/etc/default/grub",
    }) |p| t.expect(!isAccess(p)) catch |e| {
        std.debug.print("access: {s}\n", .{p});
        return e;
    };
    try t.expect(isAccount("/etc/shadow") and !isAccount("/etc/shadow-") and !isAccount("/etc/sudoers"));
    try t.expect(isSshdOrPam("/etc/ssh/sshd_config") and isSshdOrPam("/etc/pam.d/common-auth") and isSshdOrPam("/etc/ssh/sshd_config.d/x.conf"));
    try t.expect(!isSshdOrPam("/etc/ssh/ssh_config") and !isSshdOrPam("/etc/security/limits.conf") and !isSshdOrPam("/etc/ssh/ssh_host_ed25519_key"));
}
