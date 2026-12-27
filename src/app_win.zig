//! Windows 后端：ConPTY 终端 + GDI/DIB 双缓冲呈现 + IME + 剪贴板 + 鼠标上报。
//!
//! 分工：平台细节（ConPTY、GDI、消息、IME、剪贴板）在 `src/win32.c`；
//! 本文件只做「窗口事件 → 终端输入序列」「终端渲染状态 → 单元格」的翻译，
//! 按键编码与鼠标编码复用 ghostty 的 `input` 模块（与 Linux 侧同一套逻辑）。
//!
//! 线程约定：UI 事件循环单线程；ConPTY 输出轮询，输入由 C 层唯一写线程异步冲刷。

const std = @import("std");
const gh = @import("ghostty-vt");
const cellcolor = @import("cellcolor.zig");
const vt = @import("vt.zig");
const vtcolors = @import("vtcolors.zig");
const conptyfix = @import("conptyfix.zig");
const config = @import("config.zig");
const paste = @import("paste.zig");
const cmdline = @import("cmdline.zig");
const keybind = @import("keybind.zig");
const winkey = @import("winkey.zig");
const sbgeo = @import("scrollbar.zig");
const hyperlink = @import("hyperlink.zig");

const w32 = struct {
    pub const Cell = extern struct {
        cp: u32,
        fg: u32,
        bg: u32,
        wide: u8,
        attrs: u8,
    };
    pub const FontStyle = extern struct {
        family: ?[*:0]const u8 = null,
        style: ?[*:0]const u8 = null,
    };
    pub const Event = extern struct {
        type: c_int,
        vk: c_uint,
        codepoint: c_uint,
        state: c_uint,
        action: c_uint,
        button: c_uint,
        x: c_int,
        y: c_int,
        width: c_int,
        height: c_int,
        cols: c_int,
        rows: c_int,
        delta: c_int,
    };

    pub extern fn w32_init_console() void;
    pub extern fn w32_fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    pub extern fn w32_fopen_unbuffered(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
    pub extern fn w32_fwrite(ptr: *const anyopaque, size: usize, n: usize, f: *anyopaque) c_int;
    pub extern fn w32_fclose(f: *anyopaque) c_int;

    pub extern fn w32_set_synthetic_bold(ctx: ?*anyopaque, on: c_int) void;
    /// 1 = conpty.dll(OpenConsole)，0 = kernel32 inbox conhost（见 win32.h）
    pub extern fn w32_conpty_openconsole() c_int;
    /// 1 = ConPTY 输入侧处于 WIN32_INPUT_MODE（需要发 win32 输入记录）
    pub extern fn w32_win32_input_mode() c_int;
    pub extern fn w32_drop_take(ctx: ?*anyopaque, len: *c_int) ?[*]const u8;
    pub extern fn w32_drop_done(ctx: ?*anyopaque) void;
    /// 运行期换字体（配置热加载）；cell 为 0 时按度量重算。
    pub extern fn w32_set_font(
        ctx: ?*anyopaque,
        family: ?[*:0]const u8,
        styles: [*]const FontStyle,
        n_styles: c_int,
        fallbacks: ?[*]const ?[*:0]const u8,
        n_fallbacks: c_int,
        font_px: c_int,
        cell_w: c_int,
        cell_h: c_int,
    ) void;
    /// 文件 mtime（FILETIME，失败 -1）与字节数（*size，失败 -1）
    pub extern fn w32_file_stamp(path: [*:0]const u8, size: *i64) i64;
    pub extern fn w32_read_file(path: [*:0]const u8, buf: [*]u8, cap: c_int) c_int;
    pub extern fn w32_open(
        cols: c_int,
        rows: c_int,
        cell_w: c_int,
        cell_h: c_int,
        title: [*:0]const u8,
        family: ?[*:0]const u8,
        styles: [*]const FontStyle,
        n_styles: c_int,
        fallbacks: ?[*]const ?[*:0]const u8,
        n_fallbacks: c_int,
        font_px: c_int,
    ) ?*anyopaque;
    pub extern fn w32_close(ctx: ?*anyopaque) void;
    pub extern fn w32_next_event(ctx: ?*anyopaque, out: *Event) c_int;
    pub extern fn w32_present(
        ctx: ?*anyopaque,
        cells: [*]const Cell,
        cols: c_int,
        rows: c_int,
        cursor_x: c_int,
        cursor_y: c_int,
        anchor_x: c_int,
        anchor_y: c_int,
        focused: c_int,
        default_fg: u32,
        default_bg: u32,
        cursor_style: c_int,
        cursor_color: u32,
        cursor_text_color: u32,
        sb_thumb_y: c_int,
        sb_thumb_h: c_int,
    ) void;
    pub extern fn w32_set_title(ctx: ?*anyopaque, title: [*:0]const u8) void;
    pub extern fn w32_spawn(ctx: ?*anyopaque, cmdline: [*:0]const u8, cwd: ?[*:0]const u8) c_int;
    pub extern fn w32_open_url(uri: [*:0]const u8) c_int;
    pub extern fn w32_read(ctx: ?*anyopaque, buf: [*]u8, cap: c_int) c_int;
    pub extern fn w32_write(ctx: ?*anyopaque, buf: [*]const u8, len: c_int) c_int;
    pub extern fn w32_alive(ctx: ?*anyopaque) c_int;
    pub extern fn w32_resize_pty(ctx: ?*anyopaque, cols: c_int, rows: c_int) void;
    pub extern fn w32_grid(ctx: ?*anyopaque, cols: *c_int, rows: *c_int) void;
    pub extern fn w32_cell_size(ctx: ?*anyopaque, cell_w: *c_int, cell_h: *c_int) void;
    pub extern fn w32_clipboard_read(buf: [*]u8, cap: c_int) c_int;
    pub extern fn w32_clipboard_write(text: [*]const u8, len: c_int) void;
};

extern "kernel32" fn Sleep(ms: u32) callconv(.winapi) void;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;

/// 单调毫秒（自开机起算，不受系统时间调整影响）。
fn nowMs() i64 {
    return @intCast(GetTickCount64());
}

const EV_KEY = 1;
const EV_CHAR = 2;
const EV_RESIZE = 3;
const EV_CLOSE = 4;
const EV_WHEEL = 5;
const EV_MOUSE = 7;
const EV_FOCUS = 8;
const EV_COPY = 9;
const EV_PASTE = 10;
const EV_DROP = 11;

const MOUSE_PRESS = 0;
const MOUSE_RELEASE = 1;
const MOUSE_MOTION = 2;

const BTN_LEFT = 1;
const BTN_RIGHT = 2;
const BTN_MIDDLE = 3;

/// 粘贴缓冲区（单实例、单线程，故用文件级缓冲；只增不减，避免每次粘贴分配）。
var paste_buf: [256 * 1024]u8 = undefined;

/// [colors] draw_bold_text_with_bright_colors 与 [colors.selection]，由 run() 设置；
/// presentFrame 逐帧读取（与 Linux 侧 renderer 字段同语义）。
/// APP_DUMP_COLORS=<path>：把非默认配色的单元格导出成文本（Windows 侧无 GUI 自动化时的取证手段）。
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

var colors_dump_path: ?[]const u8 = null;

var draw_bold_with_bright: bool = false;
var faint_enabled: bool = true;
var bright_white_fg: ?u32 = null;
/// 拖选锚点（页面坐标）：滚动后按锚点扩展，选区起点不会跟着视口漂移。
var drag_anchor: ?vt.Wrapper.Anchor = null;
/// 最近一次左键按下是第几击（1=单击，2=双击选词，3=三击选行）。
/// 松开时据此决定"清掉选区"还是"保留并复制"：早前三击/双击的选区会在松开时被清掉，
/// 而单击建立的一格选区又会被写进剪贴板，导致右键 Paste 粘出点击处那一个字符。
const DragMode = enum { none, simple, word, line };
var drag_mode: DragMode = .none;
var drag_range: ?vt.Wrapper.SelectionRange = null;
var drag_rect = false;
var scrollbar_drag = false;
var last_press_count: u32 = 0;
/// 指针贴住视口上/下边缘：主循环按 ~30ms 节奏继续滚动并扩展。
var drag_edge: i8 = 0;
var drag_edge_x: c_int = 0;
var drag_edge_last_ms: i64 = 0;
var faint_percent: u32 = 50;
var selection_bg: ?u32 = null;
var selection_fg: ?u32 = null;

/// OSC 52 等由程序发起的剪贴板写入（ghostty 回调不带 userdata，单实例足够）。
fn clipboardSink(text: []const u8) void {
    if (text.len == 0) return;
    w32.w32_clipboard_write(text.ptr, @intCast(text.len));
}

const WinFonts = struct {
    family_buf: [128]u8 = undefined,
    family: ?[*:0]const u8 = null,
    style_bufs: [4][2][128]u8 = undefined,
    styles: [4]w32.FontStyle = .{ .{}, .{}, .{}, .{} },
    fallback_bufs: [8][128]u8 = undefined,
    fallback_ptrs: [8]?[*:0]const u8 = .{ null, null, null, null, null, null, null, null },
    n_fallbacks: usize = 0,

    fn init(self: *WinFonts, cfg: *const config.Config) void {
        self.family = null;
        self.family_buf[0] = 0;
        self.styles = .{ .{}, .{}, .{}, .{} };
        self.n_fallbacks = 0;
        if (cfg.font_family) |f| {
            if (f.len + 1 <= self.family_buf.len) {
                @memcpy(self.family_buf[0..f.len], f);
                self.family_buf[f.len] = 0;
                self.family = @ptrCast(&self.family_buf);
            }
        }
        const specs = [_]config.FontSpec{ cfg.font_normal, cfg.font_bold, cfg.font_italic, cfg.font_bold_italic };
        for (specs, 0..) |spec, i| {
            var fam: ?[]const u8 = spec.family;
            if (fam == null and i == 0) fam = cfg.font_family;
            if (fam) |f| {
                if (f.len + 1 <= self.style_bufs[i][0].len) {
                    @memcpy(self.style_bufs[i][0][0..f.len], f);
                    self.style_bufs[i][0][f.len] = 0;
                    self.styles[i].family = @ptrCast(&self.style_bufs[i][0]);
                }
            }
            if (spec.style) |st| {
                if (st.len + 1 <= self.style_bufs[i][1].len) {
                    @memcpy(self.style_bufs[i][1][0..st.len], st);
                    self.style_bufs[i][1][st.len] = 0;
                    self.styles[i].style = @ptrCast(&self.style_bufs[i][1]);
                }
            }
        }
        for (cfg.font_fallbacks) |maybe| {
            const f = maybe orelse continue;
            if (self.n_fallbacks >= self.fallback_ptrs.len or f.len + 1 > self.fallback_bufs[self.n_fallbacks].len) continue;
            @memcpy(self.fallback_bufs[self.n_fallbacks][0..f.len], f);
            self.fallback_bufs[self.n_fallbacks][f.len] = 0;
            self.fallback_ptrs[self.n_fallbacks] = @ptrCast(&self.fallback_bufs[self.n_fallbacks]);
            self.n_fallbacks += 1;
        }
    }
};

fn optionalTextEqual(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

fn fontConfigsEqual(a: *const config.Config, b: *const config.Config) bool {
    if (!optionalTextEqual(a.font_family, b.font_family)) return false;
    const as = [_]config.FontSpec{ a.font_normal, a.font_bold, a.font_italic, a.font_bold_italic };
    const bs = [_]config.FontSpec{ b.font_normal, b.font_bold, b.font_italic, b.font_bold_italic };
    for (as, bs) |x, y| {
        if (!optionalTextEqual(x.family, y.family) or !optionalTextEqual(x.style, y.style)) return false;
    }
    for (a.font_fallbacks, b.font_fallbacks) |x, y| {
        if (!optionalTextEqual(x, y)) return false;
    }
    return true;
}

pub fn run(
    alloc: std.mem.Allocator,
    cfg_in: config.Config,
    cwd: ?[]const u8,
    cfg_src: ?*config.Config,
) !void {
    var cfg = cfg_in; // 配置热加载会就地更新（general.live_config_reload）
    var reload_arena = std.heap.ArenaAllocator.init(alloc);
    defer reload_arena.deinit();
    // GUI 子系统：先接父控制台（从 cmd 启动时能看到诊断），否则丢掉 stdout/stderr。
    w32.w32_init_console();
    var fonts: WinFonts = undefined;
    fonts.init(&cfg);

    // cell_w/cell_h 为 0 时由平台层按字体度量推导（对齐 Rust 的 cell_metrics）。
    const cw: c_int = if (cfg.cell_w) |v| @intCast(v) else 0;
    const ch: c_int = if (cfg.cell_h) |v| @intCast(v) else 0;

    const win = w32.w32_open(
        @intCast(cfg.cols),
        @intCast(cfg.rows),
        cw,
        ch,
        "leantty",
        fonts.family,
        &fonts.styles,
        @intCast(fonts.styles.len),
        &fonts.fallback_ptrs,
        @intCast(fonts.n_fallbacks),
        @intCast(cfg.font_size),
    ) orelse return error.Win32OpenFailed;
    defer w32.w32_close(win);

    w32.w32_set_synthetic_bold(win, if (cfg.font_synthetic_bold) 1 else 0);
    var cols: c_int = 0;
    var rows: c_int = 0;
    w32.w32_grid(win, &cols, &rows);
    var cell_w: c_int = 0;
    var cell_h: c_int = 0;
    w32.w32_cell_size(win, &cell_w, &cell_h);

    // 命令行：-e 优先；否则配置显式给了 shell 时使用它，最后回退 cmd。
    const default_cmd = "cmd.exe /K chcp 65001>nul";
    const shell_one = [_][]const u8{cfg.shell};
    const cmd_slice = if (cfg.command.len != 0)
        try cmdline.joinWindows(alloc, cfg.command, default_cmd)
    else if (cfg.shell_explicit and cfg.shell.len > 0)
        try cmdline.joinWindows(alloc, &shell_one, default_cmd)
    else
        try alloc.dupe(u8, default_cmd);
    defer alloc.free(cmd_slice);
    const cmd_buf = try alloc.allocSentinel(u8, cmd_slice.len, 0);
    defer alloc.free(cmd_buf);
    @memcpy(cmd_buf[0..cmd_slice.len], cmd_slice);
    const cmd_z: [*:0]const u8 = cmd_buf.ptr;

    // 子进程工作目录：--working-directory 优先，否则继承本进程
    var cwd_buf: [1024]u8 = undefined;
    var cwd_z: ?[*:0]const u8 = null;
    if (cwd) |d| {
        if (d.len + 1 <= cwd_buf.len) {
            @memcpy(cwd_buf[0..d.len], d);
            cwd_buf[d.len] = 0;
            cwd_z = @ptrCast(&cwd_buf);
        }
    }

    if (w32.w32_spawn(win, cmd_z, cwd_z) != 0) {
        std.debug.print("leantty: ConPTY 启动失败（需要 Windows 10 1809 及以上）\n", .{});
        return error.SpawnFailed;
    }

    vt.setClipboardSink(&clipboardSink);
    defer vt.setClipboardSink(null);

    // 配色：与 Linux 侧（app.zig）同一套：[colors.primary] / [colors.cursor] /
    // [colors.normal|bright]。之前 Windows 侧直接调 createWithScrollback，
    // 配置虽然解析成功却从未传给 ghostty —— 这是「配置不生效、仍是黑底」的
    // 第四个根因（Windows 专属）。
    colors_dump_path = if (getenv("APP_DUMP_COLORS")) |p| std.mem.span(p) else null;
    if (getenv("LEANTTY_OUT_DUMP")) |p| {
        out_dump = w32.w32_fopen_unbuffered(p, "ab");
        if (out_dump == null) std.debug.print("leantty: 打不开 LEANTTY_OUT_DUMP={s}\n", .{std.mem.span(p)});
    }
    defer if (out_dump) |f| {
        _ = w32.w32_fclose(f);
        out_dump = null;
    };
    draw_bold_with_bright = cfg.colors_bold_bright;
    bright_white_fg = if (cfg.colors_bright_white_fg) |c| (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b else null;
    faint_enabled = cfg.colors_faint;
    faint_percent = @intFromFloat(std.math.clamp(cfg.colors_faint_opacity, 0.0, 1.0) * 100.0 + 0.5);
    if (cfg.colors_selection_bg) |c| selection_bg = (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;
    if (cfg.colors_selection_fg) |c| selection_fg = (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b;

    const vt_colors = vtcolors.of(&cfg);

    const term = try vt.Wrapper.createWithColors(
        alloc,
        @intCast(cols),
        @intCast(rows),
        cfg.scrollback_lines,
        vt_colors,
    );
    defer term.destroy();
    term.setEscapeChars(cfg.selection_escape_chars orelse config.default_semantic_escape_chars);

    var cursor_paint = cursorPaint(&cfg);

    var cells = try alloc.alloc(w32.Cell, @intCast(cols * rows));
    defer alloc.free(cells);

    var writer: std.Io.Writer.Allocating = .init(alloc);
    defer writer.deinit();

    var out_buf: [16384]u8 = undefined;
    var focused = true;
    var needs_present = true;
    var running = true;

    // 光标闪烁：与 Linux 侧同口径——只在配置 [cursor] blink 显式开启时闪，
    // 程序用 DECSCUSR 请求的闪烁不自动采纳（避免未配置时意外闪烁）。
    var blink_on = true;
    var blink_last_ms: i64 = 0;
    const blink_interval_ms: i64 = 530;
    var last_title: [256]u8 = undefined;
    var last_title_len: usize = 0;

    // 鼠标选区状态
    var drag = false;
    var anchor_x: c_int = 0;
    var anchor_y: c_int = 0;
    var click_count: u32 = 0;
    var click_ms: i64 = 0;
    var click_x: c_int = -1;
    var click_y: c_int = -1;

    // 快照节流：最多每 50ms 落一次盘，但保证末态一定落盘（见循环里的 flush）
    var last_dump: i64 = 0;
    var dump_dirty = false;

    while (running) {
        var activity = false;

        // 配置热加载（[general] live_config_reload）：节流 400ms，只做一次 stat
        if (maybeReloadConfig(alloc, &reload_arena, win, &cfg, cfg_src, term)) {
            needs_present = true;
            dump_dirty = true;
            cursor_paint = cursorPaint(&cfg);
        }

        var ev: w32.Event = undefined;
        while (w32.w32_next_event(win, &ev) != 0) {
            activity = true;
            switch (ev.type) {
                EV_CLOSE => running = false,
                EV_FOCUS => {
                    focused = ev.x != 0;
                    needs_present = true;
                },
                EV_KEY => {
                    handleKey(term, win, &writer, &ev, &cfg, alloc);
                    needs_present = true;
                },
                EV_COPY => {
                    // 控制字符（0x03）的回声由平台层吞掉，这里只管复制
                    copyToClipboard(term, &writer);
                },
                EV_PASTE => {
                    pasteFromClipboard(term, win, alloc);
                    needs_present = true;
                },
                EV_DROP => {
                    handleDrop(term, win, alloc);
                    needs_present = true;
                },
                EV_CHAR => {
                    if (!handleKeybinding(term, &writer, win, &cfg, alloc, ev.vk, ev.state)) {
                        const cp: u32 = ev.codepoint;
                        var tmp: [4]u8 = undefined;
                        const n = std.unicode.utf8Encode(@intCast(cp), &tmp) catch 0;
                        if (n > 0) writeInput(term, win, tmp[0..n]);
                    }
                    needs_present = true;
                },
                EV_RESIZE => {
                    const new_cols = ev.cols;
                    const new_rows = ev.rows;
                    if (new_cols != cols or new_rows != rows) {
                        resizeTerm(alloc, term, win, &cells, &cols, &rows, new_cols, new_rows);
                    }
                    // DPI/字体变化时行列数可能不变，但格子像素尺寸会变。
                    w32.w32_cell_size(win, &cell_w, &cell_h);
                    needs_present = true;
                },
                EV_WHEEL => {
                    handleWheel(term, &writer, win, &ev, cell_w, cell_h, &cfg, alloc);
                    needs_present = true;
                },
                EV_MOUSE => {
                    handleMouse(term, win, &writer, &ev, cell_w, cell_h, &cfg, alloc, .{
                        .drag = &drag,
                        .anchor_x = &anchor_x,
                        .anchor_y = &anchor_y,
                        .click_count = &click_count,
                        .click_ms = &click_ms,
                        .click_x = &click_x,
                        .click_y = &click_y,
                    });
                    needs_present = true;
                },
                else => {},
            }
        }

        // 子进程输出：每轮最多 64 块，避免高输出持续可用时饿死窗口事件。
        const erase_fix_on = if (getenv("LEANTTY_CONPTY_ERASE_FIX")) |p|
            !std.mem.eql(u8, std.mem.span(p), "0")
        else
            true;
        const cursor_fix_on = if (getenv("LEANTTY_CONPTY_CURSOR_FIX")) |p|
            !std.mem.eql(u8, std.mem.span(p), "0")
        else
            true;
        conpty_fix_fixer.erase_fix = erase_fix_on;
        conpty_fix_fixer.cursor_fix = cursor_fix_on;
        const fix_on = erase_fix_on or cursor_fix_on;
        var read_chunks: u32 = 0;
        while (read_chunks < 64) : (read_chunks += 1) {
            const n = w32.w32_read(win, &out_buf, out_buf.len);
            if (n < 0) {
                running = false;
                break;
            }
            if (n == 0) {
                // 子进程退出后仍可能有管道缓冲；只有读空后才结束，避免丢掉最后输出。
                if (w32.w32_alive(win) == 0) running = false;
                break;
            }
            // LEANTTY_OUT_DUMP 记录 ConPTY 原始字节，必须在补丁处理之前写入。
            if (out_dump) |f| {
                _ = w32.w32_fwrite(&out_buf, 1, @intCast(n), f);
            }
            var chunk: []const u8 = out_buf[0..@intCast(n)];
            // ConPTY 的行重写（cmd 补全重画输入行）擦除不足，会留下上一轮的尾巴，
            // 见 src/conptyfix.zig 的说明；这里给那类重写补一个 ESC[K。
            // LEANTTY_CONPTY_ERASE_FIX=0 可关闭（默认开启）。
            // 光标列纠正默认开（`LEANTTY_CONPTY_CURSOR_FIX=0` 关）：
            // ConPTY 某些路径按"字符数"算输入行光标列，含中文时每行差"宽字符个数"格，
            // 表现是"删几个字后光标和文字之间出现空隙"。见 conptyfix 的 textMetrics()。
            if (fix_on) {
                // 两类补丁独立开关；缓冲不足会显式返回错误，不会静默截断输出。
                chunk = try conpty_fix_fixer.feed(chunk, fix_buf[0..]);
            }
            term.feed(chunk);
            activity = true;
        }
        if (fix_on) {
            // B 式文本没有终止序列；在一轮连续 read 全部排空后立即显示并清尾，
            // 避免把 ESC[K 插进同一突发中的 UTF-8/字素簇边界。
            const pending = try conpty_fix_fixer.flushPending(fix_buf[0..]);
            term.feed(pending);
        }
        if (!running and fix_on) {
            const tail = try conpty_fix_fixer.flush(fix_buf[0..]);
            term.feed(tail);
        }

        if (activity) dump_dirty = true;

        // 闪烁计时：到点翻转并重绘（空闲时也要跑，否则光标永远停在亮态）
        if (cfg.cursor_blink) {
            const now = nowMs();
            if (blink_last_ms == 0 or now - blink_last_ms >= blink_interval_ms) {
                blink_last_ms = now;
                blink_on = !blink_on;
                needs_present = true;
                // 闪烁也算内容变化：否则 APP_DUMP_SNAPSHOT 会停在上一相位，
                // e2e 只能读到陈旧的 cursor_visible（实测过）。
                dump_dirty = true;
            }
        } else {
            blink_on = true;
        }

        // 拖选自动滚动：指针贴住视口上/下边缘时，即使鼠标不再移动也持续滚动并扩展选区
        if (drag_mode != .none and drag_edge != 0) {
            const now = nowMs();
            if (now - drag_edge_last_ms >= 30) {
                drag_edge_last_ms = now;
                term.scrollDelta(if (drag_edge > 0) 2 else -2);
                const edge_rows: c_int = @intCast(term.rows());
                extendDrag(term, @max(drag_edge_x, 0), if (drag_edge > 0) edge_rows - 1 else 0);
                needs_present = true;
            }
        }

        if (activity or needs_present) {
            try term.update();
            if (cfg.dynamic_title) {
                const title = term.term.title.items;
                const changed = title.len != last_title_len or
                    !std.mem.eql(u8, title, last_title[0..last_title_len]);
                if (changed) {
                    const n = @min(title.len, last_title.len - 1);
                    @memcpy(last_title[0..n], title[0..n]);
                    last_title_len = n;
                    last_title[n] = 0;
                    w32.w32_set_title(win, @ptrCast(&last_title));
                }
            }
            presentFrame(term, cells, win, @intCast(cols), @intCast(rows), cell_h, focused, blink_on, cursor_paint);
            needs_present = false;
        }

        // 快照：内容变化后最多等 50ms 落盘；即使此后不再有输出，也一定会写一次，
        // 避免自动化测试读到"上一帧"的旧内容（实测过：首帧先落地、后续被节流吞掉）。
        if (cfg.dump_path) |path| {
            const now = nowMs();
            if (dump_dirty and now - last_dump >= 50) {
                last_dump = now;
                dump_dirty = false;
                dumpSnapshot(alloc, path, term, blink_on);
            }
        }

        if (!running) break;
        // 轮询节流：ConPTY 输出靠这条路径拉取，1ms 足够跟上交互输出。
        Sleep(if (activity) 1 else 4);
    }

    // 退出前再落一次快照，避免最后几帧内容丢失
    if (cfg.dump_path) |path| dumpSnapshot(alloc, path, term, blink_on);
}

/// LEANTTY_KDBG=1 时把诊断打到 stderr（0.1.5 起 GUI 子系统下由
/// w32_init_console 的 freopen 接到 LEANTTY_KDBG_FILE）。
fn kdbg(comptime fmt: []const u8, args: anytype) void {
    if (getenv("LEANTTY_KDBG") != null) std.debug.print(fmt, args);
}

fn writeInput(term: *vt.Wrapper, win: ?*anyopaque, bytes: []const u8) void {
    if (bytes.len == 0) return;
    if (bytes.len > std.math.maxInt(c_int)) {
        std.debug.print("leantty: ConPTY 输入过长，已拒绝\n", .{});
        return;
    }
    followBottom(term);
    if (w32.w32_write(win, bytes.ptr, @intCast(bytes.len)) != 0)
        std.debug.print("leantty: ConPTY 输入队列超限或写入失败\n", .{});
}

fn followBottom(term: *vt.Wrapper) void {
    if (term.alternate() or term.mouseReporting()) return;
    term.scrollBottom();
}

// ---------------------------------------------------------------------------
// 键盘
// ---------------------------------------------------------------------------

/// Win32 虚拟键码 → ghostty 的物理键。返回 null 表示交给文本通道（WM_CHAR）。
fn functionKey(idx: c_uint) gh.input.Key {
    return @fromBackingInt(@intCast(@backingInt(gh.input.Key.f1) + @as(c_int, @intCast(idx))));
}

fn digitKey(idx: c_uint) gh.input.Key {
    return @fromBackingInt(@intCast(@backingInt(gh.input.Key.digit_0) + @as(c_int, @intCast(idx))));
}

fn letterKey(idx: c_uint) gh.input.Key {
    return @fromBackingInt(@intCast(@backingInt(gh.input.Key.key_a) + @as(c_int, @intCast(idx))));
}

/// Alt 组合要带字符正文（ghostty 的 legacy 编码靠 utf8 生成 ESC 前缀）。
/// 只覆盖美式布局的有 ASCII 字符的键；Alt+其他键按无字符处理。
fn vkAsciiChar(vk: c_uint, shift: bool) ?u21 {
    if (vk >= 0x41 and vk <= 0x5A) {
        const base: u21 = @intCast('a' + (vk - 0x41));
        return if (shift) base - 32 else base;
    }
    if (vk >= 0x30 and vk <= 0x39) {
        const digits = "0123456789";
        const shifted = ")!@#$%^&*(";
        return if (shift) shifted[vk - 0x30] else digits[vk - 0x30];
    }
    if (vk == 0x20) return ' ';
    const pair: ?[2]u8 = switch (vk) {
        0xBA => .{ ';', ':' },
        0xBB => .{ '=', '+' },
        0xBC => .{ ',', '<' },
        0xBD => .{ '-', '_' },
        0xBE => .{ '.', '>' },
        0xBF => .{ '/', '?' },
        0xC0 => .{ '`', '~' },
        0xDB => .{ '[', '{' },
        0xDC => .{ '\\', '|' },
        0xDD => .{ ']', '}' },
        0xDE => .{ '\'', '"' },
        else => null,
    };
    if (pair) |p| return if (shift) p[1] else p[0];
    return null;
}

fn keyMatches(spec_key: []const u8, vk: c_uint) bool {
    if (spec_key.len == 1) {
        const c = spec_key[0];
        if (c >= 'a' and c <= 'z') return vk == c - 'a' + 'A';
        if (c >= 'A' and c <= 'Z') return vk == c;
        if (c >= '0' and c <= '9') return vk == c;
    }
    const named = .{
        .{ "PageUp", @as(c_uint, 0x21) },
        .{ "PageDown", @as(c_uint, 0x22) },
        .{ "Home", @as(c_uint, 0x24) },
        .{ "End", @as(c_uint, 0x23) },
        .{ "Insert", @as(c_uint, 0x2D) },
        .{ "Delete", @as(c_uint, 0x2E) },
        .{ "Escape", @as(c_uint, 0x1B) },
        .{ "Enter", @as(c_uint, 0x0D) },
        .{ "Tab", @as(c_uint, 0x09) },
        .{ "Space", @as(c_uint, 0x20) },
    };
    inline for (named) |entry| {
        if (std.mem.eql(u8, spec_key, entry[0])) return vk == entry[1];
    }
    return false;
}

/// 把"必须是按键事件"的键（Tab / Enter / Backspace / Esc）以 win32 输入记录发给 ConPTY。
///
/// 格式（OpenConsole 的 win32-input-mode）：`CSI Vk;Sc;Uc;Kd;Cs;Rc _`
///   Vk=虚拟键码 · Sc=扫描码 · Uc=Unicode · Kd=1 按下/0 抬起 · Cs=控制键状态 · Rc=重复次数
/// 只处理**不带修饰键**的裸键：带修饰的组合仍走文本路径（既有行为已验证）。
/// 返回 true 表示已投递，调用方不要再编码。
fn sendWin32InputRecord(term: *vt.Wrapper, win: ?*anyopaque, ev: *const w32.Event) bool {
    // 默认开启（0.1.24 实机确认：不发记录时 cmd 的 Tab 补全会被当成"插入制表符"而换行）。
    // LEANTTY_WIN_INPUT_RECORDS=0 可退回旧行为；=both 会多发一条"抬起"记录（A/B 用）。
    const mode = if (getenv("LEANTTY_WIN_INPUT_RECORDS")) |p| std.mem.span(p) else "1";
    if (std.mem.eql(u8, mode, "0")) return false;
    if (w32.w32_win32_input_mode() == 0) return false;
    if ((ev.state & (1 | 2 | 4)) != 0) return false;
    // 子进程启用 kitty 键盘协议（pi / neovim 这类 TUI）时不要发记录：
    // 那种程序自己解析输入字节，收到 `ESC[9;15;9;1;0;1_` 会当成字面文本。
    if (term.term.screens.active.kitty_keyboard.current().int() != 0) return false;
    // 只处理 Tab：它是唯一"必须作为按键事件"的键（cmd 补全读 VK_TAB）。
    // Enter/Backspace/Esc 以字节形式发送时，ConPTY 会正确转成按键事件，改发记录反而有风险
    // （见下面关于 VT 输入模式的说明）。
    const uc: u32 = switch (ev.vk) {
        0x09 => 9, // VK_TAB
        else => return false,
    };
    const sc: u32 = 0x0F; // Tab
    var buf: [64]u8 = undefined;
    const down = std.fmt.bufPrint(&buf, "\x1b[{d};{d};{d};1;0;1_", .{ ev.vk, sc, uc }) catch return false;
    writeInput(term, win, down);
    // 只发"按下"记录：早前 down+up 两条都发，cmd 会把抬起也当成一次按键，
    // 于是一次 Tab 触发两轮补全——长文件名补完立刻跳到下一个候选，
    // 屏幕上就留下前一个（长）名字的尾巴（用户实测"切到短名时还显示旧字"）。
    // 需要复现旧行为时用 LEANTTY_WIN_INPUT_RECORDS=both。
    if (std.mem.eql(u8, mode, "both")) {
        var buf2: [64]u8 = undefined;
        const up = std.fmt.bufPrint(&buf2, "\x1b[{d};{d};{d};0;0;1_", .{ ev.vk, sc, uc }) catch return false;
        writeInput(term, win, up);
    }
    kdbg("[win] record vk={x} uc={d}\n", .{ ev.vk, uc });
    return true;
}

fn handleKeybinding(
    term: *vt.Wrapper,
    writer: *std.Io.Writer.Allocating,
    win: ?*anyopaque,
    cfg: *const config.Config,
    alloc: std.mem.Allocator,
    vk: c_uint,
    state: c_uint,
) bool {
    const shift = (state & 1) != 0;
    const ctrl = (state & 2) != 0;
    const alt = (state & 4) != 0;
    for (cfg.keybindings) |maybe| {
        const binding = maybe orelse continue;
        var spec_buf: [128]u8 = undefined;
        const spec_text: []const u8 = if (binding.mods.len == 0)
            binding.key
        else blk: {
            const joined = std.fmt.bufPrint(&spec_buf, "{s}+{s}", .{ binding.mods, binding.key }) catch break :blk binding.key;
            break :blk joined;
        };
        const spec = keybind.parse(spec_text) orelse continue;
        if (spec.ctrl != ctrl or spec.shift != shift or spec.alt != alt) continue;
        if (!keyMatches(spec.key, vk)) continue;
        const action = keybind.actionFromName(binding.action) orelse continue;
        switch (action) {
            .copy => copyToClipboard(term, writer),
            .paste, .paste_selection => pasteFromClipboard(term, win, alloc),
            .expand_selection => {},
            .scroll_page_up => term.scrollDelta(-@as(isize, term.rows())),
            .scroll_page_down => term.scrollDelta(@as(isize, term.rows())),
            .scroll_top => term.scrollTop(),
            .scroll_bottom => term.scrollBottom(),
            .quit => std.process.exit(0),
        }
        return true;
    }
    return false;
}

fn handleKey(
    term: *vt.Wrapper,
    win: ?*anyopaque,
    writer: *std.Io.Writer.Allocating,
    ev: *const w32.Event,
    cfg: *const config.Config,
    alloc: std.mem.Allocator,
) void {
    const shift = (ev.state & 1) != 0;
    const ctrl = (ev.state & 2) != 0;
    const alt = (ev.state & 4) != 0;

    // 配置绑定优先于内置快捷键和编码器，与 Linux 侧一致。EV_KEY 与 EV_CHAR 都走这里，
    // 否则普通单键/Shift+单键只产生 WM_CHAR，永远不会命中配置。
    if (handleKeybinding(term, writer, win, cfg, alloc, ev.vk, ev.state)) return;

    // 插入键区的剪贴板惯例（与 Linux 侧一致）：Ctrl+Insert = 复制、Shift+Insert = 粘贴。
    // 必须在编码前返回，否则 CSI 2~ 会同时发给子进程。
    if (ev.vk == 0x2D) { // VK_INSERT
        if (ctrl and !shift and !alt) {
            copyToClipboard(term, writer);
            return;
        }
        if (shift and !ctrl and !alt) {
            pasteFromClipboard(term, win, alloc);
            return;
        }
    }

    // Shift+PgUp/PgDn/Home/End：与 Linux/alacritty 一致的 scrollback 快捷键。
    // 必须在编码前拦截，否则这些组合会作为 CSI 5;2~/6;2~ 发给子进程。
    if (winkey.scrollActionFor(ev.vk, shift, ctrl, alt)) |action| {
        switch (action) {
            .page_up => term.scrollDelta(-@as(isize, term.rows())),
            .page_down => term.scrollDelta(@as(isize, term.rows())),
            .top => term.scrollTop(),
            .bottom => term.scrollBottom(),
        }
        return;
    }

    // WIN32_INPUT_MODE 下，ConPTY 把输入流当"记录 + 字面文本"解释：裸 `\t` 会作为
    // **文本**插进子进程的输入缓冲，cmd.exe 的补全要的是"Tab 按键"（VK_TAB 的 KEY_EVENT），
    // 于是补全不触发、光标被字面制表符推到下一行（用户实测：Tab 补全新起一行）。
    // 这里对少数"必须是按键事件"的键改发 win32 输入记录 `CSI Vk;Sc;Uc;Kd;Cs;Rc _`。
    // 先由 LEANTTY_WIN_INPUT_RECORDS=1 开启，实机 A/B 之后再决定是否默认打开。
    if (sendWin32InputRecord(term, win, ev)) return;

    const key = winkey.vkToKey(ev.vk) orelse return;

    // 字符正文：ghostty 的编码器要用它做三件事——
    //   1) legacy 下 Ctrl+<char> → C0（`0x01`）；
    //   2) kitty 协议下 Ctrl/Alt+<char> → CSI u（`ESC[97;5u` / `ESC[120;3u`）；
    //   3) Alt 组合的 ESC 前缀。
    // 之前只在 Alt 时填，Ctrl+字母于是编不出 CSI u（第七轮实机对比 Rust 发现）。
    // 这里与 Linux 侧 `handleKey` 同口径：可打印键总是填 unshifted + utf8。
    var utf8_buf: [4]u8 = undefined;
    var utf8: []const u8 = "";
    var unshifted: u21 = 0;
    if (vkAsciiChar(ev.vk, false)) |base| {
        unshifted = base;
        const ch = vkAsciiChar(ev.vk, shift) orelse base;
        const n = std.unicode.utf8Encode(ch, &utf8_buf) catch 0;
        if (n > 0) utf8 = utf8_buf[0..n];
    }

    const event: gh.input.KeyEvent = .{
        .action = .press,
        .key = key,
        .mods = .{ .shift = shift, .ctrl = ctrl, .alt = alt },
        .consumed_mods = .{
            .shift = shift and unshifted != 0 and utf8.len > 0 and
                (vkAsciiChar(ev.vk, true) orelse unshifted) != unshifted,
        },
        .unshifted_codepoint = if (utf8.len > 0) unshifted else 0,
        .utf8 = utf8,
    };

    var opts = gh.input.KeyEncodeOptions.fromTerminal(&term.term);
    // Alt 作为 ESC 前缀（xterm 默认行为；Windows 侧没有 option-as-alt 的歧义）
    opts.alt_esc_prefix = true;
    // 回退到 inbox conhost（没有 conpty.dll）时 CSI-u 会被丢掉——子进程明明开了 kitty
    // 协议，按协议发反而一个字节都到不了（第八轮实机：Ctrl+C 变成"什么都不发"）。
    // 强制清零回到 legacy 编码（0x03/0x01），与 0.1.18 一致。
    opts.kitty_flags = winkey.gateKittyFlags(
        @TypeOf(opts.kitty_flags),
        w32.w32_conpty_openconsole() != 0,
        opts.kitty_flags,
    );

    writer.clearRetainingCapacity();
    gh.input.encodeKey(&writer.writer, event, opts) catch return;
    const bytes = writer.written();
    kdbg("[win] key vk={x} kitty={d} len={d}\n", .{ ev.vk, opts.kitty_flags.int(), bytes.len });
    for (bytes) |b| kdbg("{x:0>2} ", .{b});
    kdbg("\n", .{});
    if (bytes.len > 0) writeInput(term, win, bytes);
}

// ---------------------------------------------------------------------------
// 剪贴板
// ---------------------------------------------------------------------------

fn copyToClipboard(term: *vt.Wrapper, writer: *std.Io.Writer.Allocating) void {
    writer.clearRetainingCapacity();
    const ok = term.copySelection(&writer.writer) catch false;
    const text = writer.written();
    if (ok and text.len > 0) w32.w32_clipboard_write(text.ptr, @intCast(text.len));
}

fn pasteFromClipboard(term: *vt.Wrapper, win: ?*anyopaque, alloc: std.mem.Allocator) void {
    // 剪贴板可能远大于静态缓冲：w32_clipboard_read 在 cap 不足时返回
    // -(需要字节数 + 1)，这里按需扩容重读（之前直接把截断当成功，
    // 表现为“长文本粘贴丢失/什么都不发生”）。
    var heap: ?[]u8 = null;
    defer if (heap) |h| alloc.free(h);

    var n = w32.w32_clipboard_read(&paste_buf, paste_buf.len);
    var raw: []u8 = &paste_buf;
    if (n <= -2) {
        const need: usize = @intCast(-(n + 1));
        const buf = alloc.alloc(u8, need + 2) catch return;
        heap = buf;
        raw = buf;
        n = w32.w32_clipboard_read(buf.ptr, @intCast(buf.len));
    }
    if (n <= 0) return;

    // 载荷归一（见 paste.zig）：NUL 丢弃、CRLF/CR/LF → CR；
    // 对端要求 bracketed paste 时再用 LF 代替 CR（ConPTY 会丢 200~/201~ 并把 CR 变双 CR）。
    const src_len: usize = @intCast(n);
    const bracketed = term.bracketedPaste();
    const len = paste.normalize(raw[0..src_len], bracketed);
    if (len == 0) return;

    // 必须**一次性**写入整段（含 bracketed paste 的包裹序列）。
    // ConPTY 的输入侧是 VT 解析器：WriteFile 一次 = 一个输入批次，
    // 批尾不完整的转义序列会被当成散键（ESC → Escape，"[200~" 变成字面字符），
    // 于是程序收不到 ?2004 包裹、把每个换行当 Enter —— 表现为"多行粘贴逐行提交"
    // （用户实机 0.1.7 复现；Linux 直写 PTY 主端，无此问题，见 REPORT 6.56）。
    kdbg("[win] paste len={d} bracketed={}\n", .{ len, bracketed });
    const pre: []const u8 = if (bracketed) "\x1b[200~" else "";
    const post: []const u8 = if (bracketed) "\x1b[201~" else "";
    const total = pre.len + len + post.len;
    var stack_buf: [8192]u8 = undefined;
    var out_heap: ?[]u8 = null;
    defer if (out_heap) |h| alloc.free(h);
    const out: []u8 = if (total <= stack_buf.len) stack_buf[0..total] else blk: {
        const b = alloc.alloc(u8, total) catch {
            // 分配失败：退回逐段写（至少不会完全丢粘贴），并留下诊断
            if (bracketed) writeInput(term, win, pre);
            writeInput(term, win, raw[0..len]);
            if (bracketed) writeInput(term, win, post);
            return;
        };
        out_heap = b;
        break :blk b;
    };
    @memcpy(out[0..pre.len], pre);
    @memcpy(out[pre.len..][0..len], raw[0..len]);
    @memcpy(out[pre.len + len ..][0..post.len], post);
    writeInput(term, win, out);
}

/// 拖放文件：把落下的路径写进 PTY。
///
/// 与 alacritty 同口径（`paste(&(path + " "), true)`）：每个路径后面跟一个空格，
/// 程序开了 bracketed paste 时整段被 `ESC[200~ … ESC[201~` 包裹。
/// 多个文件由平台层用空格连接，所以连着拖几个文件得到 "a b "，可以直接当命令行用。
fn handleDrop(term: *vt.Wrapper, win: ?*anyopaque, alloc: std.mem.Allocator) void {
    var len: c_int = 0;
    const ptr = w32.w32_drop_take(win, &len) orelse return;
    defer w32.w32_drop_done(win);
    if (len <= 0) return;
    const text = ptr[0..@intCast(len)];
    followBottom(term);
    const bracketed = term.bracketedPaste();
    // 必须一次写入：ConPTY 输入侧是 VT 解析器，批尾不完整的转义序列会被当成散键
    // （与粘贴同一坑，见 pasteFromClipboard 的注释与 REPORT 6.56）。
    const pre: []const u8 = if (bracketed) "\x1b[200~" else "";
    const post: []const u8 = if (bracketed) "\x1b[201~" else "";
    const total = pre.len + text.len + post.len;
    var stack_buf: [8192]u8 = undefined;
    if (total <= stack_buf.len) {
        @memcpy(stack_buf[0..pre.len], pre);
        @memcpy(stack_buf[pre.len..][0..text.len], text);
        @memcpy(stack_buf[pre.len + text.len ..][0..post.len], post);
        writeInput(term, win, stack_buf[0..total]);
        return;
    }
    const heap = alloc.alloc(u8, total) catch {
        if (bracketed) writeInput(term, win, pre);
        writeInput(term, win, text);
        if (bracketed) writeInput(term, win, post);
        return;
    };
    defer alloc.free(heap);
    @memcpy(heap[0..pre.len], pre);
    @memcpy(heap[pre.len..][0..text.len], text);
    @memcpy(heap[pre.len + text.len ..][0..post.len], post);
    writeInput(term, win, heap);
}

// ---------------------------------------------------------------------------
// 鼠标
// ---------------------------------------------------------------------------

fn modsOf(ev: *const w32.Event) gh.input.KeyMods {
    return .{
        .shift = (ev.state & 1) != 0,
        .ctrl = (ev.state & 2) != 0,
        .alt = (ev.state & 4) != 0,
    };
}

fn buttonOf(b: c_uint) ?gh.input.MouseButton {
    return switch (b) {
        BTN_LEFT => .left,
        BTN_RIGHT => .right,
        BTN_MIDDLE => .middle,
        else => null,
    };
}

fn encodeMouseEvent(
    term: *vt.Wrapper,
    win: ?*anyopaque,
    writer: *std.Io.Writer.Allocating,
    action: gh.input.MouseAction,
    button: ?gh.input.MouseButton,
    mods: gh.input.KeyMods,
    x_px: c_int,
    y_px: c_int,
    any_pressed: bool,
    cell_w: c_int,
    cell_h: c_int,
) void {
    const event: gh.input.MouseEncodeEvent = .{
        .action = action,
        .button = button,
        .mods = mods,
        .pos = .{ .x = @floatFromInt(x_px), .y = @floatFromInt(y_px) },
    };
    writer.clearRetainingCapacity();
    term.encodeMouseEx(
        event,
        @intCast(term.rs.cols),
        @intCast(term.rs.rows),
        @intCast(cell_w),
        @intCast(cell_h),
        any_pressed,
        &writer.writer,
    ) catch return;
    const bytes = writer.written();
    if (bytes.len > 0) writeInput(term, win, bytes);
}

const ClickState = struct {
    drag: *bool,
    anchor_x: *c_int,
    anchor_y: *c_int,
    click_count: *u32,
    click_ms: *i64,
    click_x: *c_int,
    click_y: *c_int,
};

fn cellAt(ev: *const w32.Event, cell_w: c_int, cell_h: c_int, cols: c_int, rows: c_int) struct { x: c_int, y: c_int } {
    var cx = if (cell_w > 0) @divTrunc(ev.x, cell_w) else 0;
    var cy = if (cell_h > 0) @divTrunc(ev.y, cell_h) else 0;
    if (cx < 0) cx = 0;
    if (cy < 0) cy = 0;
    const max_x = if (cols > 0) cols - 1 else 0;
    const max_y = if (rows > 0) rows - 1 else 0;
    if (cx > max_x) cx = max_x;
    if (cy > max_y) cy = max_y;
    return .{ .x = cx, .y = cy };
}

fn extendDrag(term: *vt.Wrapper, x: c_int, y: c_int) void {
    const cx: u16 = @intCast(@max(x, 0));
    const cy: u16 = @intCast(@max(y, 0));
    switch (drag_mode) {
        .none => {},
        .simple => {
            if (drag_anchor) |anchor| _ = term.selectFromAnchorMode(anchor, cx, cy, drag_rect);
        },
        .word => {
            const anchor = drag_range orelse return;
            const cur = term.wordRangeAt(cx, cy) orelse return;
            if (cur.start.before(anchor.start)) {
                term.setSelectionRange(.{ .start = cur.start, .end = anchor.end }, false);
            } else {
                term.setSelectionRange(.{ .start = anchor.start, .end = cur.end }, false);
            }
        },
        .line => {
            const anchor = drag_range orelse return;
            const cur = term.lineRangeAt(cx, cy) orelse return;
            if (cur.start.before(anchor.start)) {
                term.setSelectionRange(.{ .start = cur.start, .end = anchor.end }, false);
            } else {
                term.setSelectionRange(.{ .start = anchor.start, .end = cur.end }, false);
            }
        },
    }
}

fn openUri(uri: []const u8) void {
    if (!hyperlink.allowed(uri) or uri.len == 0 or uri.len >= 4096) return;
    var buf: [4096]u8 = undefined;
    @memcpy(buf[0..uri.len], uri);
    buf[uri.len] = 0;
    _ = w32.w32_open_url(@ptrCast(&buf));
}

fn scrollbarDragTo(term: *vt.Wrapper, y: c_int, cell_h: c_int, rows: c_int) void {
    const sb = term.scrollbar();
    const track_h: u32 = @intCast(@max(rows, 1) * @max(cell_h, 1));
    if (sb.total <= sb.len or track_h == 0) return;
    term.scrollToOffset(sbgeo.offsetForY(@intCast(@max(y, 0)), sb.total, sb.len, track_h));
}

fn handleMouse(
    term: *vt.Wrapper,
    win: ?*anyopaque,
    writer: *std.Io.Writer.Allocating,
    ev: *const w32.Event,
    cell_w: c_int,
    cell_h: c_int,
    cfg: *const config.Config,
    alloc: std.mem.Allocator,
    st: ClickState,
) void {
    const cols: c_int = @intCast(term.rs.cols);
    const rows: c_int = @intCast(term.rs.rows);
    const pos = cellAt(ev, cell_w, cell_h, cols, rows);
    const shift = (ev.state & 1) != 0;
    const ctrl = (ev.state & 2) != 0;
    kdbg("[mouse] act={d} btn={d} cell=({d},{d}) drag={} cnt={d} anchor=({d},{d}) sel={}\n", .{
        ev.action,     ev.button,     pos.x,               pos.y, st.drag.*, st.click_count.*,
        st.anchor_x.*, st.anchor_y.*, term.hasSelection(),
    });

    // 开启鼠标上报时，Shift 强制回到本地选择语义（alacritty 同口径）。
    if (term.mouseReporting() and !shift) {
        const action: gh.input.MouseAction = switch (ev.action) {
            MOUSE_PRESS => .press,
            MOUSE_RELEASE => .release,
            else => .motion,
        };
        encodeMouseEvent(
            term,
            win,
            writer,
            action,
            buttonOf(ev.button),
            modsOf(ev),
            ev.x,
            ev.y,
            ev.action != MOUSE_RELEASE,
            cell_w,
            cell_h,
        );
        return;
    }

    switch (ev.action) {
        MOUSE_PRESS => {
            // 鼠标绑定（[[mouse.bindings]]）：与 Linux 侧同一套配置口径。
            if (ev.button != BTN_LEFT) {
                const name = switch (ev.button) {
                    BTN_RIGHT => "Right",
                    BTN_MIDDLE => "Middle",
                    else => "",
                };
                if (mouseAction(cfg.mouse_bindings, name)) |act| {
                    switch (act) {
                        .copy => copyToClipboard(term, writer),
                        .paste, .paste_selection => pasteFromClipboard(term, win, alloc),
                        .expand_selection => _ = term.extendSelectionTo(@intCast(pos.x), @intCast(pos.y)),
                        .scroll_page_up => term.scrollDelta(-@as(isize, term.rows())),
                        .scroll_page_down => term.scrollDelta(@as(isize, term.rows())),
                        .scroll_top => term.scrollTop(),
                        .scroll_bottom => term.scrollBottom(),
                        .quit => std.process.exit(0),
                    }
                    return;
                }

                // 换按键会重置连击链。
                st.click_count.* = 0;
                st.click_ms.* = nowMs();

                // alacritty 默认：右键 ExpandSelection，中键 PasteSelection。
                if (ev.button == BTN_RIGHT) {
                    if (term.hasSelection()) _ = term.extendSelectionTo(@intCast(pos.x), @intCast(pos.y));
                    return;
                }
                if (ev.button == BTN_MIDDLE) {
                    pasteFromClipboard(term, win, alloc);
                    return;
                }
                return;
            }
            // 右缘滚动条条带：开始拖动，不当作选区起点。
            const pixel_w: i64 = @as(i64, cols) * @as(i64, cell_w) + @as(i64, sbgeo.width);
            if (sbgeo.hitsBar(@intCast(ev.x), @intCast(@max(pixel_w, 1)))) {
                const sb = term.scrollbar();
                if (sb.total > sb.len) {
                    scrollbar_drag = true;
                    scrollbarDragTo(term, ev.y, cell_h, rows);
                }
                st.drag.* = false;
                drag_mode = .none;
                drag_range = null;
                drag_rect = false;
                drag_edge = 0;
                drag_anchor = null;
                return;
            }
            if (ctrl) {
                if (term.hyperlinkAt(@intCast(pos.x), @intCast(pos.y))) |uri| {
                    if (hyperlink.allowed(uri)) {
                        openUri(uri);
                        return;
                    }
                }
            }
            const now = nowMs();
            if (now - st.click_ms.* < 400) {
                st.click_count.* += 1;
            } else {
                st.click_count.* = 1;
            }
            st.click_ms.* = now;
            st.click_x.* = pos.x;
            st.click_y.* = pos.y;

            if (ctrl) {
                // Ctrl+左键：矩形块选择（alacritty SelectionType::Block）。
                last_press_count = 1;
                st.drag.* = true;
                st.anchor_x.* = pos.x;
                st.anchor_y.* = pos.y;
                drag_anchor = term.selectAnchor(@intCast(@max(pos.x, 0)), @intCast(@max(pos.y, 0)));
                drag_edge = 0;
                drag_mode = .simple;
                drag_range = null;
                drag_rect = true;
                term.clearSelection();
            } else switch (st.click_count.*) {
                1 => {
                    last_press_count = 1;
                    st.drag.* = true;
                    st.anchor_x.* = pos.x;
                    st.anchor_y.* = pos.y;
                    drag_anchor = term.selectAnchor(@intCast(@max(pos.x, 0)), @intCast(@max(pos.y, 0)));
                    drag_edge = 0;
                    drag_mode = .simple;
                    drag_range = null;
                    drag_rect = false;
                    term.clearSelection();
                },
                2 => {
                    last_press_count = 2;
                    if (term.selectWordAt(@intCast(pos.x), @intCast(pos.y))) {
                        st.drag.* = true;
                        st.anchor_x.* = pos.x;
                        st.anchor_y.* = pos.y;
                        drag_mode = .word;
                        drag_range = term.selectionRange();
                        drag_rect = false;
                    }
                },
                3 => {
                    last_press_count = 3;
                    if (term.selectLineAt(@intCast(pos.x), @intCast(pos.y))) {
                        st.drag.* = true;
                        st.anchor_x.* = pos.x;
                        st.anchor_y.* = pos.y;
                        drag_mode = .line;
                        drag_range = term.selectionRange();
                        drag_rect = false;
                    }
                    st.click_count.* = 3;
                },
                else => {
                    // alacritty 第四次点击回到 Click，而不是一直按三击处理。
                    if (st.click_count.* > 3) st.click_count.* = 1;
                    last_press_count = 1;
                    st.drag.* = true;
                    st.anchor_x.* = pos.x;
                    st.anchor_y.* = pos.y;
                    drag_anchor = term.selectAnchor(@intCast(@max(pos.x, 0)), @intCast(@max(pos.y, 0)));
                    drag_edge = 0;
                    drag_mode = .simple;
                    drag_range = null;
                    drag_rect = false;
                    term.clearSelection();
                },
            }
        },
        MOUSE_MOTION => {
            if (scrollbar_drag) {
                scrollbarDragTo(term, ev.y, cell_h, rows);
                return;
            }
            // 只在格子真的变了才建选区：Windows 在按下/抬起之间也会投递"没动"的
            // WM_MOUSEMOVE，若照此调用 selectRange 会留下 1 格选区（黑框），
            // 用户看到的就是"选完文字再点一下，选框不消失"（见 REPORT 6.53）。
            if (st.drag.*) {
                // 真的拖出格子了：这是拖拽选区，不是连击的一部分。
                // 否则"选完文字后马上单击"会被当成双击 → 选词 → 选框看起来没消失。
                if (pos.x != st.anchor_x.* or pos.y != st.anchor_y.*) st.click_count.* = 0;
                const vp_rows: c_int = @intCast(term.rows());
                if (pos.y <= 0) {
                    term.scrollDelta(-1);
                    drag_edge = -1;
                    drag_edge_x = pos.x;
                    extendDrag(term, @max(pos.x, 0), 0);
                } else if (pos.y >= vp_rows - 1) {
                    term.scrollDelta(1);
                    drag_edge = 1;
                    drag_edge_x = pos.x;
                    extendDrag(term, @max(pos.x, 0), vp_rows - 1);
                } else {
                    drag_edge = 0;
                    extendDrag(term, @max(pos.x, 0), @max(pos.y, 0));
                }
            }
        },
        MOUSE_RELEASE => {
            if (scrollbar_drag) {
                scrollbar_drag = false;
                st.drag.* = false;
                drag_mode = .none;
                drag_range = null;
                drag_rect = false;
                drag_edge = 0;
                drag_anchor = null;
                return;
            }
            if (ev.button == BTN_RIGHT) {
                drag_edge = 0;
                if (cfg.save_to_clipboard and term.hasSelection()) copyToClipboard(term, writer);
                return;
            }
            if (ev.button != BTN_LEFT) return;
            const was_drag = st.drag.*;
            st.drag.* = false;
            drag_edge = 0;
            drag_mode = .none;
            drag_range = null;
            drag_rect = false;
            if (last_press_count >= 2) {
                // 双击/三击：选区在按下时建立，释放时按 save_to_clipboard 复制。
                if (cfg.save_to_clipboard and term.hasSelection()) copyToClipboard(term, writer);
            } else if (!was_drag or (pos.x == st.anchor_x.* and pos.y == st.anchor_y.*)) {
                // 单击（没有拖出选区）：清掉可能残留的选区，行为与 Linux 侧一致。
                term.clearSelection();
            } else if (cfg.save_to_clipboard) {
                copyToClipboard(term, writer);
            }
            last_press_count = 0;
            drag_anchor = null;
        },
        else => {},
    }
}

/// [[mouse.bindings]] 里按键名找动作（Windows 按 keybind 统一动作表解析）。
fn mouseAction(bindings: [16]?config.MouseBinding, name: []const u8) ?keybind.Action {
    if (name.len == 0) return null;
    for (bindings) |maybe| {
        const mb = maybe orelse continue;
        if (mb.button.len == 0 or mb.action.len == 0) continue;
        if (!std.ascii.eqlIgnoreCase(mb.button, name)) continue;
        return keybind.actionFromName(mb.action);
    }
    return null;
}

fn handleWheel(
    term: *vt.Wrapper,
    writer: *std.Io.Writer.Allocating,
    win: ?*anyopaque,
    ev: *const w32.Event,
    cell_w: c_int,
    cell_h: c_int,
    cfg: *const config.Config,
    alloc: std.mem.Allocator,
) void {
    if (term.mouseReporting() and (ev.state & 1) == 0) {
        // 1000/1002/1006：滚轮按 button 4/5 上报
        const btn: gh.input.MouseButton = if (ev.delta > 0) .four else .five;
        encodeMouseEvent(term, win, writer, .press, btn, modsOf(ev), ev.x, ev.y, false, cell_w, cell_h);
        return;
    }
    const name = if (ev.delta > 0) "WheelUp" else "WheelDown";
    if (mouseAction(cfg.mouse_bindings, name)) |act| {
        switch (act) {
            .copy => copyToClipboard(term, writer),
            .paste, .paste_selection => pasteFromClipboard(term, win, alloc),
            .expand_selection => {},
            .scroll_page_up => term.scrollDelta(-@as(isize, term.rows())),
            .scroll_page_down => term.scrollDelta(@as(isize, term.rows())),
            .scroll_top => term.scrollTop(),
            .scroll_bottom => term.scrollBottom(),
            .quit => std.process.exit(0),
        }
        return;
    }
    const step: isize = @intCast(@max(cfg.scroll_multiplier, 1));
    term.scrollDelta(if (ev.delta > 0) -step else step);
}

// ---------------------------------------------------------------------------
// 尺寸 / 呈现 / 快照
// ---------------------------------------------------------------------------

fn resizeTerm(
    alloc: std.mem.Allocator,
    term: *vt.Wrapper,
    win: ?*anyopaque,
    cells: *[]w32.Cell,
    cols: *c_int,
    rows: *c_int,
    new_cols: c_int,
    new_rows: c_int,
) void {
    if (new_cols < 1 or new_rows < 1) return;
    const need: usize = @intCast(new_cols * new_rows);
    const new_cells = alloc.realloc(cells.*, need) catch return;
    cells.* = new_cells;
    cols.* = new_cols;
    rows.* = new_rows;
    term.resize(@intCast(new_cols), @intCast(new_rows));
    w32.w32_resize_pty(win, new_cols, new_rows);
}

/// 光标绘制的可选项（颜色覆盖）。形状与闪烁由 DECSCUSR + 配置决定。
const CursorPaint = struct {
    cursor_color: ?u32 = null,
    cursor_text_color: ?u32 = null,
};

fn cursorPaint(cfg: *const config.Config) CursorPaint {
    return .{
        .cursor_color = if (cfg.colors_cursor) |c|
            (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b
        else
            null,
        .cursor_text_color = if (cfg.colors_cursor_text) |c|
            (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b
        else
            null,
    };
}

/// DECSCUSR 形状 → 平台层枚举（0=bar 1=block 2=underline 3=hollow）。
/// 顺序只与 src/win32.c 的 switch 对齐，与 ghostty 的枚举值无关。
fn cursorShape(style: anytype) c_int {
    return switch (style) {
        .bar => 0,
        .underline => 2,
        .block_hollow => 3,
        else => 1,
    };
}

/// 配置热加载（`[general] live_config_reload`，与 Linux 侧同一套语义）。
///
/// Windows 的 `run()` 直接持有 `config.Config`：从默认值重建热加载字段，
/// 再叠加文件并重新应用 CLI/环境覆盖；进程级参数只提示需重启。
/// 进程级参数（行列数、scrollback、启动命令、ConPTY 实现）只提示需重启。
var reload_checked_ms: i64 = 0;
var reload_stamp: i64 = 0;
var reload_size: i64 = -1;
var reload_seen_once = false;

fn cloneRetainedConfig(alloc: std.mem.Allocator, cfg: *config.Config) !void {
    cfg.shell = try alloc.dupe(u8, cfg.shell);
    if (cfg.dump_path) |p| cfg.dump_path = try alloc.dupe(u8, p);
    if (cfg.command.len != 0) {
        const args = try alloc.alloc([]const u8, cfg.command.len);
        for (cfg.command, 0..) |arg, i| args[i] = try alloc.dupe(u8, arg);
        cfg.command = args;
    }
    if (cfg.reload_font_size) |p| cfg.reload_font_size = try alloc.dupe(u8, p);
    if (cfg.reload_font_family) |p| cfg.reload_font_family = try alloc.dupe(u8, p);
    if (cfg.reload_cell_w) |p| cfg.reload_cell_w = try alloc.dupe(u8, p);
    if (cfg.reload_cell_h) |p| cfg.reload_cell_h = try alloc.dupe(u8, p);
}

fn maybeReloadConfig(
    alloc: std.mem.Allocator,
    reload_arena: *std.heap.ArenaAllocator,
    win: ?*anyopaque,
    cfg: *config.Config,
    cfg_src: ?*config.Config,
    term: *vt.Wrapper,
) bool {
    if (!cfg.live_reload) return false;
    const path = config.watch_path orelse return false;
    const now = nowMs();
    if (reload_checked_ms != 0 and now - reload_checked_ms < 400) return false;
    reload_checked_ms = now;

    var pbuf: [512]u8 = undefined;
    if (path.len + 1 > pbuf.len) return false;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    var size: i64 = -1;
    const stamp = w32.w32_file_stamp(@ptrCast(&pbuf), &size);
    if (stamp < 0) return false;
    if (!reload_seen_once) {
        reload_seen_once = true;
        reload_stamp = stamp;
        reload_size = size;
        return false;
    }
    if (stamp == reload_stamp and size == reload_size) return false;
    reload_stamp = stamp;
    reload_size = size;
    if (size >= load_buf.len) {
        std.debug.print("config: 文件超过 {d} 字节，拒绝重新加载\n", .{load_buf.len});
        return false;
    }

    const raw = w32.w32_read_file(@ptrCast(&pbuf), load_buf[0..].ptr, @intCast(load_buf.len));
    if (raw <= 0) return false;
    const decoded = config.decodeText(load_buf[0..@intCast(raw)], &config_decode_buf) catch |err| {
        std.debug.print("config: 重新加载解码失败（{t}），保留原配置\n", .{err});
        return false;
    };

    // 从当前配置保留进程级字段，其余热加载字段先恢复默认，再叠加新文件。
    var next = cfg.*;
    next.resetReloadable();
    var next_arena = std.heap.ArenaAllocator.init(alloc);
    var keep_next_arena = false;
    defer if (!keep_next_arena) next_arena.deinit();
    const next_alloc = next_arena.allocator();
    var warnings: std.ArrayList(u8) = .empty;
    defer warnings.deinit(next_alloc);
    config.applyToml(&next, next_alloc, decoded, &warnings) catch |err| {
        std.debug.print("config: 重新加载失败（{t}），保留原配置\n", .{err});
        return false;
    };
    // resetReloadable 保留的进程级字段可能指向旧 arena；在释放旧 arena 前深拷贝。
    cloneRetainedConfig(next_alloc, &next) catch |err| {
        std.debug.print("config: 重新加载分配失败（{t}），保留原配置\n", .{err});
        return false;
    };
    if (next.reload_font_size) |v| config.apply(&next, "font_size", v);
    if (next.reload_font_family) |v| config.apply(&next, "font_family", v);
    if (next.reload_cell_w) |v| config.apply(&next, "cell_w", v);
    if (next.reload_cell_h) |v| config.apply(&next, "cell_h", v);
    if (!next.reload_font_size_px) {
        const px_f = @as(f64, @floatFromInt(next.font_size)) * 96.0 / 72.0;
        next.font_size = @min(@as(u32, @intFromFloat(@round(@max(px_f, 4.0)))), 512);
    }
    if (warnings.items.len > 0) std.debug.print("{s}", .{warnings.items});

    const restart_wanted = next.cols != cfg.cols or next.rows != cfg.rows or
        next.scrollback_lines != cfg.scrollback_lines or
        (next.command.len != 0 and cfg.command.len == 0);

    // 所有可失败操作都在替换 arena 前完成；失败时保留原配置。
    term.setColors(vtcolors.of(&next)) catch |err| {
        std.debug.print("config: 应用配色失败（{t}），保留原配置\n", .{err});
        return false;
    };
    term.setDefaultCursorStyle(@as(?config.CursorStyle, next.cursor_style orelse .block));

    // 1) 配色：term 已更新；其余每帧读取的全局在 arena 替换后更新。
    draw_bold_with_bright = next.colors_bold_bright;
    faint_enabled = next.colors_faint;
    faint_percent = @intFromFloat(std.math.clamp(next.colors_faint_opacity, 0.0, 1.0) * 100.0 + 0.5);
    bright_white_fg = if (next.colors_bright_white_fg) |c| (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b else null;
    selection_bg = if (next.colors_selection_bg) |c| (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b else null;
    selection_fg = if (next.colors_selection_fg) |c| (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | c.b else null;

    // 2) 字体：字号、家族、样式、回退链或格子尺寸变化时重建 FreeType。
    if (next.font_size != cfg.font_size or !fontConfigsEqual(&next, cfg) or
        next.cell_w != cfg.cell_w or next.cell_h != cfg.cell_h or
        next.font_synthetic_bold != cfg.font_synthetic_bold)
    {
        var next_fonts: WinFonts = undefined;
        next_fonts.init(&next);
        w32.w32_set_font(
            win,
            next_fonts.family,
            &next_fonts.styles,
            @intCast(next_fonts.styles.len),
            &next_fonts.fallback_ptrs,
            @intCast(next_fonts.n_fallbacks),
            @intCast(next.font_size),
            @intCast(next.cell_w orelse 0),
            @intCast(next.cell_h orelse 0),
        );
        w32.w32_set_synthetic_bold(win, if (next.font_synthetic_bold) 1 else 0);
    }

    // 3) 其他运行时开关
    term.setEscapeChars(next.selection_escape_chars orelse config.default_semantic_escape_chars);

    // 所有对旧 cfg/旧 arena 的读取（特别 fontConfigsEqual）都在替换前完成。
    reload_arena.deinit();
    reload_arena.* = next_arena;
    keep_next_arena = true;

    if (restart_wanted)
        std.debug.print("config: 以下改动需重启才生效（行列数/scrollback/启动命令）\n", .{});
    cfg.* = next;
    if (cfg_src) |src| src.* = next;
    std.debug.print("config: 已重新加载 {s}\n", .{path});
    // 调用方据此强制重绘 + 刷新 dump：否则窗口空闲时不重画，用户看到旧配色，
    // e2e 的 bg= 断言也一直读到旧值（实测就是这样卡住的）。
    return true;
}

/// LEANTTY_OUT_DUMP=<path>：把子进程输出（ConPTY → 我们）原样落盘的句柄。
var out_dump: ?*anyopaque = null;

/// conptyfix 的输出缓冲（比输入多几个 ESC[K]）。
var fix_buf: [320 * 1024]u8 = undefined;
/// conptyfix 的有状态修补器（跨块累积头部/文本）。
var conpty_fix_fixer: conptyfix.Fixer = .{};
var load_buf: [512 * 1024]u8 = undefined;
var config_decode_buf: [768 * 1024]u8 = undefined;

fn presentFrame(
    term: *vt.Wrapper,
    cells: []w32.Cell,
    win: ?*anyopaque,
    cols: c_int,
    rows: c_int,
    cell_h: c_int,
    focused: bool,
    blink_on: bool,
    paint: CursorPaint,
) void {
    const rs = &term.rs;
    const has_sel = term.hasSelection();
    const ucols: usize = @intCast(cols);
    const urows: usize = @intCast(rows);
    const default_bg = rgbToU32(rs.colors.background);
    const default_fg = rgbToU32(rs.colors.foreground);

    var y: usize = 0;
    while (y < urows) : (y += 1) {
        const row = rs.row_data.get(y);
        const row_cells = row.cells;
        // 选区高亮只以 "终端当前有没有选区" 为准：ghostty 的 RenderState.update
        // 在 selection == null 时不会重写各行的 row.selection，未重建的行会留下上一帧的
        // 区间 —— 表现为清掉选区后黑框仍在（见 FINDINGS-4 鼠标一节）。
        const sel = if (has_sel) row.selection else null;
        var x: usize = 0;
        while (x < ucols) : (x += 1) {
            const c = row_cells.get(x);
            const next_is_spacer = (x + 1 < ucols) and
                (row_cells.get(x + 1).raw.wide == .spacer_tail);
            const wide = c.raw.wide == .wide or next_is_spacer;

            const base: u32 = switch (c.raw.content_tag) {
                .codepoint, .codepoint_grapheme => c.raw.content.codepoint.data,
                .bg_color_palette, .bg_color_rgb => 0,
            };
            const selected = cellcolor.inSelection(sel, x);
            // 取色走纯函数 cellcolor.resolve：Windows 与 Linux 同一套语义，
            // 且能在 Linux 上用单测覆盖（bold→bright / faint / inverse / invisible / selection）。
            const colors = cellcolor.resolve(rs, c, selected, .{
                .bold_bright = draw_bold_with_bright,
                .faint = faint_enabled,
                .bright_white_fg = bright_white_fg,
                .faint_percent = faint_percent,
                .selection_bg = selection_bg,
                .selection_fg = selection_fg,
            });
            const fg = colors.fg;
            const bg = colors.bg;

            var attrs: u8 = 0;
            if (c.raw.style_id != 0) {
                if (c.style.flags.bold) attrs |= 1;
                if (c.style.flags.italic) attrs |= 2;
                if (c.style.flags.underline != .none) attrs |= 4;
                if (c.style.flags.strikethrough) attrs |= 8;
                if (c.style.flags.overline) attrs |= 16;
            }
            if (c.raw.hyperlink) attrs |= 4;

            const wide_flag: u8 = if (c.raw.wide == .spacer_tail or c.raw.wide == .spacer_head)
                2
            else if (wide)
                1
            else
                0;

            cells[y * ucols + x] = .{
                .cp = base,
                .fg = fg,
                .bg = bg,
                .wide = wide_flag,
                .attrs = attrs,
            };
        }
    }

    // 光标：可见性 = 程序未隐藏（rs.cursor.visible）且处于闪烁亮态；
    // 坐标由 viewport 给出（滚出视口时为 null → 不画）。
    var cursor_x: c_int = -1;
    var cursor_y: c_int = -1;
    // IME 锚点：只依赖 viewport，不看 visible/blink —— TUI 常隐藏光标，
    // 这里退化成 (0,0) 会把候选框钉到窗口左上角。
    var anchor_x: c_int = -1;
    var anchor_y: c_int = -1;
    if (rs.cursor.viewport) |vp| {
        anchor_x = @intCast(vp.x);
        anchor_y = @intCast(vp.y);
    }
    var shape: c_int = 1;
    if (rs.cursor.visible and blink_on) {
        if (rs.cursor.viewport) |vp| {
            cursor_x = @intCast(vp.x);
            cursor_y = @intCast(vp.y);
            shape = cursorShape(rs.cursor.visual_style);
        }
    }

    // 颜色优先级：配置 [colors.cursor] > 终端颜色（OSC 12 / 默认）> 前景色
    const cursor_color = paint.cursor_color orelse
        (if (rs.colors.cursor) |c| rgbToU32(c) else default_fg);
    const cursor_text = paint.cursor_text_color orelse default_bg;

    if (colors_dump_path) |path| dumpColors(path, rs, cells[0..@intCast(cols * rows)], @intCast(cols));
    const sb = term.scrollbar();
    const track_h: u32 = @intCast(@max(rows, 1) * @max(cell_h, 1));
    const sb_thumb = sbgeo.thumb(sb.total, sb.offset, sb.len, track_h);
    w32.w32_present(
        win,
        cells.ptr,
        cols,
        rows,
        cursor_x,
        cursor_y,
        anchor_x,
        anchor_y,
        if (focused) 1 else 0,
        default_fg,
        default_bg,
        shape,
        cursor_color,
        cursor_text,
        if (sb_thumb) |t| @intCast(t.y) else 0,
        if (sb_thumb) |t| @intCast(t.h) else 0,
    );
}

/// 每帧重写：`row col fg bg`（十六进制，只输出与默认背景/前景不同的格子）。
fn dumpColors(path: []const u8, rs: *const gh.RenderState, cells: []const w32.Cell, cols: usize) void {
    var path_z: [512]u8 = undefined;
    if (path.len + 1 > path_z.len) return;
    @memcpy(path_z[0..path.len], path);
    path_z[path.len] = 0;
    const f = w32.w32_fopen(@ptrCast(&path_z), "w") orelse return;
    defer _ = w32.w32_fclose(f);
    var buf: [4096]u8 = undefined;
    const hdr = "#cells v2 (row col fg bg)\n";
    _ = w32.w32_fwrite(hdr.ptr, 1, hdr.len, f);
    for (cells, 0..) |c, i| {
        if (c.cp == 0 and c.attrs == 0) continue;
        var w = std.Io.Writer.fixed(&buf);
        // 追加诊断列：style_id、bold、faint、inverse、invisible、fg 颜色来源
        const row = i / cols;
        const col = i % cols;
        const cell = rs.row_data.get(row).cells.get(col);
        var tag: [8]u8 = undefined;
        const tagname: []const u8 = switch (cell.style.fg_color) {
            .none => "none",
            .rgb => "rgb",
            .palette => |idx| std.fmt.bufPrint(&tag, "p{d}", .{idx}) catch "p?",
        };
        w.print("{d} {d} {x:0>6} {x:0>6} sid={d} bold={d} faint={d} inv={d} invis={d} fg={s}\n", .{
            row,
            col,
            c.fg,
            c.bg,
            cell.raw.style_id,
            @intFromBool(cell.raw.style_id != 0 and cell.style.flags.bold),
            @intFromBool(cell.raw.style_id != 0 and cell.style.flags.faint),
            @intFromBool(cell.raw.style_id != 0 and cell.style.flags.inverse),
            @intFromBool(cell.raw.style_id != 0 and cell.style.flags.invisible),
            tagname,
        }) catch continue;
        _ = w32.w32_fwrite(&buf, 1, w.end, f);
    }
}

fn rgbToU32(c: anytype) u32 {
    return (@as(u32, c.r) << 16) | (@as(u32, c.g) << 8) | @as(u32, c.b);
}

fn resolveFg(rs: *const gh.RenderState, c: gh.RenderState.Cell) ?u32 {
    if (c.raw.style_id == 0) return null;
    return switch (c.style.fg_color) {
        .none => null,
        .rgb => |rgb| rgbToU32(rgb),
        .palette => |idx| rgbToU32(rs.colors.palette[idx]),
    };
}

fn resolveBg(rs: *const gh.RenderState, c: gh.RenderState.Cell) ?u32 {
    switch (c.raw.content_tag) {
        .bg_color_rgb => return rgbToU32(c.raw.content.color_rgb),
        .bg_color_palette => return rgbToU32(rs.colors.palette[c.raw.content.color_palette.data]),
        else => {},
    }
    if (c.raw.style_id == 0) return null;
    return switch (c.style.bg_color) {
        .none => null,
        .rgb => |rgb| rgbToU32(rgb),
        .palette => |idx| rgbToU32(rs.colors.palette[idx]),
    };
}

fn mix(bg: u32, fg: u32, percent: u32) u32 {
    const p = @min(percent, 100);
    const rb = (bg >> 16) & 0xff;
    const gb = (bg >> 8) & 0xff;
    const bb = bg & 0xff;
    const rf = (fg >> 16) & 0xff;
    const gf = (fg >> 8) & 0xff;
    const bf = fg & 0xff;
    const r = (rb * (100 - p) + rf * p) / 100;
    const g = (gb * (100 - p) + gf * p) / 100;
    const b = (bb * (100 - p) + bf * p) / 100;
    return (r << 16) | (g << 8) | b;
}

/// 快照 dump：格式与 Rust / Linux 侧逐字一致，e2e 断言按此解析。
fn dumpSnapshot(alloc: std.mem.Allocator, path: []const u8, term: *vt.Wrapper, blink_on: bool) void {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(alloc);

    var wide: usize = 0;
    var spacer: usize = 0;
    var y: usize = 0;
    while (y < term.rs.rows) : (y += 1) {
        const cells = term.rs.row_data.get(y).cells;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(alloc);
        var x: usize = 0;
        while (x < term.rs.cols) : (x += 1) {
            const c = cells.get(x);
            switch (c.raw.wide) {
                .wide => wide += 1,
                .spacer_tail, .spacer_head => spacer += 1,
                .narrow => {},
            }
            if (c.raw.wide == .spacer_tail or c.raw.wide == .spacer_head) continue;
            const base: u21 = switch (c.raw.content_tag) {
                .codepoint, .codepoint_grapheme => c.raw.content.codepoint.data,
                .bg_color_palette, .bg_color_rgb => 0,
            };
            const extras: []const u21 = if (c.raw.content_tag == .codepoint_grapheme)
                c.grapheme
            else
                &.{};
            if (base == 0) {
                line.append(alloc, ' ') catch return;
            } else {
                var tmp: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(base, &tmp) catch 0;
                if (n > 0) line.appendSlice(alloc, tmp[0..n]) catch return;
                for (extras) |cp| {
                    const m = std.unicode.utf8Encode(cp, &tmp) catch 0;
                    if (m > 0) line.appendSlice(alloc, tmp[0..m]) catch return;
                }
            }
        }
        var end = line.items.len;
        while (end > 0 and line.items[end - 1] == ' ') end -= 1;
        text.appendSlice(alloc, line.items[0..end]) catch return;
        text.append(alloc, '\n') catch return;
    }

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(alloc);
    // Windows 扩展 cursor_xy，供自动化断言“光标是否紧贴文本尾”；Linux 头部保持原格式。
    var cursor_xy_buf: [32]u8 = undefined;
    const cursor_xy = if (term.rs.cursor.viewport) |vp|
        std.fmt.bufPrint(&cursor_xy_buf, "{d},{d}", .{ vp.x, vp.y }) catch "-1,-1"
    else
        "-1,-1";
    const header = std.fmt.allocPrint(
        alloc,
        "# cols={d} rows={d} wide={d} spacer={d} alternate={} cursor={s} cursor_visible={d} cursor_xy={s} bg={x:0>2}{x:0>2}{x:0>2} fg={x:0>2}{x:0>2}{x:0>2}\n",
        .{
            term.rs.cols,
            term.rs.rows,
            wide,
            spacer,
            term.alternate(),
            @tagName(term.rs.cursor.visual_style),
            @intFromBool(term.rs.cursor.visible and blink_on),
            cursor_xy,
            term.rs.colors.background.r,
            term.rs.colors.background.g,
            term.rs.colors.background.b,
            term.rs.colors.foreground.r,
            term.rs.colors.foreground.g,
            term.rs.colors.foreground.b,
        },
    ) catch return;
    defer alloc.free(header);
    out.appendSlice(alloc, header) catch return;
    out.appendSlice(alloc, text.items) catch return;

    var pbuf: [512]u8 = undefined;
    if (path.len + 1 > pbuf.len) return;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    const f = w32.w32_fopen(@ptrCast(&pbuf), "w") orelse return;
    defer _ = w32.w32_fclose(f);
    _ = w32.w32_fwrite(out.items.ptr, 1, out.items.len, f);
}

extern fn fopen(path: [*:0]const u8, mode: [*:0]const u8) ?*anyopaque;
extern fn fwrite(ptr: *const anyopaque, size: usize, n: usize, f: *anyopaque) usize;
extern fn fclose(f: *anyopaque) c_int;

fn c_fopen(p: [*:0]const u8, m: [*:0]const u8) ?*anyopaque {
    return fopen(p, m);
}
fn c_fwrite(ptr: *const anyopaque, size: usize, n: usize, f: *anyopaque) usize {
    return fwrite(ptr, size, n, f);
}
fn c_fclose(f: *anyopaque) c_int {
    return fclose(f);
}
