//! `rollback.sh` (docs/phases/phase-2.md, step 5; invariant 4): the
//! rollback plan as a POSIX sh script that needs no Hostgraph, only
//! coreutils (GNU or uutils), sed, grep and sort, plus getfattr/setfattr and
//! lsattr/chattr when present.
//!
//! Pure: model + plan in, script text out. The script is this
//! transaction's data (one variable set per step, one function per object,
//! one overlay function per step) followed by a fixed library
//! (script.sh) that mirrors exec.zig: the same verdicts per step kind, the
//! same overlay for the check pass, the same actions. Times are compared
//! as `stat -c %y` prints them in UTC, to the nanosecond, so the generator
//! writes every expected time in that form; a stat that cannot print
//! nanoseconds is never used to compare times.

const std = @import("std");
const model = @import("model.zig");
const planmod = @import("plan.zig");
const tz = @import("../view/tz.zig");
const event = @import("../events/event.zig");
const vmodel = @import("../view/model.zig");
const pathclass = @import("../pathclass.zig");
const dpkg = @import("../pkg/dpkg.zig");
const txpkg = @import("../pkg/txpkg.zig");
const pkgrb = @import("../pkg/rb.zig");
const endstate = @import("endstate.zig");
const Value = model.Value;
const jsonread = @import("../view/jsonread.zig");
const Step = planmod.Step;

const lib = @embedFile("script.sh");

pub const Sink = struct { ctx: *anyopaque, write: *const fn (ctx: *anyopaque, text: []const u8) anyerror!void };

pub const Options = struct {
    /// Where the text goes, piece by piece (a large plan's is larger than
    /// the plan); null: `render` returns it.
    sink: ?Sink = null,
    /// Hostgraph's version (a comment).
    version: []const u8 = "",
    /// Crashed sessions: how far before the last event a ctime still
    /// counts as "at or after" it (exec.ctimeWindow).
    window_ns: i64 = 0,
    /// The model of the session's whole log, when the plan's is a range of
    /// it (`--to`, after an earlier rollback): what `judge` goes by.
    whole: ?*const model.Model = null,
    /// The script's file name (comments, usage).
    name: []const u8 = "rollback.sh",
    /// The session's transaction directory (its `undo/`) relative to the
    /// script's: "." for the session's own scripts, "../TXID" for a
    /// rollback's (docs/events.md -> Rollback transactions).
    blobs: []const u8 = ".",
    /// The unit actions (src/units/rb.zig decides them when the script is
    /// written; the script checks the live state before each).
    units: ?Units = null,
    /// Kernel parameters (src/sysctl/rb.zig decides them; the script reads
    /// the live value before each write).
    sysctl: ?Sysctl = null,
    /// Network (src/net/rb.zig decides the groups and actions; the script
    /// compares each group's live text with the session's end and start).
    net: ?Net = null,
    /// Paths of the packages the session changed (pkgrb.ownedPaths): their
    /// steps, with the package database's, are the package part an
    /// unattended `--pending` run leaves on a database conflict or a
    /// running dpkg (D17).
    pkg_paths: ?*const std.StringHashMapUnmanaged(void) = null,
    /// Per package, the paths it owned (`pkgrb.ownedEach`): which skipped
    /// step is whose (PCS).
    pkg_owned: []const pkgrb.Owned = &.{},
};

/// A unit rollback.sh judges as a whole (docs/rollback.md -> Network ->
/// rollback.sh): a firewall table, an ipset set, a routing object. `kind`
/// names the probe (`nft`, `ipt4`, `ipt6`, `leg4`, `leg6`, `ipset`,
/// `link`, `addr`, `route4`, `route6`, `rule4`, `rule6`), `args` its
/// arguments; `s` and `e` the probe's text at the start and at the end.
pub const NetGroup = struct {
    kind: []const u8,
    label: []const u8,
    args: []const []const u8 = &.{},
    s: []const u8,
    e: []const u8,
    /// Why it is not put back (reported, never run).
    cannot: []const u8 = "",
    /// The link group an address or route depends on.
    dep: ?usize = null,
    /// Who changed it too, outside the session.
    also: []const u8 = "",
};
pub const ALSO = "also changed outside the session, by {s}: their rules there go too";

/// An action of a group: `tool` with `args`, stdin from `input` (written
/// next to the script as net/NAME-N.txt). `needs`: a tool it needs, else
/// the action `fallback` runs and `limit` is reported.
pub const NetAct = struct {
    /// The groups whose objects it puts back: it runs when every one of
    /// them is to do or done (a table with a conflict is left whole).
    groups: []const usize,
    /// For its messages ("firewall ip filter").
    label: []const u8,
    tool: []const u8,
    args: []const []const u8,
    input: []const u8 = "",
    needs: []const u8 = "",
    fallback: ?usize = null,
    limit: []const u8 = "",
    /// Only as another action's fallback.
    only_fallback: bool = false,
};

pub const Net = struct {
    groups: []const NetGroup = &.{},
    acts: []const NetAct = &.{},
    /// Why nothing is done (a crashed session).
    why_not: []const u8 = "",
    /// Objects the session's leftovers changed, with no state at its end:
    /// left, and said.
    unknown: []const []const u8 = &.{},
};

/// A kernel parameter rollback.sh writes back: `rel` under /proc/sys,
/// `want` while the live value is `end` (null: unknown, a conflict).
pub const SysctlAct = struct {
    rel: []const u8,
    key: []const u8,
    want: []const u8,
    end: ?[]const u8,
    external: bool,
    reason: []const u8,
};

/// A change outside the session's tree it reports (if still there).
pub const SysctlLeft = struct { rel: []const u8, key: []const u8, before: []const u8, why: []const u8 };

pub const Sysctl = struct {
    acts: []const SysctlAct = &.{},
    left: []const SysctlLeft = &.{},
};

/// A unit action of rollback.sh. `had_only`, `want_only` (enablement):
/// "PATH TARGET" links the session left and the state before it has,
/// beyond the other: the action runs while the former are there and the
/// latter are not.
pub const UnitAct = struct {
    verb: []const u8,
    unit: []const u8,
    reason: []const u8,
    /// enable/disable: `--runtime`; restart: only for configuration in
    /// /run (none after a reboot).
    runtime: bool = false,
    /// Before the file steps (stops, disables) or after.
    pre: bool,
    /// stop: also after a reboot (its unit file goes).
    any_boot: bool = false,
    /// reset-failed: then started; restart: also when failed (it was active
    /// in the state rolled back to).
    was_up: bool = false,
    had_only: []const []const u8 = &.{},
    want_only: []const []const u8 = &.{},
    /// All it has then: what systemctl's result is compared with.
    want: []const []const u8 = &.{},
};

pub const Units = struct {
    /// The session's boot (`meta.json` host.boot_id): active states are
    /// compared only within it.
    boot_id: []const u8 = "",
    /// `daemon-reload` after the files.
    reload: bool = false,
    acts: []const UnitAct = &.{},
    /// Report lines: unit changes left as they are (D6).
    left: []const []const u8 = &.{},
};

/// A unit name safe unquoted in the script (systemd escapes the rest).
fn unitName(s: []const u8) bool {
    if (s.len == 0 or s[0] == '-') return false;
    for (s) |c| if (!(std.ascii.isAlphanumeric(c) or c == '.' or c == '-' or c == '_' or c == '@' or c == ':' or c == '\\' or c == '*')) return false;
    return true;
}

/// The checkpoint a model's range starts at (`--to`), if any.
pub fn checkpointOf(m: *const model.Model) ?model.Checkpoint {
    const after = m.range.after orelse return null;
    for (m.checkpoints.items) |c| if (c.seq == after) return c;
    return null;
}

/// `to checkpoint 1 "port changed"`, the label on one line.
pub fn checkpointText(a: std.mem.Allocator, c: model.Checkpoint) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    try t.print(a, "to checkpoint {d} \"", .{c.n});
    try oneLine(&t, a, c.label, 100);
    try t.append(a, '"');
    return t.items;
}

/// The whole script (with a sink: what is left of it, nothing).
pub fn render(gpa: std.mem.Allocator, m: *const model.Model, p: planmod.Plan, o: Options) ![]u8 {
    var arena = @import("../bigarena.zig").BigArena.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var g = Gen{ .a = a, .gpa = gpa, .out = &out, .m = m, .p = p, .o = o, .scratch = &scratch, .t = scratch.allocator() };
    try g.header();
    try g.data();
    try out.appendSlice(gpa, lib);
    try g.spill();
    return out.toOwnedSlice(gpa);
}

const Gen = struct {
    a: std.mem.Allocator,
    gpa: std.mem.Allocator,
    out: *std.ArrayList(u8),
    m: *const model.Model,
    p: planmod.Plan,
    o: Options,
    /// Start path -> objects (startAncestors).
    starts_at: ?std.StringHashMapUnmanaged(std.ArrayList(u32)) = null,
    /// Object -> its member of a kept .deb (`Step.ext`).
    ext_of: ?std.AutoHashMapUnmanaged(u32, u32) = null,
    /// The names of files with several (linkIndex).
    link_index: ?planmod.LinkIndex = null,
    /// Per step: how many names of its object this and later steps take.
    going: []u32 = &.{},
    moves: ?planmod.Moves = null,
    end_paths: ?[]const ?[]const u8 = null,
    /// What one step or object needs (`next` empties it).
    scratch: *std.heap.ArenaAllocator,
    t: std.mem.Allocator,

    /// Between two steps or objects: the text so far goes to the sink.
    fn next(g: *Gen) !void {
        _ = g.scratch.reset(.{ .retain_with_limit = 1 << 20 });
        if (g.out.items.len >= 1 << 20) try g.spill();
    }

    fn spill(g: *Gen) !void {
        const k = g.o.sink orelse return;
        try k.write(k.ctx, g.out.items);
        g.out.clearRetainingCapacity();
    }

    fn endPaths(g: *Gen) ![]const ?[]const u8 {
        if (g.end_paths == null) g.end_paths = try model.endPaths(g.a, g.m);
        return g.end_paths.?;
    }

    fn linkIndex(g: *Gen) !*const planmod.LinkIndex {
        if (g.link_index == null) g.link_index = try planmod.LinkIndex.build(g.a, g.m, g.p);
        return &g.link_index.?;
    }

    fn w(g: *Gen, s: []const u8) !void {
        try g.out.appendSlice(g.gpa, s);
    }

    fn print(g: *Gen, comptime fmt: []const u8, args: anytype) !void {
        try g.out.print(g.gpa, fmt, args);
    }

    /// `s` single-quoted for sh (any bytes but NUL).
    fn q(g: *Gen, s: []const u8) !void {
        try qInto(g.out, g.gpa, s);
    }

    /// `NAME='value'`, then `sep`.
    fn assign(g: *Gen, name: []const u8, v: []const u8, sep: []const u8) !void {
        try g.print("{s}=", .{name});
        try g.q(v);
        try g.w(sep);
    }

    /// Every line of `text` as a comment.
    fn comment(g: *Gen, text: []const u8) !void {
        var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
        while (it.next()) |line| {
            if (line.len == 0) try g.w("#\n") else try g.print("# {s}\n", .{line});
        }
    }

    fn header(g: *Gen) !void {
        const m = g.m;
        const txid = Value.str(m.meta.get("txid")) orelse "?";
        try g.w("#!/bin/sh\n");
        const to = if (checkpointOf(m)) |c| try std.fmt.allocPrint(g.a, " {s}", .{try checkpointText(g.a, c)}) else "";
        try g.print("# {s}: undo Hostgraph transaction {s}{s} without Hostgraph.\n#\n", .{ g.o.name, txid, to });
        var t: std.ArrayList(u8) = .empty;
        try t.print(g.a, "{s}", .{try g.title()});
        if (Value.str(m.meta.get("command"))) |c| {
            try t.appendSlice(g.a, "\ncommand: ");
            try oneLine(&t, g.a, c, 200);
        } else if (m.meta.get("command")) |c| if (c.isArray()) {
            try t.appendSlice(g.a, "\ncommand:");
            for (c.array) |x| {
                try t.append(g.a, ' ');
                try oneLine(&t, g.a, Value.str(x) orelse "?", 200);
            }
        };
        try t.print(g.a, "\ngenerated by hostgraph {s} from its event log (rollback_data {d})", .{ g.o.version, m.data_version });
        var ti = std.mem.splitScalar(u8, t.items, '\n');
        while (ti.next()) |line| try g.print("#   {s}\n", .{line});
        try g.print(
            \\#
            \\# Run as root: sh {s} [--dry-run] [--skip-conflicts | --force]
            \\# (sh {s} --help). It checks every step before it changes
            \\# anything and stops if the host changed since the session (exit 3).
            \\# Running it again after an interruption goes on where it stopped.
            \\#
            \\# The plan, as `hostgraph rollback --dry-run` shows it:
            \\#
            \\
        , .{ g.o.name, g.o.name });
        const plan_text = try planmod.render(g.a, m, g.p, null);
        try g.comment(plan_text);
        try g.w("\n");
    }

    /// Packages (docs/rollback.md -> Packages): the steps on the package
    /// database (a conflict there stops the script, whatever the mode),
    /// and the .debs session end kept (meta.json `packages.debs`) for the
    /// packages whose files could not all be saved: pk_N sets PKN PKA PKV
    /// (validated: they reach dpkg's command line), PKP (the path not
    /// saved), PKD (`debs/<file>` in the session's directory) and PKS.
    fn packages(g: *Gen) !void {
        var db: std.ArrayList(u8) = .empty;
        for (g.p.steps, 0..) |s, i| {
            const on_db = s.touches(.dpkg_db);
            if (!on_db) continue;
            if (db.items.len > 0) try db.append(g.a, ' ');
            try db.print(g.a, "{d}", .{i});
        }
        try g.print("PKG_DB={d}\n", .{@intFromBool(db.items.len > 0)});
        try g.assign("DBSTEPS", db.items, "\n");
        // The package part (database and package files) and the access
        // objects (pathclass.isAccess, by the name before the session's
        // renames as the binary judges them): an unattended `--pending`
        // run forces the latter and leaves the former when it must (D17).
        var pkgs: std.ArrayList(u8) = .empty;
        var acc: std.ArrayList(u8) = .empty;
        // "Nn": takes a name of application data, "Nl": its last.
        var last: std.ArrayList(u8) = .empty;
        for (g.p.steps, 0..) |s, i| {
            if (s.data != .no) try last.print(g.a, " {d}{s}", .{ i, if (s.data == .last) "l" else "n" });
            const on_db = s.touches(.dpkg_db);
            const owned = if (g.o.pkg_paths) |pp| pp.contains(s.path) or (if (s.from) |f| pp.contains(f) else false) else false;
            if (on_db or owned) {
                if (pkgs.items.len > 0) try pkgs.append(g.a, ' ');
                try pkgs.print(g.a, "{d}", .{i});
            }
            if (pathclass.isAccess(s.path) or (if (s.from) |f| pathclass.isAccess(f) else false)) {
                if (acc.items.len > 0) try acc.append(g.a, ' ');
                try acc.print(g.a, "{d}", .{i});
            }
        }
        try g.assign("PKGSTEPS", pkgs.items, "\n");
        try g.assign("LASTSTEPS", last.items, "\n");
        try g.assign("ACCSTEPS", acc.items, "\n");
        var n: usize = 0;
        if (g.m.meta.get("packages")) |pk| if (pk.get("debs")) |ds| if (ds.isArray()) for (ds.array) |d| {
            const name = Value.str(d.get("name")) orelse continue;
            const arch = Value.str(d.get("arch")) orelse continue;
            const ver = Value.str(d.get("version")) orelse continue;
            const path = Value.str(d.get("path")) orelse continue;
            if (!dpkg.validName(name) or !dpkg.validArch(arch) or !dpkg.validVersion(ver)) continue;
            if (std.mem.indexOfScalar(u8, path, '\n') != null) continue;
            // `debs/<file>`, nothing else (it is joined to a directory).
            var deb = Value.str(d.get("deb")) orelse "";
            const file = if (std.mem.startsWith(u8, deb, "debs/")) deb[5..] else "";
            if (file.len == 0 or std.mem.indexOfAny(u8, file, "/\n") != null or file[0] == '.') deb = "";
            const sha = Value.str(d.get("sha256")) orelse "";
            try g.print("pk_{d}() {{ PKN={s} PKA={s} PKV={s} PKP=", .{ n, name, arch, ver });
            try g.q(path);
            try g.w(" PKD=");
            try g.q(deb);
            try g.w(" PKS=");
            try g.q(sha);
            // Its unsaved paths no step takes from a kept .deb (D24):
            // PKU how many, PKU1 the first; PKM 1 if session end recorded
            // the members of its .deb. None for --to (conflicts there).
            var nu: usize = 0;
            var first: []const u8 = "";
            if (g.m.range.after == null) {
                var ps: std.ArrayList([]const u8) = .empty;
                if (d.get("paths")) |pv| if (pv.isArray()) for (pv.array) |x| if (Value.str(x)) |y| try ps.append(g.a, y);
                if (ps.items.len == 0) try ps.append(g.a, path);
                for (ps.items) |x| {
                    const cov = for (g.p.steps) |st| {
                        if (st.ext != null and std.mem.eql(u8, st.path, x)) break true;
                    } else false;
                    if (cov or std.mem.indexOfScalar(u8, x, '\n') != null) continue;
                    if (nu == 0) first = x;
                    nu += 1;
                }
            }
            try g.print(" PKU={d} PKU1=", .{nu});
            try g.q(first);
            try g.print(" PKM={d}; }}\n", .{@intFromBool(d.get("members") != null)});
            n += 1;
        };
        try g.print("NPK={d}\n", .{n});
        // Members of kept .debs (D24): e_K sets EDEB (`debs/<file>` in the
        // session's directory), EDSHA (its sha256), EDATA (the tar member
        // whose bytes the file gets: a hard link's target), ESHA (their
        // sha256), EPKG EVER.
        for (g.p.ext, 0..) |e, k| {
            const file = if (std.mem.startsWith(u8, e.deb, "debs/")) e.deb[5..] else "";
            const deb_ok = file.len > 0 and std.mem.indexOfAny(u8, file, "/\n") == null and file[0] != '.';
            const sha_ok = e.sha256.len == 64 and for (e.sha256) |ch| {
                if (!std.ascii.isDigit(ch) and !(ch >= 'a' and ch <= 'f')) break false;
            } else true;
            try g.print("e_{d}() {{ EDEB=", .{k});
            try g.q(if (deb_ok) e.deb else "");
            try g.w(" EDSHA=");
            try g.q(e.deb_sha256);
            try g.w(" EDATA=");
            try g.q(e.data);
            try g.w(" ESHA=");
            try g.q(if (sha_ok) e.sha256 else "");
            try g.w(" EPKG=");
            try g.q(e.pkg);
            try g.w(" EVER=");
            try g.q(e.version);
            try g.w("; }\n");
        }
        try g.print("NEXT={d}\n", .{g.p.ext.len});
        // Packages that had files before the session: a skipped file of
        // one gets the repair command.
        var c: usize = 0;
        if (g.m.meta.get("packages")) |pk| for (try txpkg.readChanges(g.a, pk)) |ch| {
            const f = ch.from orelse continue;
            if (!f.hasFiles() or !dpkg.validName(f.name) or !dpkg.validArch(f.arch) or !dpkg.validVersion(f.version)) continue;
            // The steps on paths it owned, through the mapping (aliases,
            // diversions), decided here: rollback.sh matches no list.
            var pcs: std.ArrayList(u8) = .empty;
            for (g.o.pkg_owned) |ow| if (std.mem.eql(u8, ow.name, f.name) and std.mem.eql(u8, ow.arch, ch.arch)) {
                for (g.p.steps, 0..) |st, i| if (ow.set.contains(st.path)) try pcs.print(g.a, "{s}{d}", .{ if (pcs.items.len > 0) " " else "", i });
            };
            try g.print("pc_{d}() {{ PCN={s} PCA={s} PCV={s} PCS='{s}'; }}\n", .{ c, f.name, f.arch, f.version, pcs.items });
            c += 1;
        };
        try g.print("NPC={d}\n", .{c});
    }

    /// Unit actions and run-config steps (docs/rollback.md -> Units).
    fn units(g: *Gen) !void {
        var rc: std.ArrayList(u8) = .empty;
        for (g.p.steps, 0..) |s, i| {
            const on = s.touches(.run_config);
            if (!on) continue;
            if (rc.items.len > 0) try rc.append(g.a, ' ');
            try rc.print(g.a, "{d}", .{i});
        }
        try g.assign("RCSTEPS", rc.items, "\n");
        const boot = g.m.bootId();
        const u = g.o.units orelse Units{ .boot_id = boot };
        try g.assign("S_BOOT", if (u.boot_id.len > 0) u.boot_id else boot, "\n");
        try g.print("U_RELOAD={d}\n", .{@intFromBool(u.reload)});
        var lines: std.ArrayList(u8) = .empty;
        for (u.left) |l| try lines.print(g.a, "{s}\n", .{l});
        try g.assign("U_LEFT", lines.items, "\n");
        var n: usize = 0;
        for (u.acts) |x| {
            if (!unitName(x.unit)) continue;
            try g.print("ua_{d}() {{ UV={s} UT={d} UA={d} UP={s} UN=", .{ n, x.verb, @intFromBool(x.runtime), @intFromBool(x.any_boot or x.was_up), if (x.pre) "pre" else "post" });
            try g.q(x.unit);
            try g.w(" UR=");
            try g.q(x.reason);
            var hl: std.ArrayList(u8) = .empty;
            for (x.had_only) |l| try hl.print(g.a, "{s}\n", .{l});
            var wl: std.ArrayList(u8) = .empty;
            for (x.want_only) |l| try wl.print(g.a, "{s}\n", .{l});
            try g.w(" UH=");
            try g.q(hl.items);
            try g.w(" UW=");
            try g.q(wl.items);
            var al: std.ArrayList(u8) = .empty;
            for (x.want) |l| try al.print(g.a, "{s}\n", .{l});
            try g.w(" UK=");
            try g.q(al.items);
            try g.w("; }\n");
            n += 1;
        }
        try g.print("NUA={d}\n", .{n});
    }

    fn sysctl(g: *Gen) !void {
        const sc = g.o.sysctl orelse Sysctl{};
        for (sc.acts, 0..) |x, n| {
            try g.print("sc_{d}() {{ SR=", .{n});
            try g.q(x.rel);
            try g.w(" SK=");
            try g.q(x.key);
            try g.w(" SW=");
            try g.q(x.want);
            try g.w(" SE=");
            try g.q(x.end orelse "");
            try g.print(" SN={d} SX={d} SY=", .{ @intFromBool(x.end != null), @intFromBool(x.external) });
            try g.q(x.reason);
            try g.w("; }\n");
        }
        try g.print("NSC={d}\n", .{sc.acts.len});
        for (sc.left, 0..) |l, n| {
            try g.print("scl_{d}() {{ SR=", .{n});
            try g.q(l.rel);
            try g.w(" SK=");
            try g.q(l.key);
            try g.w(" SB=");
            try g.q(l.before);
            try g.w(" SY=");
            try g.q(l.why);
            try g.w("; }\n");
        }
        try g.print("NSCL={d}\n", .{sc.left.len});
    }

    fn net(g: *Gen) !void {
        const n = g.o.net orelse Net{};
        try g.assign("NET_WHY", n.why_not, "\n");
        try g.w("net_unknown() {\n\t:\n");
        if (n.unknown.len > 0) {
            var l: std.ArrayList(u8) = .empty;
            for (n.unknown[0..@min(n.unknown.len, 8)], 0..) |k, i| try l.print(g.a, "{s}{s}", .{ if (i > 0) ", " else "", k });
            if (n.unknown.len > 8) try l.print(g.a, " and {d} more", .{n.unknown.len - 8});
            try g.w("\tsay \"$1\"");
            try g.q(try std.fmt.allocPrint(g.a, "network: {s}: left: what the session left running may have changed this, and the state at the session's end is not known", .{l.items}));
            try g.w("\n\treturn 1\n");
        }
        try g.w("}\n");
        for (n.groups, 0..) |x, i| {
            try g.print("ng_{d}() {{ NK=", .{i});
            try g.q(x.kind);
            try g.w(" NLB=");
            try g.q(x.label);
            for (0..4) |k| {
                try g.print(" NA{d}=", .{k + 1});
                try g.q(if (k < x.args.len) x.args[k] else "");
            }
            try g.w(" NS=");
            try g.q(x.s);
            try g.w(" NE=");
            try g.q(x.e);
            try g.w(" NC=");
            try g.q(x.cannot);
            try g.w(" NG_ALSO=");
            try g.q(if (x.also.len > 0) try std.fmt.allocPrint(g.a, ALSO, .{x.also}) else "");
            if (x.dep) |d| try g.print(" ND={d}", .{d}) else try g.w(" ND=");
            try g.w("; }\n");
        }
        try g.print("NNG={d}\n", .{n.groups.len});
        for (n.acts, 0..) |x, i| {
            try g.print("na_{d}() {{ NG='", .{i});
            for (x.groups, 0..) |gi, k| try g.print("{s}{d}", .{ if (k > 0) " " else "", gi });
            try g.w("' NAL=");
            try g.q(x.label);
            try g.w(" NT=");
            try g.q(x.tool);
            // The arguments, quoted, for `eval "set -- $NV"`.
            var v: std.ArrayList(u8) = .empty;
            for (x.args, 0..) |arg, k| {
                if (k > 0) try v.append(g.a, ' ');
                try qInto(&v, g.a, arg);
            }
            try g.w(" NV=");
            try g.q(v.items);
            try g.print(" NI={d} NQ=", .{@intFromBool(x.input.len > 0)});
            try g.q(x.needs);
            if (x.fallback) |f| try g.print(" NF={d}", .{f}) else try g.w(" NF=");
            try g.w(" NM=");
            try g.q(x.limit);
            try g.print(" NO={d}; }}\n", .{@intFromBool(x.only_fallback)});
        }
        try g.print("NNA={d}\n", .{n.acts.len});
    }

    /// "trace, root, started 2026-12-10 19:18:42 UTC"
    fn title(g: *Gen) ![]const u8 {
        const m = g.m;
        const kind = Value.str(m.meta.get("kind")) orelse "session";
        const user = if (m.meta.get("user")) |u| Value.str(u.get("name")) orelse "?" else "?";
        var tb: [64]u8 = undefined;
        const started = if (Value.str(m.meta.get("start"))) |st| planmod.localTs(&tb, &tz.Zone.utc, st) else "?";
        return std.fmt.allocPrint(g.a, "{s}, {s}, started {s}", .{ kind, user, started });
    }

    fn data(g: *Gen) !void {
        const m = g.m;
        const p = g.p;
        const txid = Value.str(m.meta.get("txid")) orelse "?";
        try g.assign("TX", txid, "\n");
        try g.assign("SHORT", @import("../supervisor/control.zig").shortId(txid), "\n");
        try g.assign("TITLE", try g.title(), "\n");
        try g.assign("STATE_DIR", m.state_dir, "\n");
        try g.assign("BLOBS", g.o.blobs, "\n");
        // `--to`: the checkpoint this script goes back to (empty: the
        // session's start), and every checkpoint, for --to N|LABEL.
        if (checkpointOf(m)) |c| {
            try g.print("TO_N={d}\n", .{c.n});
            try g.assign("TO_SHOW", try std.fmt.allocPrint(g.a, " {s}", .{try checkpointText(g.a, c)}), "\n");
            try g.assign("TO_AT", try std.fmt.allocPrint(g.a, " to checkpoint {d}", .{c.n}), "\n");
        } else try g.w("TO_N= TO_SHOW= TO_AT=\n");
        var cpns: std.ArrayList(u8) = .empty;
        for (m.checkpoints.items) |c| {
            if (cpns.items.len > 0) try cpns.append(g.a, ' ');
            try cpns.print(g.a, "{d}", .{c.n});
        }
        try g.assign("CPNS", cpns.items, "\n");
        for (m.checkpoints.items) |c| {
            try g.print("cp_{d}() {{ CPL=", .{c.n});
            try g.q(c.label);
            try g.w("; }\n");
        }
        try g.assign("REFUSED", "", "\n");
        try g.packages();
        try g.units();
        try g.sysctl();
        try g.net();
        // New entries made outside the session that it leaves (not
        // attributed): a directory holding one says so.
        try g.w("outside_new() {\n\tcase $1 in\n");
        var on: std.ArrayList([]const u8) = .empty;
        var oi = m.outside_new.keyIterator();
        while (oi.next()) |k| try on.append(g.a, k.*);
        std.mem.sort([]const u8, on.items, {}, struct {
            fn lt(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.order(u8, x, y) == .lt;
            }
        }.lt);
        for (on.items) |x| {
            try g.w("\t");
            try g.q(x);
            try g.w(") return 0 ;;\n");
        }
        try g.w("\tesac\n\treturn 1\n}\n");
        try g.w("strays() {\n");
        for (m.objs.items) |o| if (o.stray) {
            try g.w("\tstray ");
            try g.q(o.original_path);
            try g.w("\n");
        };
        try g.w("\treturn 0\n}\n");
        try g.print("NSTEPS={d}\n", .{p.steps.len});
        try g.print("HAS_FINAL={d}\n", .{@intFromBool(m.has_final)});
        // The last event (case 4 of the session's end), ns, and with the
        // ctime window added: a change after that is after it.
        const last_ns: i64 = if (m.has_final) 0 else @max(1, (vmodel.parseTsMs((g.o.whole orelse m).last_ts) orelse 0) * 1_000_000);
        try g.print("LAST_NS={d}\n", .{last_ns});
        try g.assign("LAST_THR", try statTimeNs(g.a, last_ns + g.o.window_ns), "\nCT_THR=\n");
        try g.print("CT_WIN_NS={d}\n", .{g.o.window_ns});
        try g.judged();
        var times: std.ArrayList(u8) = .empty;
        for (p.steps, 0..) |s, i| if (s.kind == .times) {
            if (times.items.len > 0) try times.append(g.a, ' ');
            try times.print(g.a, "{d}", .{i});
        };
        try g.assign("TIMES_STEPS", times.items, "\n");
        // Objects a step compares with what the session left (exec.Run
        // compared), and those of them whose `final` event counts a change
        // after its last event on them as the session's, for a session that
        // left processes.
        const cmp = try g.p.compared(g.a, m);
        var cs: std.ArrayList(u8) = .empty;
        var ls: std.ArrayList(u8) = .empty;
        const own = try endstate.ownLast(g.a, m);
        const left_any = (g.o.whole orelse m).left != null;
        for (m.objs.items, 0..) |*ob, o| if (cmp[o]) {
            try cs.print(g.a, "{s}{d}", .{ if (cs.items.len > 0) " " else "", o });
            if (!m.has_final or !left_any or ob.final_of != null) continue;
            const t = event.parseTime(Value.str((ob.final orelse continue).get("ctime")) orelse continue) orelse continue;
            if (t.sec * std.time.ns_per_s + t.nsec > own[o] + g.o.window_ns) try ls.print(g.a, "{s}{d}", .{ if (ls.items.len > 0) " " else "", o });
        };
        try g.assign("CMPOBJS", cs.items, "\n");
        try g.assign("LATEOBJS", ls.items, "\n");
        try g.assign("RECDIRS", try g.recDirs(), "\n");
        // Objects the plan puts back (verify); a_O has where.
        var starts: std.ArrayList(u8) = .empty;
        for (p.start, 0..) |sp, o| if (sp != null) {
            if (starts.items.len > 0) try starts.append(g.a, ' ');
            try starts.print(g.a, "{d}", .{o});
        };
        try g.assign("STARTS", starts.items, "\n");
        // (A rollback's own log may hold half a line: a crash cut it, the next run went on.)
        const lost = if (std.mem.eql(u8, Value.str(m.meta.get("kind")) orelse "", "rollback")) 0 else m.bad_lines;
        try g.print("NANN={d}\nSTAYS={d}\n", .{ p.start.len, @intFromBool(p.stays or lost > 0) });

        var left: std.ArrayList(u8) = .empty;
        try planmod.tail(&left, g.a, m, p, true, &tz.Zone.utc);
        if (lost > 0) try left.print(g.a, "the session's log is damaged ({d} line{s}): what it says there is not known, and not put back\n", .{ lost, if (lost == 1) "" else "s" });
        try g.w("\n# What the rollback leaves as it is (printed when it runs).\nleft() {\n");
        var li = std.mem.splitScalar(u8, std.mem.trimEnd(u8, left.items, "\n"), '\n');
        var any = false;
        while (li.next()) |line| {
            if (line.len == 0) continue;
            try g.w("\tsay ");
            try g.q(line);
            try g.w("\n");
            any = true;
        }
        if (!any) try g.w("\t:\n");
        try g.w("}\n");

        try g.w(
            \\
            \\# ------------------------------------------------------------ steps
            \\# s_N sets step N's data (functions, not variables: dash looks
            \\# variables up in a small hash table, and every program it starts
            \\# walks all of them): JK kind, JP path, JF the other path (move:
            \\# from), JO object, JX the session's object it displaces, JY the
            \\# other object (exchange), JG flags (16 immutable, 32 append-only),
            \\# JPD the directory object at JP's parent when the session ended,
            \\# JRF why it must not run, JLC why only --force runs it (plan.lastCopies), JE where the session left the directory
            \\# (times), JNM 1 on an object's first move back when no step
            \\# restores it (changes after the session are reported), JUN how many
            \\# names of JO an unlink and later steps take, JUL 1 if it never
            \\# takes the last one (Step.unnamed), JNA 1 if a
            \\# later step moves the name (nw_N: where to), JD how it is
            \\# printed. ov_N: how the step changes the
            \\# plan's view of a path (pass 1).
            \\
        );
        const takes = try g.a.alloc(u32, m.objs.items.len);
        @memset(takes, 0);
        g.going = try g.a.alloc(u32, p.steps.len);
        var k = p.steps.len;
        while (k > 0) {
            k -= 1;
            const s = p.steps[k];
            if (s.kind == .remove or s.kind == .unlink) takes[s.obj] += 1;
            g.going[k] = takes[s.obj];
        }
        for (p.steps, try planmod.lastCopies(g.a, g.m, p.steps), 0..) |s, copy, i| {
            try g.next();
            try g.step(i, s, copy);
        }
        try g.indexes();

        try g.w(
            \\
            \\# ------------------------------------------------------------ objects
            \\# o_N: OEXT the e_K of a package file from a kept .deb (D24); OK kind;
            \\# OR 1 if its original state is recorded: OMODE OUID OGID
            \\# OSHA OSIZE ONL (link count) OLINK, OXA its xattrs (name=base64, sorted; OXAR 1 if
            \\# recorded, OXAN the names, OXAU names not readable then), OFL its
            \\# flags (lsattr letters; OFLR 1 if recorded), OPROJ, OAT/OMT atime and
            \\# mtime (epoch, for touch), OMTS the mtime as `stat -c %y` prints it;
            \\# OTAT/OTMT/OTMTS the times to put back (directories: the earliest
            \\# record); OFLM the flag letters compared with the original. IINO IMNT
            \\# IBT IGEN its identity; OKEY its key in end_state (OKY as in a
            \\# variable's name), OREF whose `final` event it has (ORV: the same),
            \\# OEP where the session left it. FS 1 if its state at session end is recorded:
            \\# FK FMODE FUID FGID FSHA FSIZE FLINK FXAH (xattrs hash) FFLR FFL
            \\# FPROJ FMTS FCTS; FFLM the flag letters compared with it.
            \\
        );
        try g.objects();
        try g.w("\n");
    }

    fn step(g: *Gen, i: usize, s: Step, copy: ?[]const u8) !void {
        const m = g.m;
        try g.print("\n# {d}: undoes seq {d}, step {d}", .{ i, s.of, s.step });
        const label = m.stepLabel(s.step);
        if (label.len > 0) {
            var t: std.ArrayList(u8) = .empty;
            try oneLine(&t, g.t, label, 100);
            try g.print(" ({s})", .{t.items});
        }
        try g.w("\n");
        try g.print("s_{d}() {{ JK={s} ", .{ i, @tagName(s.kind) });
        try g.assign("JP", s.path, " ");
        try g.assign("JF", s.from orelse "", " ");
        try g.print("JO={d} ", .{s.obj});
        if (s.displaces) |x| try g.print("JX={d} ", .{x}) else try g.w("JX= ");
        if (s.other) |x| try g.print("JY={d} ", .{x}) else try g.w("JY= ");
        try g.print("JG={d} ", .{s.flags});
        // Hard links (link_src, sib_src, links_report), for a file that
        // had several names: the other steps putting its names back
        // (JLS: their directories are searched for the original inode),
        // the earlier ones (JSB: a name put back already), and whether
        // this is the first (JLF) with the rest (JLG).
        {
            const li = try g.linkIndex();
            const l = li.others(m, g.p, i);
            var sb: std.ArrayList(u8) = .empty;
            var ls: std.ArrayList(u8) = .empty;
            var lg: std.ArrayList(u8) = .empty;
            for (l) |j| {
                if (j == i) continue;
                try ls.print(g.t, "{s}{d}", .{ if (ls.items.len > 0) " " else "", j });
                if (j < i) try sb.print(g.t, "{s}{d}", .{ if (sb.items.len > 0) " " else "", j });
                if (l[0] == i) try lg.print(g.t, "{s}{d}", .{ if (lg.items.len > 0) " " else "", j });
            }
            const first = l.len > 0 and l[0] == i;
            try g.print("JSB='{s}' JLS='{s}' JLF={d} JLG='{s}' ", .{ sb.items, ls.items, @intFromBool(first), lg.items });
            // The names the log knows of it, if the session changed it (JLK).
            if (first) if (m.obj(s.obj).touched and !m.obj(s.obj).stray) try g.print("JLK={d} ", .{g.p.known[s.obj]}) else try g.w("JLK= ");
        }
        if (parentAtEnd(m, s)) |d| try g.print("JPD={d}\n\t", .{d}) else try g.w("JPD=\n\t");
        try g.assign("JRF", s.refused orelse "", " ");
        if (s.link) |p| try g.assign("JLN", p, " ");
        if (copy) |why| try g.assign("JLC", why, " ");
        const end = if (s.kind == .times) (try g.endPaths())[s.obj] orelse "" else "";
        try g.assign("JE", end, " ");
        try g.print("JNM={d} ", .{@intFromBool(s.moved_only)});
        if (s.kind == .unlink) try g.print("JUN={d} JUL={d} ", .{ g.going[i], @intFromBool(s.unnamed) });
        // Where the name goes with the moves after this step (now_at).
        var later: std.ArrayList([]const u8) = .empty;
        if (s.kind == .remove or s.kind == .unlink) {
            if (g.moves == null) g.moves = try planmod.Moves.init(g.a, g.p.steps);
            var cur = s.path;
            var at = i;
            while (g.moves.?.next(cur, at)) |j| {
                at = j;
                cur = try planmod.Moves.after(g.t, g.p.steps[j], cur);
                try later.append(g.t, cur);
            }
        }
        try g.print("JNA={d}\n\t", .{@intFromBool(later.items.len > 0)});
        var d: std.ArrayList(u8) = .empty;
        try planmod.stepLine(&d, g.t, s);
        // One line in the output: control characters as '?'.
        for (d.items) |*c| if (c.* < 0x20 or c.* == 0x7f) {
            c.* = '?';
        };
        try g.assign("JD", d.items, "; }\n");
        if (later.items.len > 0) {
            try g.print("nw_{d}() {{ ", .{i});
            for (later.items, 0..) |dest, k| {
                if (k > 0) try g.w(" || ");
                try g.print("now_at {d} ", .{i});
                try g.q(dest);
            }
            try g.w("; }\n");
        }
        try g.print("ov_{d}() {{ ", .{i});
        switch (s.kind) {
            .restore => {
                try g.w("case $RP in ");
                try g.q(s.path);
                try g.print(") R=virt RO={d} ;; esac; ", .{s.obj});
            },
            .recreate, .replace => {
                try g.w("case $RP in ");
                try g.q(s.path);
                try g.print(") R=virt RO={d} ;; ", .{s.obj});
                try g.q(s.path);
                try g.w("/*) R=absent ;; esac; ");
            },
            .move => {
                // Back through the move: what is at its destination now was
                // at its source; its source is empty.
                try g.w("case $RP in ");
                try g.atOrBeneath(s.path);
                try g.w(") RP=");
                try g.q(s.from.?);
                try g.w("${RP#");
                try g.q(s.path);
                try g.w("} ;; ");
                try g.atOrBeneath(s.from.?);
                try g.w(") R=absent ;; esac; ");
            },
            .exchange => {
                // What will be at P is at XA_i now (F, or P itself when an
                // interrupted run got that far), what will be at F at XB_i
                // (P, or the temp name); chk_exchange sets them.
                try g.w("case $RP in ");
                try g.atOrBeneath(s.path);
                try g.print(") RP=$XA_{d}${{RP#", .{i});
                try g.q(s.path);
                try g.w("} ;; ");
                try g.atOrBeneath(s.from.?);
                try g.print(") RP=$XB_{d}${{RP#", .{i});
                try g.q(s.from.?);
                try g.w("} ;; esac; ");
            },
            .remove, .unlink => {
                try g.w("case $RP in ");
                try g.atOrBeneath(s.path);
                try g.w(") R=absent ;; esac; ");
            },
            .keep, .unflag, .flag, .times => try g.w(": ; "),
        }
        try g.w("}\n");
    }

    /// The plan scans the library would otherwise repeat per step, done
    /// here once, so the script's work grows linearly with the plan. i_N
    /// sets, for step N:
    ///   JRL  earlier steps whose overlay (ov_J) can change a path step N
    ///        looks up in the check pass, most recent first;
    ///   JLP  later steps that put an object at JP (later_put_holds);
    ///   JLD  the last later step that moves or removes JO (later_done); none
    ///        if the plan leaves JO at JP, `-` if that is not JST (at_start);
    ///   JEP  remove/unlink: earlier steps that put JO at JP (earlier_put_copy);
    ///   JFB  earlier steps that put an object beneath JP (foreign_entry).
    /// a_O sets, for object O: JST its path when the session started (empty
    /// if none), JSA the objects the plan puts back at an ancestor of it
    /// (at_start), nearest first, JIB the steps at it (is_back).
    /// TD_I: the distinct directories of the steps' paths (clean_temps).
    fn indexes(g: *Gen) !void {
        const a = g.a;
        const steps = g.p.steps;
        var x = try Index.init(a, steps);
        // Per object, its last move, exchange, remove or unlink (lastLater).
        var last_mv: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        for (steps, 0..) |st, j| switch (st.kind) {
            .move, .exchange, .remove, .unlink => try last_mv.put(a, st.obj, j),
            else => {},
        };
        try g.w(
            \\
            \\# ------------------------------------------------------------ indexes
            \\# Plan scans done by the generator (see script.zig, indexes): i_N
            \\# per step (JRL JLP JLD JEP JFB), a_O per object (JST JSA JIB).
            \\
        );
        // What a step's lists need is gone at the next step.
        x.a = g.t;
        for (steps, 0..) |s, n| {
            try g.next();
            // JRL: every path the checks of step N look up.
            var set: std.AutoArrayHashMapUnmanaged(usize, void) = .empty;
            var seen: [2]std.StringHashMapUnmanaged(usize) = @splat(.empty);
            try x.closure(s.path, n, &set, &seen, false);
            if (s.from) |f| try x.closure(f, n, &set, &seen, false);
            // The source of a link: a move of an earlier step would hide it.
            if (s.link) |l| try x.closure(l, n, &set, &seen, false);
            if (std.fs.path.dirname(s.path)) |d| try x.closure(d, n, &set, &seen, false);
            if (s.kind == .exchange) try x.closure(try xchgTemp(g.t, s.path, n), n, &set, &seen, false);
            const later: ?usize = if (last_mv.get(s.obj)) |j| (if (j > n and !g.p.ends(s.path, s.obj)) j else null) else null;
            if (later) |j| try x.closure(steps[j].path, n, &set, &seen, false);
            for ([2]?u32{ s.obj, s.other }) |oo| if (oo) |o| {
                if (o < g.p.start.len) if (g.p.start[o]) |sp| try x.closure(sp, n, &set, &seen, false);
                for (try g.startAncestors(o)) |o2| try x.closure(g.p.start[o2].?, n, &set, &seen, false);
            };
            // Entries of P, whatever their names (foreign_entry).
            try x.closure(s.path, n, &set, &seen, true);
            const rl = set.keys();
            std.mem.sort(usize, rl, {}, std.sort.desc(usize));
            try g.print("i_{d}() {{ JRL='", .{n});
            for (rl, 0..) |j, k| try g.print("{s}{d}", .{ if (k == 0) "" else " ", j });
            try g.w("'");

            try g.w(" JLP='");
            var first = true;
            for (x.at(s.path)) |j| if (j > n and std.mem.eql(u8, steps[j].path, s.path)) switch (steps[j].kind) {
                .recreate, .replace, .move, .exchange => {
                    try g.print("{s}{d}", .{ if (first) "" else " ", j });
                    first = false;
                },
                else => {},
            };
            try g.w("'");
            const own = for ([2]?u32{ s.obj, s.other }, [2]?[]const u8{ s.path, s.from }) |oo, pp| {
                const o = oo orelse continue;
                const p = pp orelse continue;
                if (g.p.ends(p, o)) if (g.p.start[o]) |sp| if (!std.mem.eql(u8, p, sp)) break true;
            } else false;
            if (later) |j| try g.print(" JLD={d}", .{j}) else try g.w(if (own) " JLD=-" else " JLD=");

            try g.w(" JEP='");
            first = true;
            if (s.kind == .remove or s.kind == .unlink) {
                for (x.at(s.path)) |j| if (j < n and steps[j].obj == s.obj and std.mem.eql(u8, steps[j].path, s.path)) switch (steps[j].kind) {
                    .restore, .recreate, .replace, .move => {
                        try g.print("{s}{d}", .{ if (first) "" else " ", j });
                        first = false;
                    },
                    else => {},
                };
            }
            try g.w("'");

            try g.w(" JFB='");
            first = true;
            for (x.beneath(s.path)) |j| if (j < n) switch (steps[j].kind) {
                .restore, .recreate, .replace, .move => {
                    try g.print("{s}{d}", .{ if (first) "" else " ", j });
                    first = false;
                },
                else => {},
            };
            try g.w("'; }\n");
        }
        // Per object: a_O.
        for (g.p.start, 0..) |sp, o| {
            try g.next();
            const path = sp orelse {
                try g.print("a_{d}() {{ JST= JSA= JIB=; }}\n", .{o});
                continue;
            };
            try g.print("a_{d}() {{ ", .{o});
            try g.assign("JST", path, " JSA='");
            for (try g.startAncestors(@intCast(o)), 0..) |o2, k| try g.print("{s}{d}", .{ if (k == 0) "" else " ", o2 });
            try g.w("' JIB='");
            for (x.at(path), 0..) |j, k| try g.print("{s}{d}", .{ if (k == 0) "" else " ", j });
            try g.w("'; }\n");
        }

        // TD_I: distinct directories, in step order.
        var dirs: std.StringArrayHashMapUnmanaged(void) = .empty;
        for (steps) |s| try dirs.put(a, std.fs.path.dirname(s.path) orelse "/", {});
        for (dirs.keys(), 0..) |d, i| {
            var buf: [24]u8 = undefined;
            try g.assign(try std.fmt.bufPrint(&buf, "TD_{d}", .{i}), d, "\n");
        }
        try g.print("NTD={d}\n", .{dirs.count()});
    }

    /// Objects whose start path is a proper ancestor of o's, nearest first.
    fn startAncestors(g: *Gen, o: u32) ![]const u32 {
        if (o >= g.p.start.len) return &.{};
        const sp = g.p.start[o] orelse return &.{};
        if (g.starts_at == null) {
            var m: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty;
            for (g.p.start, 0..) |sp2, o2| if (sp2) |q2| {
                const e = try m.getOrPut(g.a, q2);
                if (!e.found_existing) e.value_ptr.* = .empty;
                try e.value_ptr.append(g.a, @intCast(o2));
            };
            g.starts_at = m;
        }
        var out: std.ArrayList(u32) = .empty;
        var d = sp;
        while (std.fs.path.dirname(d)) |up| : (d = up) {
            if (g.starts_at.?.get(up)) |l| try out.appendSlice(g.t, l.items);
        }
        return out.items;
    }

    /// For a remove: the object at its directory's name when the session
    /// ended (PD_N; exec.Run.sameDirAsLeft).
    fn parentAtEnd(m: *const model.Model, s: Step) ?u32 {
        if (s.kind != .remove and s.kind != .unlink) return null;
        const d = std.fs.path.dirname(s.path) orelse return null;
        return m.names.get(d);
    }

    /// The case pattern `'P' | 'P'/*` (the caller closes it).
    fn atOrBeneath(g: *Gen, path: []const u8) !void {
        try g.q(path);
        try g.w(" | ");
        try g.q(path);
        try g.w("/*");
    }

    /// Recreated directories (recreate or replace steps), deepest first.
    fn recDirs(g: *Gen) ![]const u8 {
        var idx: std.ArrayList(usize) = .empty;
        for (g.p.steps, 0..) |s, i| {
            if ((s.kind == .recreate or s.kind == .replace or s.kind == .restore) and std.mem.eql(u8, g.m.obj(s.obj).kind, "dir")) try idx.append(g.a, i);
        }
        std.mem.sort(usize, idx.items, g.p, struct {
            fn deeper(p: planmod.Plan, x: usize, y: usize) bool {
                const dx = std.mem.count(u8, p.steps[x].path, "/");
                const dy = std.mem.count(u8, p.steps[y].path, "/");
                if (dx != dy) return dx > dy;
                return x < y;
            }
        }.deeper);
        var t: std.ArrayList(u8) = .empty;
        for (idx.items) |i| {
            if (t.items.len > 0) try t.append(g.a, ' ');
            try t.print(g.a, "{d}", .{i});
        }
        return t.items;
    }

    fn objects(g: *Gen) !void {
        const m = g.m;
        const n = m.objs.items.len;
        // Immutable/append-only bits that unflag and flag steps handle:
        // left out of the comparisons (exec.Run.init).
        const ia_end = try g.a.alloc(u32, n);
        const ia_orig = try g.a.alloc(u32, n);
        @memset(ia_end, 0);
        @memset(ia_orig, 0);
        const used = try g.a.alloc(bool, n);
        @memset(used, false);
        for (g.p.steps) |s| {
            switch (s.kind) {
                .unflag => ia_end[s.obj] |= s.flags,
                .flag => ia_orig[s.obj] |= s.flags,
                else => {},
            }
            used[s.obj] = true;
            if (s.displaces) |x| used[x] = true;
            if (s.other) |x| used[x] = true;
            if (parentAtEnd(m, s)) |x| used[x] = true;
        }
        const paths = try model.endPaths(g.a, m);
        for (0..n) |i| {
            if (!used[i]) continue;
            try g.next();
            try g.object(@intCast(i), ia_orig[i], ia_end[i], paths[i]);
        }
    }

    /// The identity of object `ob` of `m`: IINO IMNT IBT IGEN.
    fn identity(g: *Gen, m: *const model.Model, id: ?[]const u8) !void {
        var ino: []const u8 = "";
        var mnt: []const u8 = "";
        var bt: []const u8 = "";
        var gen: []const u8 = "";
        if (id) |key| {
            var it = std.mem.splitScalar(u8, key, ' ');
            const dev = it.next() orelse "";
            ino = it.next() orelse "";
            const stamp = it.next() orelse "-";
            if (m.meta.get("filesystems")) |fs| if (fs.get(dev)) |e| {
                mnt = Value.str(e.get("mount_point")) orelse "";
            };
            if (std.mem.startsWith(u8, stamp, "g")) {
                gen = stamp[1..];
            } else if (!std.mem.eql(u8, stamp, "-")) bt = try statTimeOf(g.t, stamp);
            // No mount point: the identity cannot be checked.
            if (mnt.len == 0) ino = "";
        }
        try g.assign("IINO", ino, " ");
        try g.assign("IMNT", mnt, " ");
        try g.assign("IBT", bt, " ");
        try g.assign("IGEN", gen, " ");
    }

    /// Without `final` events: L, and every object of the session's whole
    /// log, for `judge` (script.sh).
    fn judged(g: *Gen) !void {
        const all = g.o.whole orelse g.m;
        if (all.left) |l| {
            try g.print("LEFT_RT={d} LEFT_BT={d} ", .{ l.rt_ns, l.bt_ns });
            try g.assign("LEFT_BOOT", l.boot, "\n");
        } else try g.w("LEFT_RT= LEFT_BT= LEFT_BOOT=\n");
        const mc = if (g.m.meta.get("supervisor")) |sv| Value.int(sv.get("max_copy_size")) orelse 256 << 20 else 256 << 20;
        try g.print("MAXHASH={d}\n", .{@max(0, mc)});
        if (g.m.has_final) return g.w("NJ=0\n");
        const paths = try model.endPaths(g.a, all);
        const own = try endstate.ownLast(g.a, all);
        var n: usize = 0;
        for (all.objs.items, 0..) |*ob, i| {
            const key = ob.id orelse continue;
            const p = paths[i] orelse continue;
            try g.next();
            try g.print("j_{d}() {{ ", .{n});
            n += 1;
            try g.assign("JKY", key, " ");
            try g.assign("JKV", try varName(g.t, key), " ");
            try g.assign("JQ", p, " ");
            try g.assign("JA", try model.beforeLastMove(g.t, all, p) orelse "", " ");
            try g.identity(all, key);
            try g.print("JR={d} ", .{@intFromBool(ob.reach)});
            try g.assign("JL", try statTimeNs(g.t, own[i] + g.o.window_ns), " ");
            try g.print("JN={d}; }}\n", .{@intFromBool(pathclass.policy(pathclass.classify(ob.original_path)).restore == .never)});
        }
        try g.print("NJ={d}\n", .{n});
    }

    fn object(g: *Gen, i: u32, ia_orig: u32, ia_end: u32, end_path: ?[]const u8) !void {
        const m = g.m;
        const ob = m.obj(i);
        try g.print("o_{d}() {{\n", .{i});
        // Original state.
        const orig = ob.original;
        // A package file from a kept .deb (D24): the member's content,
        // one name, the rest as recorded.
        if (g.ext_of == null) {
            var mp: std.AutoHashMapUnmanaged(u32, u32) = .empty;
            for (g.p.steps) |st| if (st.ext) |k| try mp.put(g.a, st.obj, k);
            g.ext_of = mp;
        }
        const ext: ?u32 = g.ext_of.?.get(i);
        try g.w("\t");
        if (ext) |k| try g.print("OEXT={d} ", .{k}) else try g.w("OEXT= ");
        if (orig) |r| {
            try g.assign("OK", Value.str(r.get("kind")) orelse ob.kind, " ");
            try g.w("OR=1 ");
            try g.num("OMODE", r.get("mode"));
            try g.num("OUID", r.get("uid"));
            try g.num("OGID", r.get("gid"));
            try g.assign("OSHA", if (ext) |k| g.p.ext[k].sha256 else Value.str(r.get("sha256")) orelse "", " ");
            try g.num("OSIZE", r.get("size"));
            if (ext != null) try g.w("ONL=1 ") else try g.num("ONL", r.get("nlink"));
            try g.print("OPN={d} ", .{(try g.linkIndex()).preNlink(i)});
            try g.assign("OLINK", Value.str(r.get("link")) orelse "", "\n\t");
            try g.xattrs(r);
            try g.flags("OFLR", "OFL", r);
            try g.num("OPROJ", if (r.get("fsx")) |fx| fx.get("projid") else null);
            try g.assign("OAT", try epoch(g.t, Value.str(r.get("atime"))), " ");
            try g.assign("OMT", try epoch(g.t, Value.str(r.get("mtime"))), " ");
            try g.assign("OMTS", try statTimeOf(g.t, Value.str(r.get("mtime"))), "\n\t");
        } else {
            try g.assign("OK", ob.kind, " ");
            try g.w("OR=0 OMODE= OUID= OGID= OSHA= OSIZE= ONL= OPN=1 OLINK=\n\tOXAR=0 OXA= OXAN= OXAU= OFLR=0 OFL= OPROJ= OAT= OMT= OMTS=\n\t");
        }
        const t = ob.origTimes();
        try g.assign("OTAT", try epoch(g.t, if (t) |x| Value.str(x.get("atime")) else null), " ");
        try g.assign("OTMT", try epoch(g.t, if (t) |x| Value.str(x.get("mtime")) else null), " ");
        try g.assign("OTMTS", try statTimeOf(g.t, if (t) |x| Value.str(x.get("mtime")) else null), " ");
        try g.assign("OFLM", try maskWithout(g.t, ia_orig), "\n\t");
        try g.identity(m, ob.id);
        try g.assign("OKEY", ob.id orelse "", " ");
        try g.assign("OKY", if (ob.id) |k| try varName(g.t, k) else "", " ");
        try g.assign("OREF", endstate.ref(ob), " ");
        try g.assign("ORV", try varName(g.t, endstate.ref(ob)), " ");
        try g.assign("OEP", end_path orelse "", "\n\t");
        // State at session end.
        if (ob.final) |f| {
            try g.w(if (ob.final_other) "FS=1 FOT=1 " else "FS=1 FOT=0 ");
            try g.assign("FK", Value.str(f.get("kind")) orelse "file", " ");
            try g.num("FMODE", f.get("mode"));
            try g.num("FUID", f.get("uid"));
            try g.num("FGID", f.get("gid"));
            try g.assign("FSHA", Value.str(f.get("sha256")) orelse "", " ");
            try g.num("FSIZE", f.get("size"));
            try g.assign("FLINK", Value.str(f.get("link")) orelse "", "\n\t");
            try g.assign("FXAH", Value.str(f.get("xattrs_sha256")) orelse "", " ");
            try g.flags("FFLR", "FFL", f);
            try g.num("FPROJ", if (f.get("fsx")) |fx| fx.get("projid") else null);
            try g.assign("FMTS", try statTimeOf(g.t, Value.str(f.get("mtime"))), " ");
            try g.assign("FCTS", try statTimeOf(g.t, Value.str(f.get("ctime"))), " ");
        } else {
            // FNR: its path could not be looked at then.
            try g.assign("FNR", ob.final_unread orelse "", " ");
            try g.w("FS=0 FOT=0 FK= FMODE= FUID= FGID= FSHA= FSIZE= FLINK=\n\tFXAH= FFLR=0 FFL= FPROJ= FMTS= FCTS= ");
        }
        try g.assign("FFLM", try maskWithout(g.t, ia_end), "");
        try g.w("\n}\n");
    }

    fn num(g: *Gen, name: []const u8, v: ?Value) !void {
        if (Value.int(v)) |x| try g.print("{s}={d} ", .{ name, x }) else try g.print("{s}= ", .{name});
    }

    /// OXAR OXA OXAN OXAU of a recorded state.
    fn xattrs(g: *Gen, r: Value) !void {
        const xv = r.get("xattrs") orelse {
            try g.w("OXAR=0 OXA= OXAN= OXAU=\n\t");
            return;
        };
        if (!xv.isObject()) {
            try g.w("OXAR=0 OXA= OXAN= OXAU=\n\t");
            return;
        }
        const unreadable = r.get("xattrs_unreadable");
        const Pair = struct { k: []const u8, v: []const u8 };
        var pairs: std.ArrayList(Pair) = .empty;
        var xs = jsonread.Fields.of(xv);
        while (xs.next()) |f| {
            if (unreadable) |u| if (u.isObject() and u.get(f.key) != null) continue;
            try pairs.append(g.t, .{ .k = f.key, .v = Value.str(f.value) orelse "" });
        }
        std.mem.sort(Pair, pairs.items, {}, struct {
            fn lt(_: void, x: Pair, y: Pair) bool {
                return std.mem.order(u8, x.k, y.k) == .lt;
            }
        }.lt);
        var lines: std.ArrayList(u8) = .empty;
        var names: std.ArrayList(u8) = .empty;
        for (pairs.items, 0..) |x, k| {
            if (k > 0) {
                try lines.append(g.t, '\n');
                try names.append(g.t, '\n');
            }
            try lines.print(g.t, "{s}={s}", .{ x.k, x.v });
            try names.appendSlice(g.t, x.k);
        }
        var un: std.ArrayList(u8) = .empty;
        if (unreadable) |u| if (u.isObject()) {
            var us = jsonread.Fields.of(u);
            while (us.next()) |f| {
                if (un.items.len > 0) try un.append(g.t, '\n');
                try un.appendSlice(g.t, f.key);
            }
        };
        try g.w("OXAR=1 ");
        try g.assign("OXA", lines.items, " ");
        try g.assign("OXAN", names.items, " ");
        try g.assign("OXAU", un.items, "\n\t");
    }

    fn flags(g: *Gen, rec_name: []const u8, name: []const u8, r: Value) !void {
        if (Value.int(r.get("flags"))) |f| {
            try g.print("{s}=1 ", .{rec_name});
            try g.assign(name, try letters(g.t, @intCast(f)), " ");
        } else try g.print("{s}=0 {s}= ", .{ rec_name, name });
    }
};

/// The temp name step n's exchange goes through (script.sh xchg_temp).
pub fn xchgTemp(a: std.mem.Allocator, path: []const u8, n: usize) ![]const u8 {
    const d = std.fs.path.dirname(path) orelse "";
    return std.fmt.allocPrint(a, "{s}/.hostgraph-rb-xchg-{d}", .{ d, n });
}


fn atOrBeneath(x: []const u8, p: []const u8) bool {
    return std.mem.startsWith(u8, x, p) and (x.len == p.len or x[p.len] == '/');
}

/// Steps by path (P or F), for the indexes.
const Index = struct {
    a: std.mem.Allocator,
    steps: []const Step,
    by_path: std.StringHashMapUnmanaged(std.ArrayList(usize)) = .empty,
    /// (path, step) for every P and F, sorted by path: ranges beneath a dir.
    sorted: []const Entry = &.{},

    const Entry = struct { path: []const u8, step: usize };

    fn init(a: std.mem.Allocator, steps: []const Step) !Index {
        var x = Index{ .a = a, .steps = steps };
        var all: std.ArrayList(Entry) = .empty;
        for (steps, 0..) |s, j| {
            const ps = [2]?[]const u8{ s.path, s.from };
            for (ps) |pp| if (pp) |path| {
                const e = try x.by_path.getOrPut(a, path);
                if (!e.found_existing) e.value_ptr.* = .empty;
                const l = e.value_ptr;
                if (l.items.len == 0 or l.items[l.items.len - 1] != j) try l.append(a, j);
                try all.append(a, .{ .path = path, .step = j });
            };
        }
        std.mem.sort(Entry, all.items, {}, struct {
            fn lt(_: void, u: Entry, v: Entry) bool {
                return std.mem.order(u8, u.path, v.path) == .lt;
            }
        }.lt);
        x.sorted = all.items;
        return x;
    }

    /// Steps whose P or F is `path`, ascending.
    fn at(x: *const Index, path: []const u8) []const usize {
        return if (x.by_path.get(path)) |l| l.items else &.{};
    }

    /// Steps whose P or F is strictly beneath `dir` (may repeat).
    fn beneath(x: *const Index, dir: []const u8) []const usize {
        const pre = std.fmt.allocPrint(x.a, "{s}/", .{dir}) catch return &.{};
        var lo: usize = 0;
        var hi: usize = x.sorted.len;
        while (lo < hi) {
            const mid = (lo + hi) / 2;
            if (std.mem.order(u8, x.sorted[mid].path, pre) == .lt) lo = mid + 1 else hi = mid;
        }
        var out: std.ArrayList(usize) = .empty;
        var k = lo;
        while (k < x.sorted.len and std.mem.startsWith(u8, x.sorted[k].path, pre)) : (k += 1) out.append(x.a, x.sorted[k].step) catch return out.items;
        return out.items;
    }

    /// Every step before n whose overlay can change `path`, following the
    /// renames back (a move's destination resolves to its source, an
    /// exchange's sides to each other or the temp name), into `set`; with
    /// `below`, those that can change a path strictly beneath it (names
    /// known only when the script runs). `seen` (by `below`) skips a path
    /// already explored with at least that bound.
    fn closure(x: *Index, path: []const u8, n: usize, set: *std.AutoArrayHashMapUnmanaged(usize, void), seen: *[2]std.StringHashMapUnmanaged(usize), below: bool) !void {
        const e = try seen[@intFromBool(below)].getOrPut(x.a, path);
        if (e.found_existing and e.value_ptr.* >= n) return;
        e.value_ptr.* = n;
        if (below) for (x.beneath(path)) |j| if (j < n) {
            try x.closure(x.steps[j].path, n, set, seen, false);
            if (x.steps[j].from) |f| try x.closure(f, n, set, seen, false);
        };
        var d: ?[]const u8 = path;
        while (d) |anc| : (d = std.fs.path.dirname(anc)) {
            for (x.at(anc)) |j| {
                if (j >= n) break;
                try set.put(x.a, j, {});
                const s = x.steps[j];
                if (s.kind != .move and s.kind != .exchange) continue;
                const t = if (s.kind == .exchange) try xchgTemp(x.a, s.path, j) else "";
                for ([2][2][]const u8{ .{ s.path, s.from.? }, .{ s.from.?, s.path } }, 0..) |side, k| {
                    if (k == 1 and s.kind == .move or !atOrBeneath(path, side[0])) continue;
                    for ([2][]const u8{ side[1], t }) |was| if (was.len > 0)
                        try x.closure(try std.mem.concat(x.a, u8, &.{ was, path[side[0].len..] }), j, set, seen, below);
                }
            }
        }
    }
};

/// `s` single-quoted for sh (any bytes but NUL).
fn qInto(out: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) !void {
    try out.append(a, '\'');
    for (s) |c| {
        if (c == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, c);
    }
    try out.append(a, '\'');
}

const letters = endstate.letters;

/// FLMASK (script.sh) without the bits in `ia` (16 i, 32 a).
fn maskWithout(a: std.mem.Allocator, ia: u32) ![]const u8 {
    return letters(a, 0x380FF & ~ia);
}

/// A recorded time ("sec.nsec", as statx gives it: nsec counts forward
/// from sec, also before 1970) as `touch -d @...` takes it.
fn epoch(a: std.mem.Allocator, s: ?[]const u8) ![]const u8 {
    const t = event.parseTime(s orelse return "") orelse return "";
    if (t.sec < 0 and t.nsec > 0) return std.fmt.allocPrint(a, "-{d}.{d:0>9}", .{ -t.sec - 1, 1_000_000_000 - t.nsec });
    return std.fmt.allocPrint(a, "{d}.{d:0>9}", .{ t.sec, t.nsec });
}

fn statTimeNs(a: std.mem.Allocator, ns: i64) ![]const u8 {
    return statTime(a, @divFloor(ns, std.time.ns_per_s), @intCast(@mod(ns, std.time.ns_per_s)));
}

/// `s` as part of a shell variable's name (script.sh es_read's `y`).
fn varName(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    const o = try a.dupe(u8, s);
    for (o) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
        c.* = '_';
    };
    return o;
}

fn statTimeOf(a: std.mem.Allocator, s: ?[]const u8) ![]const u8 {
    const t = event.parseTime(s orelse return "") orelse return "";
    return statTime(a, t.sec, t.nsec);
}

pub const statTime = endstate.statTime;

/// `s` on one line (line breaks as "; ", control characters as "?").
fn oneLine(out: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8, max: usize) !void {
    for (s, 0..) |c, i| {
        if (i >= max) return out.appendSlice(a, "...");
        if (c == '\n') {
            if (i + 1 < s.len) try out.appendSlice(a, "; ");
        } else if (c < 0x20 or c == 0x7f) try out.append(a, '?') else try out.append(a, c);
    }
}

// ------------------------------------------------------------------ tests

test statTime {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("2020-09-13 12:26:40.123456789 +0000", try statTime(a, 1600000000, 123456789));
    try t.expectEqualStrings("1970-01-01 00:00:00.000000000 +0000", try statTime(a, 0, 0));
    try t.expectEqualStrings("1969-12-31 23:59:58.500000000 +0000", try statTime(a, -2, 500000000));
    try t.expectEqualStrings("2000-02-29 23:59:59.000000001 +0000", try statTime(a, 951868799, 1));
    try t.expectEqualStrings("2026-12-10 19:13:22.906130477 +0000", try statTime(a, 1796930002, 906130477));
    try t.expectEqualStrings("-1.500000000", try epoch(a, "-2.500000000"));
    try t.expectEqualStrings("5.000000001", try epoch(a, "5.000000001"));
    try t.expectEqualStrings("", try epoch(a, null));
}

test "flag letters" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("ADSTacdistu", try maskWithout(a, 0));
    try t.expectEqualStrings("ADSTcdstu", try maskWithout(a, 0x30));
    try t.expectEqualStrings("ai", try letters(a, 0x30 | 0x80000)); // extents ('e') is not compared
}

test "render: data, overlay functions and quoting" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = model.TestLog{ .a = a };
    // Session: mv "/e/it's" /e/n (a pre-session file with a quote in its
    // name), write /e/g, mkdir /e/new.
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/it's\",\"to\":\"/e/n\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "aa") }));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"write\",\"path\":\"/e/g\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(2, "file"), try l.before(2, "file", "bb") }));
    try l.ev(3, "\"op\":\"mkdir\",\"path\":\"/e/new\",\"before\":null,\"after\":null");
    try l.ev(3, try std.fmt.allocPrint(a, "\"op\":\"identity\",\"path\":\"/e/new\",\"of\":2,\"id\":{s},\"before\":null,\"after\":null", .{try l.id(3, "dir")}));
    try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"/e/g\",\"id\":{s},\"state\":{{\"kind\":\"file\",\"mode\":420,\"uid\":0,\"gid\":0,\"size\":1,\"sha256\":\"cc\",\"mtime\":\"7.000000000\",\"ctime\":\"8.000000000\",\"flags\":524304}},\"before\":null,\"after\":null", .{try l.id(2, "file")}));
    try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"/e/n\",\"id\":{s},\"state\":{{\"kind\":\"file\",\"sha256\":\"aa\"}},\"before\":null,\"after\":null", .{try l.id(1, "file")}));
    try l.ev(0, try std.fmt.allocPrint(a, "\"op\":\"final\",\"path\":\"/e/new\",\"id\":{s},\"state\":{{\"kind\":\"dir\"}},\"before\":null,\"after\":null", .{try l.id(3, "dir")}));
    const m = try model.load(t.allocator, model.test_meta, l.buf.items);
    defer m.deinit();
    const p = try planmod.plan(m, .{});
    const s = try render(t.allocator, m, p, .{ .version = "0.0.0-test" });
    defer t.allocator.free(s);
    try t.expect(std.mem.startsWith(u8, s, "#!/bin/sh\n# rollback.sh: undo Hostgraph transaction 20261210T091502.114Z-a1b2c3 without Hostgraph.\n"));
    try t.expect(std.mem.indexOf(u8, s, "TX='20261210T091502.114Z-a1b2c3'\nSHORT='a1b2c3'\n") != null);
    // The move back: what is at /e/n was at /e/it's.
    try t.expect(std.mem.indexOf(u8, s, "s_0() { JK=move JP='/e/it'\\''s' JF='/e/n' ") != null);
    try t.expect(std.mem.indexOf(u8, s, "ov_0() { case $RP in '/e/it'\\''s' | '/e/it'\\''s'/*) RP='/e/n'${RP#'/e/it'\\''s'} ;; '/e/n' | '/e/n'/*) R=absent ;; esac; }\n") != null);
    try t.expect(std.mem.indexOf(u8, s, "s_1() { JK=remove JP='/e/new' ") != null);
    try t.expect(std.mem.indexOf(u8, s, "ov_1() { case $RP in '/e/new' | '/e/new'/*) R=absent ;; esac; }\n") != null);
    try t.expect(std.mem.indexOf(u8, s, "s_2() { JK=unflag JP='/e/g' JF='' JO=1 JX= JY= JG=16 JSB='' JLS='' JLF=0 JLG='' JPD=\n") != null);
    try t.expect(std.mem.indexOf(u8, s, "ov_2() { : ; }\n") != null);
    try t.expect(std.mem.indexOf(u8, s, "s_3() { JK=restore JP='/e/g' ") != null);
    try t.expect(std.mem.indexOf(u8, s, "ov_3() { case $RP in '/e/g') R=virt RO=1 ;; esac; }\n") != null);
    // Objects: original, identity, final with flags (i and e: only i compared).
    try t.expect(std.mem.indexOf(u8, s, "OK='file' OR=1 OMODE=420 OUID=0 OGID=0 OSHA='bb' OSIZE=3 ONL=1 OPN=1 OLINK=''\n\tOXAR=1 OXA='' OXAN='' OXAU=''\n") != null);
    try t.expect(std.mem.indexOf(u8, s, "OMTS='1970-01-01 00:00:05.000000000 +0000'") != null);
    try t.expect(std.mem.indexOf(u8, s, "IINO='1002' IMNT='/' IBT='1970-01-01 00:16:40.000000002 +0000' IGEN='' OKEY='253:1 1002 1000.000000002' OKY='253_1_1002_1000_000000002' OREF='session' ORV='session' OEP='/e/g'") != null);
    try t.expect(std.mem.indexOf(u8, s, "FS=1 FOT=0 FK='file' FMODE=420 FUID=0 FGID=0 FSHA='cc' FSIZE=1 FLINK=''") != null);
    try t.expect(std.mem.indexOf(u8, s, "FFLR=1 FFL='i' FPROJ= FMTS='1970-01-01 00:00:07.000000000 +0000' FCTS='1970-01-01 00:00:08.000000000 +0000' FFLM='ADSTacdstu'\n}") != null);
    // The library follows the data.
    try t.expect(std.mem.endsWith(u8, s, "main \"$@\"\n"));
}

test "render: a link's source, and the earlier steps that hide it" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = model.TestLog{ .a = a };
    // /e/two and /e/one are one file: mv two c; rm one.
    const b = try l.before(1, "file", "aa");
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"rename\",\"path\":\"/e/two\",\"to\":\"/e/c\",\"id\":{s},\"to_before\":null,\"before\":{s},\"after\":null", .{ try l.id(1, "file"), b }));
    try l.ev(2, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/one\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), b }));
    const m = try model.load(a, model.test_meta, l.buf.items);
    const s = try render(a, m, try planmod.plan(m, .{}), .{});
    try t.expect(std.mem.indexOf(u8, s, "s_0() { JK=move JP='/e/one' JF='/e/c' ") != null);
    try t.expect(std.mem.indexOf(u8, s, "s_1() { JK=recreate JP='/e/two' ") != null);
    try t.expect(std.mem.indexOf(u8, s, "JLN='/e/one' ") != null);
    // The move, step 0, is looked through for it.
    try t.expect(std.mem.indexOf(u8, s, "i_1() { JRL='0' ") != null);
}

test "render: a name that may hold the change, from the earlier rollback" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l = model.TestLog{ .a = a };
    try l.ev(1, try std.fmt.allocPrint(a, "\"op\":\"unlink\",\"path\":\"/e/o'\",\"id\":{s},\"before\":{s},\"after\":null", .{ try l.id(1, "file"), try l.before(1, "file", "aa") }));
    const m = try model.load(a, model.test_meta, l.buf.items);
    const p = try planmod.plan(m, .{});
    try t.expect(std.mem.indexOf(u8, try render(a, m, p, .{}), "strays() {\n\treturn 0\n") != null);
    m.objs.items[0].stray = true;
    const s = try render(a, m, p, .{});
    try t.expect(std.mem.indexOf(u8, s, "strays() {\n\tstray '/e/o'\\'''\n\treturn 0\n") != null);
}

// Shell variables are global: a name that a generated data function sets
// and a function of script.sh sets too is lost for whoever expects to keep
// it. NL, the script's newline, was a network group's label: after a
// session with a network change every loop over lines broke. Names both
// set on purpose are listed with the reason; any other is an error.
test "the generated data and script.sh share no variable by accident" {
    const allowed = [_][]const u8{
        "JIB", "JSA", "JST", // ann: cleared, then set by the object's a_N
        "R", "RP", // res: the default, then the step's ov_N
        "NM", // load: the step's flag (JNM); na_N's is read right after na_N
        "SY", // sysctl_run: the reason of the key just loaded, replaced
        "UR", // units_run: replaced for one action, put back after it
        "UN", // units_along: after the last action, a unit that none names
    };
    const Names = std.StringHashMapUnmanaged(void);
    const gpa = std.testing.allocator;
    const S = struct {
        /// NAME of every `NAME=` after one of `before`.
        fn scan(g: std.mem.Allocator, text: []const u8, before: []const u8) !Names {
            const upper = "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_";
            var out: Names = .empty;
            errdefer out.deinit(g);
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |raw| {
                const l = std.mem.trimStart(u8, raw, " \t");
                if (l.len == 0 or l[0] == '#' or std.mem.startsWith(u8, l, "//")) continue;
                for (l, 0..) |c, eq| {
                    if (c != '=') continue;
                    var b = eq;
                    while (b > 0 and std.mem.findScalar(u8, upper, l[b - 1]) != null) b -= 1;
                    if (b == eq or std.ascii.isDigit(l[b])) continue;
                    if (b > 0 and std.mem.findScalar(u8, before, l[b - 1]) == null) continue;
                    try out.put(g, l[b..eq], {});
                }
            }
            return out;
        }
    };
    var theirs = try S.scan(gpa, @embedFile("script.sh"), " \t;(&|{");
    defer theirs.deinit(gpa);
    // The generator writes them as " NAME=" within its strings.
    var ours = try S.scan(gpa, @embedFile("script.zig"), " ");
    defer ours.deinit(gpa);
    try std.testing.expect(theirs.count() > 150 and ours.count() > 80);
    try std.testing.expect(theirs.contains("NL") and !ours.contains("NL"));
    var bad: usize = 0;
    var it = ours.keyIterator();
    next: while (it.next()) |n| {
        if (!theirs.contains(n.*)) continue;
        for (allowed) |x| if (std.mem.eql(u8, x, n.*)) continue :next;
        std.debug.print("script.zig and script.sh both set {s}\n", .{n.*});
        bad += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
}
