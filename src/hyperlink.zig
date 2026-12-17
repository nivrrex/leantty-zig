//! OSC 8 超链接策略：只允许明确的常见外部协议，拒绝脚本/数据 URI。
//!
//! 点击由平台层打开（Linux xdg-open / Windows ShellExecuteW）；这里只做
//! 与平台无关的纯函数校验，便于单元测试。

const std = @import("std");

const allowed_schemes = [_][]const u8{
    "http",
    "https",
    "mailto",
    "file",
};

/// 返回 URI 是否允许交给系统打开器。
pub fn allowed(uri: []const u8) bool {
    if (uri.len == 0 or uri.len > 4096) return false;
    for (uri) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
    }
    const colon = std.mem.indexOfScalar(u8, uri, ':') orelse return false;
    if (colon == 0) return false;
    const scheme = uri[0..colon];
    for (allowed_schemes) |s| {
        if (std.ascii.eqlIgnoreCase(scheme, s)) return true;
    }
    return false;
}

test "OSC 8：协议白名单" {
    try std.testing.expect(allowed("http://example.com/a?b=1"));
    try std.testing.expect(allowed("HTTPS://example.com/"));
    try std.testing.expect(allowed("mailto:user@example.com"));
    try std.testing.expect(allowed("file:///tmp/a.txt"));
    try std.testing.expect(!allowed("javascript:alert(1)"));
    try std.testing.expect(!allowed("data:text/plain,hello"));
    try std.testing.expect(!allowed("ssh://host"));
    try std.testing.expect(!allowed(""));
    try std.testing.expect(!allowed("http://example.com/a b"));
    try std.testing.expect(!allowed("http://example.com/\x1b"));
}
