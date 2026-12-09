//! Who started a session, for meta.json: effective uid, login uid
//! (/proc/self/loginuid, set by pam_loginuid at login and kept across sudo
//! and su), and $SUDO_USER. Names come from /etc/passwd only (no NSS: a
//! directory-service user shows as a number). Pure parsing; the caller reads
//! the files.

const std = @import("std");

/// The kernel's "unset" login uid.
pub const UNSET: u32 = 0xffff_ffff;

pub fn parseLoginUid(bytes: []const u8) ?u32 {
    const s = std.mem.trim(u8, bytes, " \n");
    const v = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (v == UNSET) null else v;
}

/// Name of `uid` in /etc/passwd contents.
pub fn nameForUid(passwd: []const u8, uid: u32) ?[]const u8 {
    var it = std.mem.splitScalar(u8, passwd, '\n');
    while (it.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        const name = f.next() orelse continue;
        _ = f.next() orelse continue;
        const u = f.next() orelse continue;
        if (name.len == 0 or name[0] == '+' or name[0] == '-') continue;
        const v = std.fmt.parseInt(u32, u, 10) catch continue;
        if (v == uid) return name;
    }
    return null;
}

test nameForUid {
    const pw = "root:x:0:0:root:/root:/bin/bash\n+nis\nalice:x:1000:1000::/home/alice:/bin/bash\n";
    try std.testing.expectEqualStrings("root", nameForUid(pw, 0).?);
    try std.testing.expectEqualStrings("alice", nameForUid(pw, 1000).?);
    try std.testing.expect(nameForUid(pw, 5) == null);
    try std.testing.expectEqual(@as(?u32, 1000), parseLoginUid("1000"));
    try std.testing.expectEqual(@as(?u32, null), parseLoginUid("4294967295"));
}
