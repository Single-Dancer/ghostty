//! Page through semantic input or output while holding the renderer lock for
//! at most one chunk. Coordinates are relative to the execution's prompt.
const std = @import("std");
const Pin = @import("PageList.zig").Pin;
const Allocator = std.mem.Allocator;

pub const Cursor = extern struct {
    next_row: u32 = 0,
    rows: u32 = 0,
    last_col: u16 = 0,
    cols: u16 = 0,
    command: bool = false,
    done: bool = false,
};

pub const Boundary = struct {
    pin: Pin,
    wrap: bool = false,

    // A pending wrap places the boundary *after* the pinned cell. After
    // reflow that cell may no longer occupy the last column.
    fn column(self: Boundary) u16 {
        return self.pin.x + @as(u16, @intFromBool(self.wrap));
    }
};

pub const Cell = extern struct {
    row: u32,
    x: u16,
    width: u16,
};

pub const Page = struct {
    cursor: Cursor,
    text: [:0]const u8,
    cells: []const Cell,
    ambiguous_input: bool,

    pub fn deinit(self: Page, alloc: Allocator) void {
        alloc.free(self.text);
        alloc.free(self.cells);
    }
};

pub fn distance(from: Pin, to: Pin) ?u32 {
    var node = from.node;
    var rows: u32 = to.y;
    while (node != to.node) {
        rows = std.math.add(u32, rows, node.rows()) catch return null;
        node = node.next orelse return null;
    }
    return std.math.sub(u32, rows, from.y) catch null;
}

const Buffer = struct {
    alloc: Allocator,
    map: bool,
    bytes: std.ArrayList(u8) = .empty,
    cells: std.ArrayList(Cell) = .empty,
    ambiguous_input: bool = false,

    fn deinit(self: *Buffer) void {
        self.bytes.deinit(self.alloc);
        self.cells.deinit(self.alloc);
    }

    fn append(self: *Buffer, cp: u21, pos: Cell) !void {
        var utf8: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &utf8) catch unreachable;
        try self.bytes.appendSlice(self.alloc, utf8[0..n]);
        if (self.map) try self.cells.appendNTimes(self.alloc, pos, n);
    }

    fn row(self: *Buffer, pin: Pin, start: u16, end: u16, cursor: Cursor) !void {
        const cells = pin.cells(.all);
        const wrapped = pin.rowAndCell().row.wrap;
        var limit = end;
        // Omit unused grid padding, but retain spaces written by the process.
        while (limit > start and !cells[limit - 1].hasText()) limit -= 1;
        var next_input: ?usize = null;
        for (cells[start..limit], start..) |*cell, x| {
            if (cell.wide == .spacer_head or cell.wide == .spacer_tail) continue;
            if (cursor.command and (cell.semantic_content != .input or !cell.hasText())) continue;
            const pos: Cell = .{ .row = cursor.next_row, .x = @intCast(x), .width = if (cell.wide == .wide) 2 else 1 };
            if (cursor.command) {
                // Tabs and cursor motion can leave unwritten cells between
                // words. Show the gap, but never paste a reconstructed line.
                for (next_input orelse x..x) |gap| {
                    self.ambiguous_input = true;
                    try self.append(' ', .{ .row = pos.row, .x = @intCast(gap), .width = 1 });
                }
                next_input = x + pos.width;
            }
            try self.append(if (cell.hasText()) cell.codepoint() else ' ', pos);
            if (cell.hasGrapheme()) {
                for (pin.grapheme(cell).?) |extra| try self.append(extra, pos);
            }
        }
        // Skip prompt decorations before input, but preserve empty lines
        // inside a script so it can never be mistaken for a single line.
        if (!wrapped and cursor.next_row + 1 < cursor.rows and
            (!cursor.command or self.bytes.items.len != 0))
            try self.append('\n', .{ .row = cursor.next_row, .x = limit, .width = 0 });
    }
};

pub fn read(alloc: Allocator, prompt: Pin, output: Boundary, end: Boundary, previous: Cursor, map: bool) !Page {
    var cursor = previous;
    const first: Boundary = if (cursor.command) .{ .pin = prompt } else output;
    const start = distance(prompt, first.pin) orelse return error.OutputChanged;
    const last = distance(prompt, end.pin) orelse return error.OutputChanged;
    const rows = last + @as(u32, @intFromBool(end.column() != 0));
    const last_col = if (end.column() == 0) prompt.node.cols() else end.column();
    if (cursor.cols == 0) {
        cursor.cols = prompt.node.cols();
        cursor.next_row = start;
        cursor.rows = rows;
        cursor.last_col = last_col;
    }
    if (cursor.cols != prompt.node.cols() or cursor.next_row < start or
        cursor.rows > rows or (cursor.rows == rows and cursor.last_col > last_col) or
        cursor.last_col > cursor.cols or cursor.done) return error.OutputChanged;
    var pos = prompt.down(cursor.next_row) orelse return error.OutputChanged;
    var buffer: Buffer = .{ .alloc = alloc, .map = map };
    defer buffer.deinit();
    const budget: usize = if (cursor.command) 64 * 1024 else 16 * 1024;
    while (cursor.next_row < cursor.rows) {
        const left = if (cursor.next_row == start) first.column() else 0;
        const right = if (cursor.next_row + 1 == cursor.rows) cursor.last_col else cursor.cols;
        if (left > right) return error.OutputChanged;
        try buffer.row(pos, left, right, cursor);
        cursor.next_row += 1;
        if (cursor.next_row == cursor.rows or buffer.bytes.items.len >= budget or
            cursor.next_row - previous.next_row >= 512) break;
        pos = pos.down(1) orelse return error.OutputChanged;
    }
    cursor.done = cursor.next_row >= cursor.rows;
    const bytes = try buffer.bytes.toOwnedSliceSentinel(alloc, 0);
    errdefer alloc.free(bytes);
    return .{
        .cursor = cursor,
        .text = bytes,
        .cells = try buffer.cells.toOwnedSlice(alloc),
        .ambiguous_input = buffer.ambiguous_input,
    };
}
