//! Per-primary-screen OSC 133 executions. Only the short command and its
//! metadata are retained. Output always comes from the live scrollback.
const std = @import("std");
const Screen = @import("Screen.zig");
const Pin = @import("PageList.zig").Pin;
const osc = @import("osc.zig");
const text = @import("command_timeline_text.zig");
const Allocator = std.mem.Allocator;
const Timeline = @This();

enabled: bool = false,
integrated: bool = false,
revision: u64 = 0,
next_id: u64 = 1,
entries: std.ArrayList(Entry) = .empty,
prompt: ?*Pin = null,
input: ?*Pin = null,
aid: std.ArrayList(u8) = .empty,
secondary: bool = false,

// Limit both the number of live page anchors and the size of a single
// pathological prompt. Eviction can remove an entry much earlier.
const capacity = 512;
pub const Cursor = text.Cursor;
pub const Page = text.Page;

pub const Entry = struct {
    id: u64,
    prompt: *Pin,
    output: *Pin,
    output_wrap: bool,
    end: ?*Pin = null,
    pending_wrap: bool = false,
    command: [:0]const u8,
    incomplete: bool,
    cwd: ?[:0]const u8,
    aid: []const u8,
    started_ms: i64,
    start: std.Io.Timestamp,
    duration_ms: ?i64 = null,
    exit_code: ?u8 = null,
    running: bool = true,

    fn deinit(self: Entry, screen: *Screen) void {
        const alloc = screen.alloc;
        alloc.free(self.command);
        alloc.free(self.aid);
        if (self.cwd) |cwd| alloc.free(cwd);
        screen.pages.untrackPin(self.prompt);
        screen.pages.untrackPin(self.output);
        if (self.end) |end| screen.pages.untrackPin(end);
    }

    pub fn valid(self: *const Entry) bool {
        if (self.prompt.garbage or self.output.garbage or
            (self.end != null and self.end.?.garbage)) return false;
        return self.prompt.rowAndCell().row.semantic_prompt == .prompt;
    }

    pub fn boundary(self: *const Entry, screen: *Screen) text.Boundary {
        const end = self.end orelse screen.cursor.page_pin;
        return .{
            .pin = end.*,
            .wrap = if (self.end == null) screen.cursor.pending_wrap else self.pending_wrap,
        };
    }

    pub fn hasOutput(self: *const Entry, screen: *Screen) bool {
        const end = self.boundary(screen);
        return self.output.before(end.pin) or (self.output.eql(end.pin) and !self.output_wrap and end.wrap);
    }

    /// A cursor freezes the upper bound at the first call, including for a
    /// running job. A changed layout requires a fresh read from row zero.
    pub fn read(self: *const Entry, screen: *Screen, alloc: Allocator, cursor: Cursor, map: bool) !Page {
        const output: text.Boundary = .{ .pin = self.output.*, .wrap = self.output_wrap };
        const end = if (cursor.command) output else self.boundary(screen);
        return text.read(alloc, self.prompt.*, output, end, cursor, map);
    }
};

fn clearPrompt(self: *Timeline, screen: *Screen) void {
    if (self.prompt) |pin| screen.pages.untrackPin(pin);
    if (self.input) |pin| screen.pages.untrackPin(pin);
    self.prompt = null;
    self.input = null;
    self.secondary = false;
}

pub fn clearHistory(self: *Timeline, screen: *Screen) void {
    for (self.entries.items) |entry| entry.deinit(screen);
    self.entries.deinit(screen.alloc);
    self.entries = .empty;
    self.revision +%= 1;
}

pub fn reset(self: *Timeline, screen: *Screen) void {
    self.clearPrompt(screen);
    self.clearHistory(screen);
    self.aid.deinit(screen.alloc);
    // RIS must never let an outstanding request resolve to a new command.
    self.* = .{ .enabled = self.enabled, .next_id = self.next_id, .revision = self.revision };
}

pub fn prune(self: *Timeline, screen: *Screen) void {
    while (self.entries.items.len > 0) {
        const first = self.entries.items[0];
        if (!first.prompt.garbage and !first.output.garbage) break;
        self.entries.orderedRemove(0).deinit(screen);
        self.revision +%= 1;
    }
}

/// Erasing grid cells in place keeps page pins alive. Drop intersecting
/// executions before a replacement prompt can occupy the very same cells.
pub fn eraseRows(self: *Timeline, screen: *Screen, first: Pin, last: ?Pin) void {
    if (self.prompt) |prompt| {
        if (!prompt.before(first) and (last == null or !last.?.before(prompt.*)))
            self.clearPrompt(screen);
    }
    self.invalidateRange(screen, first, last);
}

/// A shell can redraw its current prompt with EL. Only already submitted
/// commands are invalidated when their cells are reused.
pub fn invalidateRange(self: *Timeline, screen: *Screen, first: Pin, last: ?Pin) void {
    var index = self.entries.items.len;
    while (index > 0) {
        index -= 1;
        const entry = &self.entries.items[index];
        // A running command may redraw its output or move the cursor home
        // before clearing the screen. Its submitted input is still fixed.
        const end = entry.end orelse entry.output;
        const wrapped = if (entry.end == null) entry.output_wrap else entry.pending_wrap;
        if (!first.before(end.*) and !(first.eql(end.*) and wrapped)) break;
        if (last != null and last.?.before(entry.prompt.*)) continue;
        self.entries.orderedRemove(index).deinit(screen);
        self.revision +%= 1;
    }
}

fn compareId(id: u64, entry: Entry) std.math.Order {
    return std.math.order(id, entry.id);
}

/// Zero starts enumeration at the newest submission.
pub fn previous(self: *Timeline, before: u64) ?*Entry {
    var index = if (before == 0) self.entries.items.len else std.sort.lowerBound(Entry, self.entries.items, before, compareId);
    while (index > 0) {
        index -= 1;
        const entry = &self.entries.items[index];
        if (entry.valid()) return entry;
    }
    return null;
}

pub fn get(self: *Timeline, id: u64) ?*Entry {
    const index = std.sort.binarySearch(Entry, self.entries.items, id, compareId) orelse return null;
    const entry = &self.entries.items[index];
    return if (entry.valid()) entry else null;
}

/// A cursor at the left edge is not enough: Ctrl-A can leave a draft
/// to its right or in continuation rows.
pub fn emptyPrompt(self: *const Timeline, screen: *Screen) bool {
    const start = self.input orelse return false;
    const prompt = self.prompt orelse return false;
    if (start.garbage or prompt.garbage or self.secondary or prompt.rowAndCell().row.semantic_prompt != .prompt or
        screen.semantic_prompt.submitted or screen.cursor.semantic_content != .input or
        !start.eql(screen.cursor.page_pin.*) or screen.cursor.pending_wrap) return false;
    var row = start.*;
    while (true) {
        for (row.cells(.all)) |cell| {
            if (cell.semantic_content == .input and cell.hasText()) return false;
        }
        const next = row.down(1) orelse break;
        if (!row.rowAndCell().row.wrap and next.rowAndCell().row.semantic_prompt != .prompt_continuation) break;
        row = next;
    }
    return true;
}

fn finish(self: *Timeline, screen: *Screen, aid: ?[]const u8, code: ?u8) !void {
    if (self.entries.items.len == 0) return;
    const entry = &self.entries.items[self.entries.items.len - 1];
    if (!entry.running) return;
    const matches = aid == null or std.mem.eql(u8, aid.?, entry.aid);
    if (!matches and code != null) return;
    // A nested shell does not finish its parent, but its prompt and input
    // must never become part of the parent's copyable output.
    if (entry.end == null) {
        entry.end = try screen.pages.trackPin(screen.cursor.page_pin.*);
        entry.pending_wrap = screen.cursor.pending_wrap;
    }
    if (!matches) return;
    entry.running = false;
    entry.exit_code = code;
    if (code != null) entry.duration_ms = @intCast(entry.start.untilNow(screen.io, .awake).toMilliseconds());
    self.revision +%= 1;
}

fn submit(self: *Timeline, screen: *Screen, cwd: ?[:0]const u8, aid: []const u8) !void {
    defer self.clearPrompt(screen);
    const prompt = self.prompt orelse return;
    if (prompt.garbage or self.input == null or self.input.?.garbage) return;
    const cursor = screen.cursor.page_pin.*;
    if (!prompt.before(cursor)) return;
    const alloc = screen.alloc;
    const boundary: text.Boundary = .{ .pin = cursor, .wrap = screen.cursor.pending_wrap };
    const page = try text.read(alloc, prompt.*, boundary, boundary, .{ .command = true }, false);
    defer page.deinit(alloc);
    if (std.mem.trim(u8, page.text, " \t\n").len == 0) return;
    try self.finish(screen, null, null);
    const output = try screen.pages.trackPin(cursor);
    errdefer screen.pages.untrackPin(output);
    const command = try alloc.dupeSentinel(u8, page.text, 0);
    errdefer alloc.free(command);
    const path = if (cwd) |value| try alloc.dupeSentinel(u8, value, 0) else null;
    errdefer if (path) |value| alloc.free(value);
    const shell = try alloc.dupe(u8, aid);
    errdefer alloc.free(shell);
    if (self.entries.items.len == capacity) self.entries.orderedRemove(0).deinit(screen);
    try self.entries.append(alloc, .{
        .id = self.next_id,
        .prompt = prompt,
        .output = output,
        .output_wrap = boundary.wrap,
        .command = command,
        .incomplete = !page.cursor.done or page.ambiguous_input,
        .cwd = path,
        .aid = shell,
        .started_ms = @intCast(std.Io.Timestamp.now(screen.io, .real).toMilliseconds()),
        .start = .now(screen.io, .awake),
    });
    self.prompt = null;
    self.next_id += 1;
    self.revision +%= 1;
}

pub fn update(self: *Timeline, screen: *Screen, cmd: osc.Command.SemanticPrompt, cwd: ?[:0]const u8, protected: bool) !void {
    self.prune(screen);
    if (protected) {
        self.clearPrompt(screen);
        try self.finish(screen, null, null);
        return;
    }
    const aid = cmd.readOption(.aid);
    switch (cmd.action) {
        .fresh_line_new_prompt, .prompt_start => {
            const kind = cmd.readOption(.prompt_kind) orelse .initial;
            if (kind != .initial) {
                // Bash and Zsh also mark continuation lines of PS1 itself.
                if (kind != .right and self.input != null) self.secondary = true;
                return;
            }
            // A cursor move can reuse prior rows without any erase sequence.
            self.invalidateRange(screen, screen.cursor.page_pin.*, null);
            try self.finish(screen, aid orelse "", null);
            self.clearPrompt(screen);
            if (cmd.action != .prompt_start or aid != null) {
                try self.aid.replaceRange(screen.alloc, 0, self.aid.items.len, aid orelse "");
            }
            self.prompt = try screen.pages.trackPin(screen.cursor.page_pin.*);
        },
        .end_prompt_start_input, .end_prompt_start_input_terminate_eol => {
            if (self.prompt != null and self.input == null) {
                self.input = try screen.pages.trackPin(screen.cursor.page_pin.*);
                self.integrated = true;
            }
        },
        .end_input_start_output => try self.submit(screen, cwd, aid orelse self.aid.items),
        .end_command => {
            const raw = cmd.readOption(.exit_code) orelse 0;
            try self.finish(screen, aid, std.math.cast(u8, raw) orelse 1);
        },
        .fresh_line, .new_command => {},
    }
}
