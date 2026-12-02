//! One piece of heavy work (parsing a city's answer, a waiting-spot search) on
//! its own thread, so the screen keeps moving. The main thread starts it and
//! polls; the worker touches nothing the main thread is using meanwhile, and
//! never the database (SQLite is built single-threaded).

const std = @import("std");

pub const Task = struct {
    thread: ?std.Thread = null,
    done: std.atomic.Value(bool) = .init(false),

    /// Runs f(args...) on a new thread. False when no thread could be made.
    pub fn start(t: *Task, comptime f: anytype, args: anytype) bool {
        std.debug.assert(t.thread == null);
        t.done.store(false, .release);
        const W = struct {
            fn run(task: *Task, a: @TypeOf(args)) void {
                @call(.auto, f, a);
                task.done.store(true, .release);
            }
        };
        t.thread = std.Thread.spawn(.{}, W.run, .{ t, args }) catch return false;
        return true;
    }

    pub fn busy(t: *const Task) bool {
        return t.thread != null;
    }

    /// True once, when the work has finished; the thread is joined then.
    pub fn finished(t: *Task) bool {
        const th = t.thread orelse return false;
        if (!t.done.load(.acquire)) return false;
        th.join();
        t.thread = null;
        return true;
    }

    /// Waits for the work (shutdown, tests).
    pub fn wait(t: *Task) void {
        const th = t.thread orelse return;
        th.join();
        t.thread = null;
    }
};
