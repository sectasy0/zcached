//! Uncancelable synchronization primitives bound to the current runtime I/O.

const Io = @import("runtime_io");
const std = @import("std");

/// Exclusive lock whose waits use the active runtime's scheduler.
pub const Mutex = struct {
    /// Standard-library lock state; keep it paired with this wrapper.
    inner: std.Io.Mutex = .init,

    /// Callers waiting in `lockUrgent`.
    urgent: std.atomic.Value(u32) = .init(0),

    /// Attempts to take a held lock before the caller is suspended.
    const spins = 200;

    /// Acquires the lock without observing task cancellation. Most critical sections
    /// are much shorter than suspending and waking a fiber on another thread, so
    /// this retries for a few microseconds first.
    pub fn lock(self: *Mutex) void {
        while (self.urgent.load(.monotonic) != 0) {
            Io.sleepNanoseconds(20 * std.time.ns_per_us);
        }

        for (0..spins) |_| {
            if (self.inner.state.load(.monotonic) == .unlocked and self.inner.tryLock()) {
                return;
            }

            std.atomic.spinLoopHint();
        }

        self.inner.lockUncancelable(Io.get());
    }

    /// Acquires the lock ahead of callers of `lock` that arrive later. The lock is
    /// not fair, so busy fibers could otherwise keep a background thread waiting
    /// for seconds. Only for locks whose other callers hold nothing that the current
    /// owner needs: they do not give way until this caller owns the lock.
    pub fn lockUrgent(self: *Mutex) void {
        _ = self.urgent.fetchAdd(1, .monotonic);
        defer _ = self.urgent.fetchSub(1, .monotonic);

        self.inner.lockUncancelable(Io.get());
    }

    /// Releases a lock previously acquired through this wrapper.
    pub fn unlock(self: *Mutex) void {
        self.inner.unlock(Io.get());
    }
};

/// Reader/writer lock bound to the currently selected I/O backend. Nobody owns it while
/// asleep, unlike with `std.Io.RwLock`: a woken fiber first waits for its turn to run,
/// and would otherwise keep everyone else out for that long. In return, the lock does
/// not guarantee an order among callers that wait.
pub const RwLock = struct {
    state: std.atomic.Value(u32) = .init(0),

    /// Changes when sleepers should look at the lock again.
    epoch: std.atomic.Value(u32) = .init(0),

    /// Held exclusively.
    const writer: u32 = 1 << 31;

    /// A running writer waits for the readers to leave. New readers give way for a while.
    const pending: u32 = 1 << 30;

    /// Somebody sleeps until the lock is free.
    const sleepers: u32 = 1 << 29;

    /// Number of readers.
    const readers: u32 = sleepers - 1;

    /// Acquires exclusive ownership without cancellation. Retries before suspending
    /// the caller for the same reason as `Mutex.lock`.
    pub fn lock(self: *RwLock) void {
        while (true) {
            for (0..Mutex.spins) |_| {
                const state = self.state.load(.monotonic);
                if (state & (writer | readers) == 0) {
                    if (self.state.cmpxchgWeak(
                        state,
                        (state & sleepers) | writer,
                        .acquire,
                        .monotonic,
                    ) == null) {
                        return;
                    }
                } else if (state & pending == 0) {
                    _ = self.state.fetchOr(pending, .monotonic);
                }

                std.atomic.spinLoopHint();
            }

            _ = self.state.fetchAnd(~pending, .monotonic);
            self.sleepWhile(writer | readers);
        }
    }

    /// Acquires shared ownership without cancellation.
    pub fn lockShared(self: *RwLock) void {
        var blockers = writer | pending;
        while (true) {
            for (0..Mutex.spins) |_| {
                const state = self.state.load(.monotonic);
                if (state & blockers == 0) {
                    if (self.state.cmpxchgWeak(
                        state,
                        state + 1,
                        .acquire,
                        .monotonic,
                    ) == null) {
                        return;
                    }
                } else {
                    std.atomic.spinLoopHint();
                }
            }

            // The waiting writer may not be running.
            blockers = writer;
            self.sleepWhile(writer);
        }
    }

    /// Acquires shared ownership unless a writer has or wants the lock.
    pub fn tryLockShared(self: *RwLock) bool {
        const state = self.state.load(.monotonic);
        return state & (writer | pending) == 0 and
            self.state.cmpxchgStrong(
                state,
                state + 1,
                .acquire,
                .monotonic,
            ) == null;
    }

    fn sleepWhile(self: *RwLock, blockers: u32) void {
        const epoch = self.epoch.load(.acquire);

        // Whoever releases the lock after this changes the epoch.
        if (self.state.fetchOr(sleepers, .acq_rel) & blockers == 0) {
            return;
        }

        Io.get().futexWaitUncancelable(u32, &self.epoch.raw, epoch);
    }

    /// Releases exclusive ownership.
    pub fn unlock(self: *RwLock) void {
        if (self.state.fetchAnd(~writer, .acq_rel) & sleepers != 0) {
            self.wake();
        }
    }

    /// Releases one shared acquisition.
    pub fn unlockShared(self: *RwLock) void {
        const state = self.state.fetchSub(1, .acq_rel);
        if (state & readers == 1 and state & sleepers != 0) {
            self.wake();
        }
    }

    fn wake(self: *RwLock) void {
        _ = self.state.fetchAnd(~sleepers, .monotonic);
        _ = self.epoch.fetchAdd(1, .release);
        Io.get().futexWake(u32, &self.epoch.raw, std.math.maxInt(u32));
    }
};

/// Condition variable for waiting while holding a wrapped mutex.
pub const Condition = struct {
    /// Standard-library condition state.
    inner: std.Io.Condition = .init,

    /// Atomically releases `mutex` while waiting, then reacquires it.
    pub fn wait(self: *Condition, mutex: *Mutex) void {
        self.inner.waitUncancelable(Io.get(), &mutex.inner);
    }

    /// Wakes one waiter, if any.
    pub fn signal(self: *Condition) void {
        self.inner.signal(Io.get());
    }

    /// Wakes all current waiters.
    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(Io.get());
    }
};

/// Manually signaled event; setting wakes waiters until the event is reset.
pub const Event = struct {
    /// Standard-library event state, initially unset.
    inner: std.Io.Event = .unset,

    /// Waits without observing cancellation until the event is set.
    pub fn wait(self: *Event) void {
        self.inner.waitUncancelable(Io.get());
    }

    /// Sets the event and wakes waiters using the active backend.
    pub fn set(self: *Event) void {
        self.inner.set(Io.get());
    }

    /// Clears the signaled state; callers must coordinate against concurrent setters.
    pub fn reset(self: *Event) void {
        self.inner.reset();
    }
};
