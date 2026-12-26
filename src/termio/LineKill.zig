//! Darwin's canonical tty echoes one BS-SP-BS per UTF-8 character on
//! VKILL, even when the character occupies two terminal cells. Only
//! expect this protocol for a local line kill, never for arbitrary VT.
const LineKill = @This();
const std = @import("std");
const Terminal = @import("../terminal/main.zig").Terminal;
const Timestamp = std.Io.Timestamp;

phase: enum { idle, backspace, space, finish } = .idle,
/// Only the writer touches the tty. Pass a deadline to the reader, which
/// owns the matcher. An empty line has no echo to acknowledge a request.
request: std.atomic.Value(i64) = .init(0),
deadline: i64 = 0,
edge: enum { none, pending, previous } = .none,
skip_spacer: bool = false,
wide: bool = false,

/// Sample the live mode for Ctrl+U. The password-mode poll can lag a
/// foreground program switching to raw input by an entire polling interval.
pub fn requestIfCanonical(self: *LineKill, fd: std.posix.fd_t, now: Timestamp) !void {
    const c = @import("pty-c");
    var attrs: c.termios = undefined;
    if (c.tcgetattr(fd, &attrs) != 0) return error.GetModeFailed;
    const required = c.ICANON | c.ECHO | c.ECHOE | c.ECHOKE;
    if (attrs.c_cc[c.VKILL] != 0x15 or attrs.c_iflag & c.IUTF8 == 0 or
        attrs.c_lflag & required != required or attrs.c_lflag & (c.EXTPROC | c.ECHOPRT) != 0) return;
    self.request.store(now.toMilliseconds() + 500, .monotonic);
}

pub fn beginRead(self: *LineKill, now: Timestamp) bool {
    if (self.request.load(.monotonic) != 0) {
        self.deadline = self.request.swap(0, .monotonic);
        self.phase = .backspace;
        self.skip_spacer = false;
    }
    if (self.phase != .idle and now.toMilliseconds() >= self.deadline) self.phase = .idle;
    return self.phase != .idle;
}

pub fn feed(self: *LineKill, stream: anytype, buf: []const u8) void {
    for (buf, 0..) |byte, i| {
        const expected: u8 = if (self.phase == .space) ' ' else '\x08';
        if (self.phase == .idle or byte != expected or !stream.ground()) {
            self.phase = .idle;
            stream.nextSlice(buf[i..]);
            return;
        }

        // Forward bytes immediately, even if a read ends inside a triple.
        const t = stream.handler.terminal;
        const screen = t.screens.active;
        switch (self.phase) {
            .idle => unreachable,
            .backspace => {
                self.edge = if (screen.cursor.pending_wrap)
                    .pending
                else if (screen.cursor.x == 0 and screen.cursor.page_row.wrap_continuation)
                    .previous
                else
                    .none;
                stream.next(byte);
                self.phase = .space;
            },
            .space => {
                const last = t.cols - 1;
                switch (self.edge) {
                    .none => {},
                    .pending => screen.cursorHorizontalAbsolute(last),
                    .previous => if (screen.cursor.y > 0) {
                        screen.cursorAbsolute(last -| @as(u16, @intFromBool(self.skip_spacer)), screen.cursor.y - 1);
                        screen.cursorResetWrap();
                    },
                }
                self.wide = screen.cursor.page_cell.wide == .spacer_tail;
                // Printing over a wide glyph at column zero also clears
                // the padding it left at the end of the preceding row.
                self.skip_spacer = self.wide and screen.cursor.x == 1 and
                    screen.cursor.y > 0 and screen.cursorCellEndOfPrev().wide == .spacer_head;
                stream.next(byte);
                self.phase = .finish;
            },
            .finish => {
                // Overwriting the tail already cleared both cells. Leave
                // the cursor at the start of the erased character.
                const at_edge = screen.cursor.pending_wrap;
                stream.next(byte);
                if (at_edge) screen.cursorHorizontalAbsolute(t.cols - 1);
                if (self.wide) t.cursorLeft(1);
                self.phase = .backspace;
            },
        }
    }
}

const testing = std.testing;
const erase = "\x08 \x08";

fn checkKill(cols: u16, line: []const u8, echo: []const u8) !void {
    var t = try Terminal.init(testing.io, testing.allocator, .{ .cols = cols, .rows = 5 });
    defer t.deinit(testing.allocator);
    var stream = t.vtStream();
    defer stream.deinit();
    stream.nextSlice("> ");
    stream.nextSlice(line);

    var kill: LineKill = .{};
    kill.request.store(500, .monotonic);
    for (echo) |byte| {
        try testing.expect(kill.beginRead(.zero));
        kill.feed(&stream, &.{byte});
    }
    try testing.expectEqual(0, t.screens.active.cursor.y);
    try testing.expectEqual(2, t.screens.active.cursor.x);
    stream.nextSlice("ok");
    const text = try t.plainString(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("> ok", std.mem.trimEnd(u8, text, " \n"));
}

test "macOS line kill: each kernel echo removes one character, including both cells of a wide glyph" {
    try checkKill(80, "乐反弹", erase ++ erase ++ erase);
    try checkKill(80, "a乐B弹3", erase ++ erase ++ erase ++ erase ++ erase);
    try checkKill(80, "abc", erase ++ erase ++ erase);
}

test "macOS line kill: wide text at the right edge and across a soft wrap" {
    try checkKill(8, "乐反弹", erase ++ erase ++ erase);
    try checkKill(7, "乐反a", erase ++ erase ++ erase);
    try checkKill(6, "乐反弹", erase ++ erase ++ erase);
    try checkKill(7, "乐反弹", erase ++ erase ++ erase);
}

test "macOS line kill: inactive, expired and interrupted requests preserve VT backspace" {
    for (0..3) |scenario| {
        var t = try Terminal.init(testing.io, testing.allocator, .{ .cols = 12, .rows = 2 });
        defer t.deinit(testing.allocator);
        var stream = t.vtStream();
        defer stream.deinit();
        stream.nextSlice("> 中");
        var kill: LineKill = .{};
        if (scenario != 0) kill.request.store(500, .monotonic);
        if (scenario == 2 and kill.beginRead(.zero)) kill.feed(&stream, "\x1b[0m");
        const now: Timestamp = if (scenario == 1) .fromNanoseconds(std.time.ns_per_s) else .zero;
        try testing.expect(!kill.beginRead(now));
        stream.nextSlice(erase);
        try testing.expectEqual(3, t.screens.active.cursor.x);
    }
}

test "macOS line kill: require live canonical UTF-8 echo and the configured kill key" {
    const c = @import("pty-c");
    var pty = try @import("../pty.zig").Pty.open(.{});
    defer pty.deinit();
    defer _ = std.posix.system.close(pty.slave);
    var kill: LineKill = .{};
    try kill.requestIfCanonical(pty.master, .zero);
    try testing.expect(kill.beginRead(.zero));

    var attrs: c.termios = undefined;
    try testing.expectEqual(0, c.tcgetattr(pty.master, &attrs));
    for (0..5) |case| {
        var mode = attrs;
        switch (case) {
            0 => mode.c_lflag &= ~@as(c.tcflag_t, c.ICANON),
            1 => mode.c_lflag &= ~@as(c.tcflag_t, c.ECHO),
            2 => mode.c_lflag &= ~@as(c.tcflag_t, c.ECHOKE),
            3 => mode.c_iflag &= ~@as(c.tcflag_t, c.IUTF8),
            else => mode.c_cc[c.VKILL] = 0x18,
        }
        try testing.expectEqual(0, c.tcsetattr(pty.master, c.TCSANOW, &mode));
        var inactive: LineKill = .{};
        try inactive.requestIfCanonical(pty.master, .zero);
        try testing.expect(!inactive.beginRead(.zero));
    }
}
