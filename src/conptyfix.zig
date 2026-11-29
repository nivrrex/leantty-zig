//! ConPTY 行重写补丁：修 cmd 补全重画输入行时的残留尾巴与宽字符光标错位。
//!
//! A: ESC[25l CUP ESC[?25h [ESC[25l] 文本 [补空] CUP ESC[?25h
//! B: CUP ESC7 CUP ESC[0m 补空 ESC8 文本
//!
//! 已确认的头部流式输出，不缓冲任意长度补空串；完整 CUP 立即发送，避免块尾
//! CUP 被当作潜在 B 头挂起而让光标停在上一列。

const std = @import("std");
const gh = @import("ghostty-vt");

const HIDE = "\x1b[25l";
const SHOW = "\x1b[?25h";
const SGR0 = "\x1b[0m";
const SAVE = "\x1b7";
const RESTORE = "\x1b8";
const MAX_PENDING = 64 * 1024;
const MAX_SCAN = 64;

const Cup = struct { row: usize, col: usize };

pub const Fixer = struct {
    cursor_fix: bool = false,
    erase_fix: bool = true,
    state: enum {
        idle,
        seq,
        a_cup,
        after_cup,
        a_text_start,
        b_cup,
        b_sgr,
        b_spaces,
        b_restore,
        text,
        text_overflow,
        b_text,
        b_text_overflow,
    } = .idle,
    scan: [MAX_SCAN]u8 = undefined,
    scan_len: usize = 0,
    pend: [MAX_PENDING]u8 = undefined,
    pend_len: usize = 0,
    start_row: usize = 0,
    start_col: usize = 0,
    await_cursor: bool = false,
    text_chars: usize = 0,
    text_cells: usize = 0,
    erase_intent: bool = false,
    a_pending: bool = false,

    /// 输出缓冲不足时返回错误且不修改状态。最坏增量为输入 + 挂起文本 + 序列修正余量。
    pub fn feed(self: *Fixer, in: []const u8, out: []u8) ![]const u8 {
        const need = in.len + self.pend_len + self.scan_len + 16;
        if (out.len < need) return error.OutputTooSmall;
        var o: usize = 0;
        var i: usize = 0;
        while (i < in.len) {
            const b = in[i];
            switch (self.state) {
                .idle => {
                    self.a_pending = false;
                    if (b == 0x1b) {
                        self.scan[0] = b;
                        self.scan_len = 1;
                        self.state = .seq;
                    } else {
                        out[o] = b;
                        o += 1;
                    }
                    i += 1;
                },
                .seq => {
                    if (self.scan_len == self.scan.len) {
                        @memcpy(out[o..][0..self.scan_len], self.scan[0..self.scan_len]);
                        o += self.scan_len;
                        self.scan_len = 0;
                        self.state = .idle;
                        self.await_cursor = false;
                        continue;
                    }
                    self.scan[self.scan_len] = b;
                    self.scan_len += 1;
                    i += 1;
                    const cand = self.scan[0..self.scan_len];
                    if (self.await_cursor) {
                        if (parseCup(cand)) |cup| {
                            o += try self.emitCup(out[o..], cup);
                            self.await_cursor = false;
                            self.scan_len = 0;
                            self.a_pending = false;
                            // 下一个 CUP 可能是紧邻的新 B 重写头，而不是最终光标定位。
                            // 保留 after_cup 观察 ESC7，避免把连续 Tab 补全误判成普通光标。
                            self.state = .after_cup;
                            continue;
                        }
                    }
                    if (std.mem.eql(u8, cand, HIDE)) {
                        @memcpy(out[o..][0..HIDE.len], cand);
                        o += HIDE.len;
                        self.scan_len = 0;
                        self.await_cursor = false;
                        self.a_pending = true;
                        self.state = .a_cup;
                    } else if (parseCup(cand)) |cup| {
                        o += try self.emitCup(out[o..], cup);
                        self.start_row = cup.row;
                        self.start_col = cup.col;
                        self.scan_len = 0;
                        self.await_cursor = false;
                        self.a_pending = false;
                        self.state = .after_cup;
                    } else if (!couldBeSeq(cand)) {
                        @memcpy(out[o..][0..cand.len], cand);
                        o += cand.len;
                        self.scan_len = 0;
                        self.await_cursor = false;
                        self.state = .idle;
                    }
                },
                .a_cup, .b_cup => {
                    if (b != 0x1b and self.scan_len == 0) {
                        out[o] = b;
                        o += 1;
                        i += 1;
                        self.state = .idle;
                        continue;
                    }
                    if (self.scan_len == 0) {
                        self.scan[0] = b;
                        self.scan_len = 1;
                        i += 1;
                        continue;
                    }
                    self.scan[self.scan_len] = b;
                    self.scan_len += 1;
                    i += 1;
                    const cand = self.scan[0..self.scan_len];
                    if (parseCup(cand)) |cup| {
                        o += try self.emitCup(out[o..], cup);
                        self.scan_len = 0;
                        if (self.state == .a_cup) {
                            self.start_row = cup.row;
                            self.start_col = cup.col;
                            self.erase_intent = false;
                            self.a_pending = true;
                            self.state = .after_cup;
                        } else if (cup.row == self.start_row and cup.col == self.start_col) {
                            self.state = .b_sgr;
                        } else {
                            // 不是 ConPTY 的原位擦除惯用式：保留字节，不进入修补路径。
                            self.state = .idle;
                        }
                    } else if (!cupPrefix(cand)) {
                        @memcpy(out[o..][0..cand.len], cand);
                        o += cand.len;
                        self.scan_len = 0;
                        self.state = .idle;
                    }
                },
                .after_cup => {
                    if (b != 0x1b and self.scan_len == 0) {
                        out[o] = b;
                        o += 1;
                        i += 1;
                        self.state = .idle;
                        continue;
                    }
                    if (self.scan_len == 0) {
                        self.scan[0] = b;
                        self.scan_len = 1;
                        i += 1;
                        continue;
                    }
                    self.scan[self.scan_len] = b;
                    self.scan_len += 1;
                    i += 1;
                    const cand = self.scan[0..self.scan_len];
                    if (std.mem.eql(u8, cand, SHOW)) {
                        @memcpy(out[o..][0..SHOW.len], cand);
                        o += SHOW.len;
                        self.scan_len = 0;
                        if (self.a_pending) {
                            self.pend_len = 0;
                            self.state = .a_text_start;
                        } else {
                            self.state = .idle;
                        }
                        self.a_pending = false;
                    } else if (std.mem.eql(u8, cand, SAVE)) {
                        @memcpy(out[o..][0..SAVE.len], cand);
                        o += SAVE.len;
                        self.scan_len = 0;
                        self.state = .b_cup;
                    } else if (!std.mem.startsWith(u8, SHOW, cand) and !std.mem.startsWith(u8, SAVE, cand)) {
                        @memcpy(out[o..][0..cand.len], cand);
                        o += cand.len;
                        self.scan_len = 0;
                        self.state = .idle;
                    }
                },
                .a_text_start => {
                    if (b != 0x1b and self.scan_len == 0) {
                        self.state = .text;
                        continue;
                    }
                    if (self.scan_len == 0) {
                        self.scan[0] = b;
                        self.scan_len = 1;
                        i += 1;
                        continue;
                    }
                    self.scan[self.scan_len] = b;
                    self.scan_len += 1;
                    i += 1;
                    const cand = self.scan[0..self.scan_len];
                    if (std.mem.eql(u8, cand, HIDE)) {
                        @memcpy(out[o..][0..HIDE.len], cand);
                        o += HIDE.len;
                        self.scan_len = 0;
                        self.state = .text;
                    } else if (!std.mem.startsWith(u8, HIDE, cand)) {
                        @memcpy(out[o..][0..cand.len], cand);
                        o += cand.len;
                        self.scan_len = 0;
                        self.state = .idle;
                    }
                },
                .b_sgr => {
                    if (b != 0x1b and self.scan_len == 0) {
                        out[o] = b;
                        o += 1;
                        i += 1;
                        self.state = .idle;
                        continue;
                    }
                    if (self.scan_len == 0) {
                        self.scan[0] = b;
                        self.scan_len = 1;
                        i += 1;
                        continue;
                    }
                    self.scan[self.scan_len] = b;
                    self.scan_len += 1;
                    i += 1;
                    const cand = self.scan[0..self.scan_len];
                    if (std.mem.eql(u8, cand, SGR0)) {
                        @memcpy(out[o..][0..SGR0.len], cand);
                        o += SGR0.len;
                        self.scan_len = 0;
                        self.erase_intent = true;
                        self.state = .b_spaces;
                    } else if (!std.mem.startsWith(u8, SGR0, cand)) {
                        @memcpy(out[o..][0..cand.len], cand);
                        o += cand.len;
                        self.scan_len = 0;
                        self.state = .idle;
                    }
                },
                .b_spaces => {
                    if (b == ' ') {
                        out[o] = b;
                        o += 1;
                        i += 1;
                    } else if (b == 0x1b) {
                        self.scan[0] = b;
                        self.scan_len = 1;
                        self.state = .b_restore;
                        i += 1;
                    } else {
                        self.state = .idle;
                    }
                },
                .b_restore => {
                    self.scan[self.scan_len] = b;
                    self.scan_len += 1;
                    i += 1;
                    const cand = self.scan[0..self.scan_len];
                    if (std.mem.eql(u8, cand, RESTORE)) {
                        @memcpy(out[o..][0..RESTORE.len], cand);
                        o += RESTORE.len;
                        self.scan_len = 0;
                        self.state = .b_text;
                    } else if (!std.mem.startsWith(u8, RESTORE, cand)) {
                        @memcpy(out[o..][0..cand.len], cand);
                        o += cand.len;
                        self.scan_len = 0;
                        self.state = .idle;
                    }
                },
                .text, .text_overflow, .b_text, .b_text_overflow => {
                    if (b != 0x1b and b >= 0x20) {
                        if (self.state == .text_overflow or self.state == .b_text_overflow) {
                            out[o] = b;
                            o += 1;
                            i += 1;
                            continue;
                        }
                        self.pend[self.pend_len] = b;
                        self.pend_len += 1;
                        i += 1;
                        if (self.pend_len == self.pend.len) {
                            @memcpy(out[o..][0..self.pend_len], self.pend[0..self.pend_len]);
                            o += self.pend_len;
                            self.pend_len = 0;
                            self.await_cursor = false;
                            self.state = if (self.state == .b_text) .b_text_overflow else .text_overflow;
                        }
                        continue;
                    }
                    if (self.state == .text or self.state == .b_text) {
                        self.textMetrics();
                        o = self.emitPending(out, o, b == 0x1b and self.erase_fix);
                        // B 式后面若紧跟 CUP，它是下一轮补全头，不是本行最终光标。
                        self.await_cursor = b == 0x1b and self.cursor_fix and self.state == .text;
                    }
                    self.state = .idle;
                },
            }
        }
        return out[0..o];
    }

    fn emitCup(self: *Fixer, out: []u8, cup: Cup) !usize {
        const col = if (self.await_cursor and cup.row == self.start_row and
            cup.col == self.start_col + self.text_chars and self.text_cells > self.text_chars)
            self.start_col + self.text_cells
        else
            cup.col;
        return (try std.fmt.bufPrint(out, "\x1b[{d};{d}H", .{ cup.row, col })).len;
    }

    /// 每个 ConPTY read 结束后调用：B 式文本没有终止序列，必须立即显示并清尾，
    /// 否则要等下一次按键才出现，用户会看到“只擦了旧名、没显示新名”的脏屏。
    pub fn flushPending(self: *Fixer, out: []u8) ![]const u8 {
        if (self.state != .b_text or self.pend_len == 0) return out[0..0];
        // 不能把 ESC[K 插进被 read 边界截断的 UTF-8 字符中间。
        const safe = completeUtf8Prefix(self.pend[0..self.pend_len]);
        if (safe == 0) return out[0..0];
        if (out.len < safe + 3) return error.OutputTooSmall;
        const o = self.emitPendingRange(out, 0, 0, safe, self.erase_fix);
        if (safe < self.pend_len) {
            const rest = self.pend_len - safe;
            @memmove(self.pend[0..rest], self.pend[safe..][0..rest]);
            self.pend_len = rest;
        } else {
            self.pend_len = 0;
        }
        return out[0..o];
    }

    pub fn flush(self: *Fixer, out: []u8) ![]const u8 {
        const need = self.pend_len + self.scan_len + 3;
        if (out.len < need) return error.OutputTooSmall;
        var o: usize = 0;
        if (self.state == .text) {
            o = self.emitPending(out, o, false);
        } else if (self.state == .b_text) {
            // 进程结束：若末尾 UTF-8 不完整，原样输出，避免在字节中间插入控制序列。
            const safe = completeUtf8Prefix(self.pend[0..self.pend_len]);
            o = self.emitPendingRange(out, o, 0, safe, safe == self.pend_len and self.erase_fix);
            if (safe < self.pend_len) {
                const rest = self.pend_len - safe;
                @memcpy(out[o..][0..rest], self.pend[safe..][0..rest]);
                o += rest;
            }
            self.pend_len = 0;
        } else if (self.scan_len > 0) {
            @memcpy(out[o..][0..self.scan_len], self.scan[0..self.scan_len]);
            o += self.scan_len;
            self.scan_len = 0;
        }
        self.state = .idle;
        self.await_cursor = false;
        return out[0..o];
    }

    fn textMetrics(self: *Fixer) void {
        var cps: [MAX_PENDING]u21 = undefined;
        var n: usize = 0;
        var i: usize = 0;
        const t = self.pend[0..self.pend_len];
        while (i < t.len) {
            const len = std.unicode.utf8ByteSequenceLength(t[i]) catch 1;
            cps[n] = if (i + len <= t.len)
                std.unicode.utf8Decode(t[i..][0..len]) catch 0xfffd
            else
                0xfffd;
            n += 1;
            i += if (len == 0) 1 else len;
        }
        var end = n;
        while (end > 0 and cps[end - 1] == ' ') end -= 1;
        var cells: usize = 0;
        i = 0;
        while (i < end) {
            const cluster = gh.unicode.graphemeWidth(u21, cps[i..end]);
            cells += cluster.width;
            i += cluster.len;
        }
        self.text_chars = end;
        self.text_cells = cells;
        if (end < n) self.erase_intent = true;
    }

    fn emitPending(self: *Fixer, out: []u8, o_in: usize, add_erase: bool) usize {
        const o = self.emitPendingRange(out, o_in, 0, self.pend_len, add_erase);
        self.pend_len = 0;
        return o;
    }

    fn emitPendingRange(self: *Fixer, out: []u8, o_in: usize, start: usize, end: usize, add_erase: bool) usize {
        var o = o_in;
        const len = end - start;
        @memcpy(out[o..][0..len], self.pend[start..end]);
        o += len;
        if (add_erase and self.erase_intent and len > 0) {
            @memcpy(out[o..][0..3], "\x1b[K");
            o += 3;
        }
        return o;
    }
};

fn completeUtf8Prefix(bytes: []const u8) usize {
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (i + len > bytes.len) break;
        _ = std.unicode.utf8Decode(bytes[i..][0..len]) catch {
            i += 1;
            continue;
        };
        i += len;
    }
    return i;
}

fn couldBeSeq(s: []const u8) bool {
    return std.mem.startsWith(u8, HIDE, s) or cupPrefix(s);
}

fn cupPrefix(s: []const u8) bool {
    if (s.len == 0 or s[0] != 0x1b) return false;
    if (s.len == 1) return true;
    if (s[1] != '[') return false;
    if (s.len == 2) return true;
    var i: usize = 2;
    const row_start = i;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == s.len) return i > row_start;
    if (s[i] != ';') return false;
    i += 1;
    while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    if (i == s.len) return true;
    return s[i] == 'H' and i + 1 == s.len;
}

fn parseCup(s: []const u8) ?Cup {
    if (s.len < 2 or s[0] != 0x1b or s[1] != '[') return null;
    var i: usize = 2;
    const row_start = i;
    var row: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        row = row * 10 + (s[i] - '0');
        if (row > 1_000_000) return null;
    }
    if (i == row_start or i >= s.len or s[i] != ';') return null;
    i += 1;
    const col_start = i;
    var col: usize = 0;
    while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) {
        col = col * 10 + (s[i] - '0');
        if (col > 1_000_000) return null;
    }
    if (i == col_start or i >= s.len or s[i] != 'H') return null;
    if (row == 0 or col == 0) return null;
    return .{ .row = row, .col = col };
}

// ---------------------------------------------------------------------------
// 单测
// ---------------------------------------------------------------------------

fn applyAll(stream: []const u8, out: []u8) ![]const u8 {
    var f: Fixer = .{};
    const a = try f.feed(stream, out);
    const b = try f.flush(out[a.len..]);
    return out[0 .. a.len + b.len];
}

fn applyBytewise(stream: []const u8, out: []u8) ![]const u8 {
    var f: Fixer = .{};
    var tmp: [MAX_PENDING + MAX_SCAN + 16]u8 = undefined;
    var total: usize = 0;
    var i: usize = 0;
    while (i < stream.len) : (i += 1) {
        const part = try f.feed(stream[i .. i + 1], tmp[0..]);
        @memcpy(out[total..][0..part.len], part);
        total += part.len;
    }
    const tail = try f.flush(tmp[0..]);
    @memcpy(out[total..][0..tail.len], tail);
    total += tail.len;
    return out[0..total];
}

test "惯用式 A：文本后补 ESC[K" {
    const testing = std.testing;
    var out: [256]u8 = undefined;
    const in = "\x1b[25l\x1b[2;24H\x1b[?25h\x1b[25lABC     \x1b[2;27H\x1b[?25h";
    try testing.expectEqualStrings(
        "\x1b[25l\x1b[2;24H\x1b[?25h\x1b[25lABC     \x1b[K\x1b[2;27H\x1b[?25h",
        try applyAll(in, &out),
    );
}

test "惯用式 A 没有擦除尝试时不得追加 ESC[K" {
    const testing = std.testing;
    var out: [256]u8 = undefined;
    const stream = "\x1b[25l\x1b[2;1H\x1b[?25h\x1b[25lABC\x1b[2;4H\x1b[?25h";
    try testing.expectEqualStrings(stream, try applyAll(stream, &out));
}

test "惯用式 B：长空格串不丢后续输出" {
    const testing = std.testing;
    var in_buf: [14000]u8 = undefined;
    var n: usize = 0;
    const head = "\x1b[7;21H\x1b7\x1b[7;21H\x1b[0m";
    @memcpy(in_buf[n..][0..head.len], head);
    n += head.len;
    @memset(in_buf[n..][0..10000], ' ');
    n += 10000;
    const rest = "\x1b8SHORT\x1b[7;26H";
    @memcpy(in_buf[n..][0..rest.len], rest);
    n += rest.len;
    var out: [14064]u8 = undefined;
    const got = try applyAll(in_buf[0..n], &out);
    try testing.expect(std.mem.indexOf(u8, got, "SHORT\x1b[K\x1b[7;26H") != null);
    try testing.expectEqual(@as(usize, n + 3), got.len);
    try testing.expectEqualStrings(in_buf[0 .. n - rest.len + 2], got[0 .. n - rest.len + 2]);
    try testing.expectEqualStrings("SHORT\x1b[K\x1b[7;26H", got[got.len - 15 ..]);
}

test "普通文本与半截转义不受影响" {
    const testing = std.testing;
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings("hello", try applyAll("hello", &out));
    try testing.expectEqualStrings("\x1b[25lxyz", try applyAll("\x1b[25lxyz", &out));
    const other = "\x1b[5;1H\x1b[2J\x1b8ABC";
    try testing.expectEqualStrings(other, try applyAll(other, &out));
}

test "文本里含控制字符时不补（避免误擦）" {
    const testing = std.testing;
    var out: [256]u8 = undefined;
    const in = "\x1b[25l\x1b[2;1H\x1b[?25h\x1b[25lAB\rCD";
    try testing.expectEqualStrings(in, try applyAll(in, &out));
}

test "逐字节喂 == 整块喂（块边界不影响结果）" {
    const testing = std.testing;
    const stream = "\x1b[25l\x1b[5;5H\x1b[?25h\x1b[25lAB\x1b[5;7H" ++
        "\x1b[5;5H\x1b7\x1b[5;5H\x1b[0m   \x1b8CD\x1b[5;7H";
    var whole: [512]u8 = undefined;
    var bybyte: [512]u8 = undefined;
    try testing.expectEqualStrings(try applyAll(stream, &whole), try applyBytewise(stream, &bybyte));
}

test "输出缓冲不足时报错且不丢输入" {
    const testing = std.testing;
    var f: Fixer = .{};
    var tiny: [1]u8 = undefined;
    try testing.expectError(error.OutputTooSmall, f.feed("hello", &tiny));
    var out: [64]u8 = undefined;
    try testing.expectEqualStrings("hello", try f.feed("hello", &out));
}

test "超长文本溢出后仍保持字节顺序" {
    const testing = std.testing;
    var in_buf: [MAX_PENDING + 100]u8 = undefined;
    const head = "\x1b[25l\x1b[2;1H\x1b[?25h\x1b[25l";
    @memcpy(in_buf[0..head.len], head);
    @memset(in_buf[head.len .. head.len + MAX_PENDING], 'A');
    const tail = "TAIL\x1b[2;1H";
    @memcpy(in_buf[head.len + MAX_PENDING ..][0..tail.len], tail);
    const n = head.len + MAX_PENDING + tail.len;
    var out: [MAX_PENDING + 256]u8 = undefined;
    const got = try applyAll(in_buf[0..n], &out);
    try testing.expectEqualStrings(in_buf[0..n], got);
}

test "组合字符宽度：U+1DC0 不占格，CJK 仍占两格" {
    const testing = std.testing;
    var f: Fixer = .{ .cursor_fix = true };
    const stream = "\x1b[25l\x1b[3;1H\x1b[?25h\x1b[25la᷀\x1b[3;3H\x1b[?25h";
    var out: [256]u8 = undefined;
    _ = try f.feed(stream, &out);
    try testing.expectEqual(@as(usize, 2), f.text_chars);
    try testing.expectEqual(@as(usize, 1), f.text_cells);
}

test "A 式宽字符光标纠正排除尾部补空" {
    const testing = std.testing;
    var f: Fixer = .{ .cursor_fix = true };
    const stream = "\x1b[25l\x1b[9;21H\x1b[?25h\x1b[25l图片     \x1b[9;23H\x1b[?25h";
    var out: [256]u8 = undefined;
    const got = try f.feed(stream, &out);
    try testing.expect(std.mem.indexOf(u8, got, "\x1b[9;25H") != null);
}

test "B 式两个 CUP 不同位置时不误补" {
    const testing = std.testing;
    const stream = "\x1b[4;10H\x1b7\x1b[4;20H\x1b[0m   \x1b8TEXT";
    var out: [256]u8 = undefined;
    try testing.expectEqualStrings(stream, try applyAll(stream, &out));
}

test "B 式文本在 read 边界立即发出" {
    const testing = std.testing;
    var f: Fixer = .{ .cursor_fix = true };
    const stream = "\x1b[7;21H\x1b7\x1b[7;21H\x1b[0m  \x1b8图片";
    var out: [256]u8 = undefined;
    const head = try f.feed(stream, &out);
    try testing.expectEqualStrings(stream[0 .. stream.len - 6], head);
    const text = try f.flushPending(out[head.len..]);
    try testing.expectEqualStrings("图片\x1b[K", text);
}

test "B 式 read 边界不截断 UTF-8 字符" {
    const testing = std.testing;
    var f: Fixer = .{};
    var out: [256]u8 = undefined;
    const head = "\x1b[2;1H\x1b7\x1b[2;1H\x1b[0m \x1b8";
    _ = try f.feed(head, &out);
    _ = try f.feed("A\xe5", &out);
    const first = try f.flushPending(&out);
    try testing.expectEqualStrings("A\x1b[K", first);
    _ = try f.feed("\x9b\xbe", &out);
    const second = try f.flushPending(&out);
    try testing.expectEqualStrings("图\x1b[K", second);
}

test "erase_fix=0 不影响独立的光标纠正" {
    const testing = std.testing;
    var f: Fixer = .{ .cursor_fix = true, .erase_fix = false };
    const stream = "\x1b[25l\x1b[2;1H\x1b[?25h\x1b[25l图片\x1b[2;3H\x1b[?25h";
    var out: [256]u8 = undefined;
    const got = try f.feed(stream, &out);
    try testing.expect(std.mem.indexOf(u8, got, "\x1b[2;5H") != null);
    try testing.expect(std.mem.indexOf(u8, got, "\x1b[K") == null);
}

test "连续 B 重写不丢后续候选" {
    const testing = std.testing;
    const stream = "\x1b[4;30H\x1b7\x1b[4;30H\x1b[0m       \x1b8SHORT" ++
        "\x1b[4;30H\x1b7\x1b[4;30H\x1b[0m                          \x1b8LONG";
    var out: [512]u8 = undefined;
    const got = try applyAll(stream, &out);
    try testing.expect(std.mem.indexOf(u8, got, "SHORT\x1b[K\x1b[4;30H\x1b7") != null);
    try testing.expect(std.mem.indexOf(u8, got, "LONG") != null);
}

test "真实两轮 B 重写逐字节与整块一致" {
    const testing = std.testing;
    const stream = "\x1b[4;30H\x1b7\x1b[4;30H\x1b[0m       \x1b8cd cn-测试图片备份2026-素材-ABCDE" ++
        "\x1b[4;30H\x1b7\x1b[4;30H\x1b[0m                          \x1b8cd cn-测试图片备份2026-素材-ABCDE-abcdefghijklmnopqrstuvwxyz-ABCDEFGHIJKLMNOPQRSTUVWXYZ-0123456789-末端长文件名回归测试";
    var whole: [1024]u8 = undefined;
    var bybyte: [1024]u8 = undefined;
    const a = try applyAll(stream, &whole);
    const b = try applyBytewise(stream, &bybyte);
    try testing.expectEqualStrings(a, b);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, a, "\x1b[K"));
}

test "完整 CUP 立即发出，不挂起块尾光标" {
    const testing = std.testing;
    var f: Fixer = .{};
    var out: [128]u8 = undefined;
    const stream = "\x1b[10;48H\x1b7\x1b[10;48H\x1b[0m \x1b8ABC\x1b[10;51H";
    const got = try f.feed(stream, &out);
    const want = stream[0 .. stream.len - 8] ++ "\x1b[K\x1b[10;51H";
    try testing.expectEqualStrings(want, got);
    try testing.expectEqual(.after_cup, f.state);
}

test "异常超长 CUP 不吞后续输出" {
    const testing = std.testing;
    var in_buf: [200]u8 = undefined;
    @memcpy(in_buf[0..2], "\x1b[");
    @memset(in_buf[2..100], '9');
    @memcpy(in_buf[100..][0..5], "HTAIL");
    var out: [256]u8 = undefined;
    const got = try applyAll(in_buf[0..105], &out);
    try testing.expectEqualStrings(in_buf[0..105], got);
}
