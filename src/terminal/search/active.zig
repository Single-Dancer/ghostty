const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const point = @import("../point.zig");
const size = @import("../size.zig");
const FlattenedHighlight = @import("../highlight.zig").Flattened;
const PageList = @import("../PageList.zig");
const SlidingWindow = @import("sliding_window.zig").SlidingWindow;
const Terminal = @import("../Terminal.zig");

/// Searches for a substring within the active area of a PageList.
///
/// The distinction for "active area" is important because it is the
/// only part of a PageList that is mutable. Therefore, its the only part
/// of the terminal that needs to be repeatedly searched as the contents
/// change.
///
/// This struct specializes in searching only within that active area,
/// and handling the active area moving as new lines are added to the bottom.
pub const ActiveSearch = struct {
    window: SlidingWindow,

    pub fn init(
        alloc: Allocator,
        needle: []const u8,
    ) Allocator.Error!ActiveSearch {
        // We just do a forward search since the active area is usually
        // pretty small so search results are instant anyways. This avoids
        // a small amount of work to reverse things.
        var window: SlidingWindow = try .init(alloc, .forward, needle);
        errdefer window.deinit();
        return .{ .window = window };
    }

    pub fn deinit(self: *ActiveSearch) void {
        self.window.deinit();
    }

    /// Update the active area to reflect the current state of the PageList.
    ///
    /// This doesn't do the search, it only copies the necessary data
    /// to perform the search later. This lets the caller hold the lock
    /// on the PageList for a minimal amount of time.
    ///
    /// Return the oldest page intersecting the active area, or null for an
    /// empty query. ScreenSearch starts its reverse history search on that
    /// same page and keeps only matches beginning on an older page.
    pub fn update(
        self: *ActiveSearch,
        list: *const PageList,
    ) Allocator.Error!?*PageList.List.Node {
        // Clear our previous sliding window
        self.window.clearAndRetainCapacity();

        // An empty needle represents an inactive search and has no overlap
        // or history to load.
        if (self.window.needle.len == 0) return null;

        // The forward window needs screen order for both soft wraps and
        // match ordering. History already handles wraps into the first
        // page, so adding its predecessor here would count matches twice.
        const first = list.getTopLeft(.active).node;
        var node_: ?*PageList.List.Node = first;
        while (node_) |node| : (node_ = node.next) {
            _ = try self.window.append(node);
        }
        return first;
    }

    /// Find the next match for the needle in the active area. This returns
    /// null when there are no more matches.
    pub fn next(self: *ActiveSearch) ?FlattenedHighlight {
        return self.window.next();
    }
};

test "simple search" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ActiveSearch = try .init(alloc, "Fizz");
    defer search.deinit();
    _ = try search.update(&t.screens.active.pages);

    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 0,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 2,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    try testing.expect(search.next() == null);
}

test "clear screen and search" {
    const alloc = testing.allocator;
    const io = testing.io;
    var t: Terminal = try .init(io, alloc, .{ .cols = 10, .rows = 10 });
    defer t.deinit(alloc);

    var s = t.vtStream();
    defer s.deinit();
    s.nextSlice("Fizz\r\nBuzz\r\nFizz\r\nBang");

    var search: ActiveSearch = try .init(alloc, "Fizz");
    defer search.deinit();
    _ = try search.update(&t.screens.active.pages);

    s.nextSlice("\x1b[2J"); // Clear screen
    s.nextSlice("\x1b[H"); // Move cursor home
    s.nextSlice("Buzz\r\nFizz\r\nBuzz");
    _ = try search.update(&t.screens.active.pages);

    {
        const h = search.next().?;
        const sel = h.untracked();
        try testing.expectEqual(point.Point{ .active = .{
            .x = 0,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.active, sel.start).?);
        try testing.expectEqual(point.Point{ .active = .{
            .x = 3,
            .y = 1,
        } }, t.screens.active.pages.pointFromPin(.active, sel.end).?);
    }
    try testing.expect(search.next() == null);
}

test "workspace active pages select the newest occurrence" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 4 });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    const pages = &t.screens.active.pages;
    const first = pages.pages.first.?;
    for (0..first.capacity().rows - 1) |_| stream.nextSlice("\r\n");
    stream.nextSlice("CAFÉ old\r\nCAFÉ new");
    try testing.expect(first != pages.pages.last.?);
    try testing.expect(first == pages.getTopLeft(.active).node);

    var search = try @import("screen.zig").ScreenSearch.init(alloc, t.screens.active, "CAFÉ");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(2, search.matchesLen());
    try testing.expect(try search.select(.latest));
    try testing.expectEqual(pages.pages.last.?, search.selectedMatch().?.startPin().node);
    try testing.expect(try search.select(.next));
    try testing.expectEqual(first, search.selectedMatch().?.startPin().node);
}

test "workspace active pages join a soft-wrapped Unicode match" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 4 });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    const pages = &t.screens.active.pages;
    const first = pages.pages.first.?;
    for (0..first.capacity().rows - 1) |_| stream.nextSlice("\r\n");
    for (0..78) |_| stream.nextSlice("x");
    stream.nextSlice("CAFÉ");
    try testing.expect(first != pages.pages.last.?);
    try testing.expect(first == pages.getTopLeft(.active).node);

    var search = try @import("screen.zig").ScreenSearch.init(alloc, t.screens.active, "CAFÉ");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(1, search.matchesLen());
    try testing.expect(try search.select(.latest));
    const match = search.selectedMatch().?.untracked();
    try testing.expectEqual(first, match.start.node);
    try testing.expectEqual(78, match.start.x);
    try testing.expectEqual(pages.pages.last.?, match.end.node);
    try testing.expectEqual(1, match.end.x);
}

test "workspace active pages count a wrapped history boundary once" {
    const alloc = testing.allocator;
    var t: Terminal = try .init(testing.io, alloc, .{ .cols = 80, .rows = 2 });
    defer t.deinit(alloc);
    var stream = t.vtStream();
    defer stream.deinit();
    const pages = &t.screens.active.pages;
    const first = pages.pages.first.?;
    stream.nextSlice("CAFÉ old\r\n");
    for (0..first.capacity().rows - 2) |_| stream.nextSlice("\r\n");
    for (0..78) |_| stream.nextSlice("x");
    stream.nextSlice("CAFÉ\r\nlast");
    try testing.expect(first != pages.pages.last.?);
    try testing.expect(pages.pages.last.? == pages.getTopLeft(.active).node);

    var search = try @import("screen.zig").ScreenSearch.init(alloc, t.screens.active, "CAFÉ");
    defer search.deinit();
    try search.searchAll();
    try testing.expectEqual(2, search.matchesLen());
    try testing.expect(try search.select(.latest));
    const match = search.selectedMatch().?.untracked();
    try testing.expectEqual(first, match.start.node);
    try testing.expectEqual(78, match.start.x);
    try testing.expectEqual(pages.pages.last.?, match.end.node);
    try testing.expectEqual(1, match.end.x);
}
