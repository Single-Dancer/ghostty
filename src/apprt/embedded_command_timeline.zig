//! GhosttyKit bridge. The host owns copied strings and one output chunk at
//! a time. No pointers into the screen are handed out across the mutex.
const std = @import("std");
const global = @import("../global.zig");
const Surface = @import("embedded.zig").Surface;
const String = @import("../main_c.zig").String;
const Screen = @import("../terminal/Screen.zig");
const Timeline = @import("../terminal/command_timeline.zig");
const text = @import("../terminal/command_timeline_text.zig");
const log = std.log.scoped(.command_timeline);

fn readable(surface: *Surface) bool {
    const mode = surface.core_surface.getProcessInfo(.mode) orelse return false;
    return !mode.isPasswordInput();
}

fn primaryLocked(surface: *Surface) ?*Screen {
    const term = surface.core_surface.renderer_state.terminal;
    if (term.flags.password_input or term.screens.active_key != .primary) return null;
    return term.screens.active;
}

const Status = extern struct {
    revision: u64,
    cols: u16,
    integrated: bool,
    editable: bool,
    valid: bool,
    first: i64 = 0,
    last: i64 = 0,
    left: u32,
    top: u32,
    next_id: u64,
};

export fn ghostty_surface_timeline_status(surface: *Surface, id: u64, result: *Status) bool {
    if (!readable(surface)) return false;
    const core = &surface.core_surface;
    const state = &core.renderer_state;
    state.mutex.lockUncancelable(global.io());
    defer state.mutex.unlock(global.io());
    const screen = primaryLocked(surface) orelse return false;
    const timeline = &screen.timeline;
    timeline.prune(screen);
    result.* = .{
        .revision = timeline.revision,
        .cols = screen.pages.cols,
        .integrated = timeline.integrated,
        .editable = !core.readonly and timeline.emptyPrompt(screen),
        .valid = false,
        .left = core.size.padding.left,
        .top = core.size.padding.top,
        .next_id = timeline.next_id,
    };
    const entry = timeline.get(id) orelse return true;
    const top = screen.pages.getTopLeft(.viewport);
    const first = entry.prompt.*;
    const boundary = entry.boundary(screen);
    const last = text.distance(first, boundary.pin) orelse return true;
    result.first = if (text.distance(top, first)) |rows| rows else -@as(i64, text.distance(first, top) orelse return true);
    result.last = result.first + last - @as(i64, @intFromBool(last > 0 and boundary.pin.x == 0 and !boundary.wrap));
    result.valid = true;
    return true;
}

// Keep the eligibility check under one screen lock. No command or output
// strings cross the bridge, including for long or evicted executions.
export fn ghostty_surface_can_tidy(surface: *Surface, submissions: u64) bool {
    const core = &surface.core_surface;
    if (!readable(surface) or core.readonly or core.child_exited or
        core.command_timer != null or core.keyboard.sequence_queued.items.len != 0) return false;
    const state = &core.renderer_state;
    state.mutex.lockUncancelable(global.io());
    defer state.mutex.unlock(global.io());
    const screen = primaryLocked(surface) orelse return false;
    return !core.io.terminal_stream.handler.tidy_input.pending() and
        screen.timeline.canTidy(screen, submissions);
}

const Record = extern struct {
    id: u64,
    started_ms: i64,
    duration_ms: i64,
    exit_code: i32,
    running: bool,
    incomplete: bool,
    has_output: bool,
    truncated: bool,
    command: String,
    cwd: String,
};

export fn ghostty_surface_timeline_previous(surface: *Surface, before: u64, result: *Record) bool {
    return previous(surface, before, result, .timeline);
}

export fn ghostty_surface_little_previous(surface: *Surface, before: u64, result: *Record) bool {
    return previous(surface, before, result, .little);
}

fn previous(surface: *Surface, before: u64, result: *Record, consumer: Timeline.Consumer) bool {
    if (!readable(surface)) return false;
    const state = &surface.core_surface.renderer_state;
    state.mutex.lockUncancelable(global.io());
    defer state.mutex.unlock(global.io());
    const screen = primaryLocked(surface) orelse return false;
    const entry = screen.timeline.previousFor(before, consumer) orelse {
        result.id = 0;
        return true;
    };
    const alloc = global.alloc();
    const command = alloc.dupeSentinel(u8, entry.command, 0) catch return false;
    const path: String = if (entry.cwd) |cwd| .fromSlice(alloc.dupeSentinel(u8, cwd, 0) catch {
        alloc.free(command);
        return false;
    }) else .empty;
    result.* = .{
        .id = entry.id,
        .started_ms = entry.started_ms,
        .duration_ms = entry.duration_ms orelse -1,
        .exit_code = if (entry.exitCodeFor(consumer)) |code| code else -1,
        .running = entry.running,
        .incomplete = entry.incomplete,
        .has_output = entry.hasOutput(screen),
        .truncated = entry.output.garbage,
        .command = .fromSlice(command),
        .cwd = path,
    };
    return true;
}

const Chunk = extern struct {
    text: String,
    cells: ?[*]const text.Cell,
};

export fn ghostty_surface_timeline_read(
    surface: *Surface,
    id: u64,
    cursor: *Timeline.Cursor,
    map: bool,
    result: *Chunk,
) bool {
    return read(surface, id, cursor, map, result, .timeline);
}

export fn ghostty_surface_little_read(surface: *Surface, id: u64, cursor: *Timeline.Cursor, result: *Chunk) bool {
    return read(surface, id, cursor, false, result, .little);
}

fn read(surface: *Surface, id: u64, cursor: *Timeline.Cursor, map: bool, result: *Chunk, consumer: Timeline.Consumer) bool {
    if (!readable(surface)) return false;
    const state = &surface.core_surface.renderer_state;
    state.mutex.lockUncancelable(global.io());
    defer state.mutex.unlock(global.io());
    const screen = primaryLocked(surface) orelse return false;
    const entry = screen.timeline.getFor(id, consumer) orelse return false;
    const page = entry.read(screen, global.alloc(), cursor.*, map) catch |err| {
        if (err != error.OutputChanged) log.warn("read failed: {}", .{err});
        return false;
    };
    result.* = .{
        .text = .fromSlice(page.text),
        .cells = if (page.cells.len == 0) null else page.cells.ptr,
    };
    cursor.* = page.cursor;
    return true;
}

export fn ghostty_timeline_chunk_free(chunk: Chunk) void {
    if (chunk.cells) |cells| global.alloc().free(cells[0..chunk.text.len]);
    chunk.text.deinit();
}

export fn ghostty_surface_timeline_reveal(surface: *Surface, id: u64, row: u32, cols: u16) bool {
    if (!readable(surface)) return false;
    const core = &surface.core_surface;
    const state = &core.renderer_state;
    {
        state.mutex.lockUncancelable(global.io());
        defer state.mutex.unlock(global.io());
        const screen = primaryLocked(surface) orelse return false;
        const entry = screen.timeline.get(id) orelse return false;
        if (cols != screen.pages.cols) return false;
        const target = entry.prompt.down(row) orelse return false;
        if (entry.boundary(screen).pin.before(target)) return false;
        const context = if (row < screen.pages.rows / 2) entry.prompt.* else target;
        screen.scroll(.{ .pin = context.up(2) orelse context });
    }
    core.refreshCallback() catch return false;
    return true;
}

export fn ghostty_surface_timeline_fill(surface: *Surface, id: u64, ptr: [*]const u8, len: usize) bool {
    if (!readable(surface) or len == 0) return false;
    surface.core_surface.pasteTimelineCommand(id, ptr[0..len]) catch return false;
    return true;
}
