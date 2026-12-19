//! Unit test root: pure modules only, so `zig build test` runs on any host
//! (including macOS) without root.

test {
    _ = @import("version.zig");
    _ = @import("supervisor/filter.zig");
    _ = @import("units/systemd.zig");
    _ = @import("risk/zone.zig");
    _ = @import("units/rb.zig");
    _ = @import("sysctl/sysctl.zig");
    _ = @import("sysctl/plan.zig");
    _ = @import("net/snapshot.zig");
    _ = @import("net/listener.zig");
    _ = @import("net/diff.zig");
    _ = @import("net/attr.zig");
    _ = @import("net/end.zig");
    _ = @import("net/plan.zig");
    _ = @import("net/nfdel.zig");
    _ = @import("supervisor/syscalls.zig");
    _ = @import("supervisor/procs.zig");
    _ = @import("supervisor/control.zig");
    _ = @import("supervisor/shellrc.zig");
    _ = @import("events/json.zig");
    _ = @import("events/event.zig");
    _ = @import("tx/stats.zig");
    _ = @import("tx/fsmap.zig");
    _ = @import("capture/objset.zig");
    _ = @import("capture/pathutil.zig");
    _ = @import("landlock.zig");
    _ = @import("pathclass.zig");
    _ = @import("userinfo.zig");
    _ = @import("cmd/supervise.zig");
    _ = @import("view/jsonread.zig");
    _ = @import("view/diff.zig");
    _ = @import("view/tz.zig");
    _ = @import("view/model.zig");
    _ = @import("view/render.zig");
    _ = @import("cmd/view.zig");
    _ = @import("cmd/rollback.zig");
    _ = @import("rollback/model.zig");
    _ = @import("rollback/plan.zig");
    _ = @import("rollback/live.zig");
    _ = @import("rollback/exec.zig");
    _ = @import("rollback/script.zig");
    _ = @import("rollback/leftovers.zig");
    _ = @import("rollback/unattended.zig");
    _ = @import("rollback/bootsplit.zig");
    _ = @import("pkg/dpkg.zig");
    _ = @import("pkg/txpkg.zig");
    _ = @import("pkg/rb.zig");
}
