const std = @import("std");
const Screen = @import("Screen.zig");
const Pin = @import("PageList.zig").Pin;
const Allocator = std.mem.Allocator;

/// Command and output delimited by OSC 133 prompt marks.
pub const CommandBlock = struct {
    command: [:0]const u8,
    output: [:0]const u8,

    pub fn deinit(self: CommandBlock, alloc: Allocator) void {
        alloc.free(self.command);
        alloc.free(self.output);
    }

    pub fn read(screen: *Screen, alloc: Allocator, max_bytes: usize) Allocator.Error!?CommandBlock {
        if (!screen.semantic_prompt.seen) return null;
        const top = screen.pages.getTopLeft(if (screen.no_scrollback) .active else .screen);
        const bottom = screen.pages.getBottomRight(.screen) orelse return null;
        var prompts = bottom.promptIterator(.left_up, top);
        const latest = prompts.next() orelse return null;

        // Only C distinguishes a silent command from a draft still being
        // edited. Never substitute an older block for a submitted command.
        if (screen.semantic_prompt.submitted) {
            return try readBetween(alloc, latest, bottom.left(bottom.x), max_bytes);
        }

        // Skip blank Enter presses without scanning arbitrarily many prompts.
        var next = latest;
        for (0..8) |_| {
            const prompt = prompts.next() orelse return null;
            const block = try readBetween(alloc, prompt, next.up(1) orelse return null, max_bytes);
            if (block.command.len != 0 or block.output.len != 0) return block;
            block.deinit(alloc);
            next = prompt;
        }
        return null;
    }

    fn readBetween(alloc: Allocator, prompt: Pin, end: Pin, max_bytes: usize) Allocator.Error!CommandBlock {
        var input: std.ArrayList(u8) = .empty;
        defer input.deinit(alloc);
        var row = prompt;
        while (true) {
            try appendInputRow(alloc, &input, row);
            if (row.eql(end)) break;
            const next = row.down(1) orelse break;
            const wrapped = row.rowAndCell().row.wrap;
            if (!isContinuation(next, wrapped)) break;
            if (!wrapped and input.items.len > 0) try input.append(alloc, '\n');
            row = next;
        }

        const command = try alloc.dupeSentinel(u8, std.mem.trim(u8, input.items, " \t\r\n"), 0);
        errdefer alloc.free(command);
        return .{
            .command = command,
            .output = if (row.eql(end))
                try alloc.dupeSentinel(u8, "", 0)
            else
                try readOutputTail(alloc, row, end, max_bytes),
        };
    }
};

fn isContinuation(row: Pin, wrapped: bool) bool {
    switch (row.rowAndCell().row.semantic_prompt) {
        .prompt => return false,
        .prompt_continuation => return true,
        .none => if (wrapped) return true,
    }
    for (row.cells(.all)) |cell| {
        if (cell.semantic_content == .input and cell.hasText()) return true;
    }
    return false;
}

fn appendInputRow(alloc: Allocator, input: *std.ArrayList(u8), row: Pin) Allocator.Error!void {
    // A contiguous selection would include PS2 and right-hand prompts.
    for (row.cells(.all)) |*cell| {
        if (cell.semantic_content != .input or !cell.hasText()) continue;
        if (cell.wide == .spacer_head or cell.wide == .spacer_tail) continue;
        try input.print(alloc, "{u}", .{cell.codepoint()});
        if (cell.hasGrapheme()) {
            for (row.grapheme(cell).?) |extra| try input.print(alloc, "{u}", .{extra});
        }
    }
}

/// Read back to the prompt or byte limit, whichever comes first. The caller
/// holds the renderer lock, so never format an entire log just to discard it.
fn readOutputTail(alloc: Allocator, prompt_end: Pin, end: Pin, max_bytes: usize) Allocator.Error![:0]const u8 {
    const limit = if (max_bytes == 0) std.math.maxInt(usize) else max_bytes;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(alloc);
    var row = end;
    var pending_newlines: usize = 0;
    rows: while (!row.eql(prompt_end) and bytes.items.len < limit) {
        const wrapped = row.rowAndCell().row.wrap;
        if (!wrapped and bytes.items.len > 0) pending_newlines += 1;
        var trim_right = bytes.items.len == 0 or pending_newlines > 0;
        var cells = row.cells(.all);
        while (cells.len > 0) {
            const cell = &cells[cells.len - 1];
            cells = cells[0 .. cells.len - 1];
            if (cell.wide == .spacer_head or cell.wide == .spacer_tail) continue;
            const cp = if (cell.hasText()) cell.codepoint() else ' ';
            if (trim_right and cp == ' ') continue;
            trim_right = false;
            if (pending_newlines != 0) {
                try bytes.appendNTimes(alloc, '\n', @min(pending_newlines, limit - bytes.items.len));
                pending_newlines = 0;
            }
            if (cell.hasGrapheme()) {
                var extras = row.grapheme(cell).?;
                while (extras.len > 0) {
                    if (!try appendReversed(alloc, &bytes, limit, extras[extras.len - 1])) break :rows;
                    extras = extras[0 .. extras.len - 1];
                }
            }
            if (!try appendReversed(alloc, &bytes, limit, cp)) break :rows;
        }
        row = row.up(1) orelse break;
    }
    std.mem.reverse(u8, bytes.items);
    return try bytes.toOwnedSliceSentinel(alloc, 0);
}

fn appendReversed(alloc: Allocator, bytes: *std.ArrayList(u8), limit: usize, cp: u21) Allocator.Error!bool {
    var buffer: [4]u8 = undefined;
    const len = std.unicode.utf8Encode(cp, &buffer) catch unreachable;
    if (len > limit - bytes.items.len) return false;
    std.mem.reverse(u8, buffer[0..len]);
    try bytes.appendSlice(alloc, buffer[0..len]);
    return bytes.items.len < limit;
}
