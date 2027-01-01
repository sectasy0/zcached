//! Single-thread-owned evented I/O with stackful fibers and readiness-driven waits.
//! Fibers run on the backend's owner thread; foreign callers are dispatched through
//! futures, while blocking platform services are delegated to a private threaded
//! interface that does not schedule tasks.

const std = @import("std");
const builtin = @import("builtin");
pub const Reactor = @import("reactor.zig");
const winsock = if (builtin.os.tag == .windows) @import("winsock.zig") else undefined;
const Posix = if (builtin.os.tag != .windows) @import("evented/posix.zig") else undefined;
const Windows = if (builtin.os.tag == .windows) @import("evented/windows.zig") else undefined;
const Operation = @import("evented/operation.zig");
const Scheduler = @import("evented/scheduler.zig");
const Futex = @import("evented/futex.zig");
const Io = std.Io;
const posix = std.posix;
const Evented = @This();

/// Synchronous platform services are reused; their task scheduler is never used.
blocking: Io.Threaded,

/// One-shot readiness queue used to resume fibers blocked on sockets.
reactor: Reactor,

/// Allocator for fiber records, argument/result buffers, and scheduler state.
allocator: std.mem.Allocator,

/// Thread allowed to execute this backend's fibers and scheduler.
owner: std.Thread.Id,

/// Backend-aware lock protecting scheduler and fiber bookkeeping.
mutex: Lock,

/// Wakes foreign threads waiting for fiber/group completion.
condition: Condition,

/// Ready queue, socket waiters, deadlines, and current fiber.
scheduler: Scheduler.State(Fiber, Reactor.Key),

/// Embedded fiber representing execution outside a scheduled task.
main_fiber: Fiber,

/// Saved context to resume the scheduler after a fiber yields.
scheduler_context: Io.fiber.Context,

/// Guarded scheduler stack and storage for the scheduler's launch closure.
scheduler_stack: []align(16) u8,

/// How long the scheduler polls for events before it sleeps. Only the owner thread may
/// change it.
busy_poll_ns: u64 = 0,

/// Coalesces wake-pipe writes while one notification is already pending.
wake_pending: std.atomic.Value(bool) = .init(false),

/// Completed fiber awaiting scheduler bookkeeping and possible reclamation.
finished: ?*Fiber = null,

const FutexTable = Futex.Table(Evented, Fiber);

/// Fibers of all backends, and threads outside them, that wait on a futex word.
var futexes: FutexTable = .{};

/// Mutex whose blocking operations use this backend's synchronous I/O services.
const Lock = struct {
    /// Backend supplying an uncancelable I/O context for the lock operations.
    backend: *Evented,

    /// Underlying standard-library mutex.
    inner: Io.Mutex = .init,

    /// Acquires the mutex without allowing task cancellation to interrupt it.
    pub fn lock(self: *Lock) void {
        self.inner.lockUncancelable(self.backend.blocking.io());
    }

    /// Releases the mutex using the same backend context as acquisition.
    pub fn unlock(self: *Lock) void {
        self.inner.unlock(self.backend.blocking.io());
    }
};

/// Condition variable bound to a backend's platform I/O context.
const Condition = struct {
    /// Backend supplying the I/O interface used while waiting or waking.
    backend: *Evented,

    /// Underlying standard-library condition variable.
    inner: Io.Condition = .init,

    /// Atomically releases `mutex` while waiting, then reacquires it.
    fn wait(self: *Condition, mutex: *Lock) void {
        self.inner.waitUncancelable(self.backend.blocking.io(), &mutex.inner);
    }

    /// Wakes all threads waiting on this condition.
    pub fn broadcast(self: *Condition) void {
        self.inner.broadcast(self.backend.blocking.io());
    }
};

/// Data placed at the top of a new stack to enter a fiber or scheduler.
/// `fiber == null` identifies the scheduler's launch closure.
const Closure = extern struct { backend: *Evented, fiber: ?*Fiber };

/// Reason a fiber is parked, including its identity-check data where needed.
const Wait = union(enum) {
    /// Fiber is not waiting on an external event.
    none,

    /// Fiber awaits a one-shot descriptor readiness notification.
    socket: Reactor.Key,

    /// Fiber is registered in the futex table.
    futex,

    /// Fiber awaits completion of another future.
    future: *Fiber,

    /// Fiber awaits all members of a task group.
    group: *Io.Group,

    /// Fiber awaits only its deadline.
    timer,
};

/// Stack, context, callback, and scheduler state for one task.
const Fiber = struct {
    /// Saved machine state used when this fiber is suspended.
    context: Io.fiber.Context = undefined,

    /// Execution stack, returned to the scheduler after the task finishes.
    stack: ?[]align(16) u8 = null,

    /// Aligned copy of callback arguments retained until task destruction.
    arguments: ?[]align(64) u8 = null,

    /// Aligned callback result buffer copied out by await.
    result: ?[]align(64) u8 = null,

    /// Entry callback for a future, absent for group-only tasks.
    start: ?*const fn (*const anyopaque, *anyopaque) void = null,

    /// Entry callback for a group task, mutually exclusive with `start`.
    group_start: ?*const fn (*const anyopaque) void = null,

    /// Group accounting owner; group fibers are reclaimed when they finish.
    group: ?*Io.Group = null,

    /// Next fiber in the backend's live-fiber list.
    next: ?*Fiber = null,

    /// Next fiber in the scheduler's ready queue.
    ready_next: ?*Fiber = null,

    /// Next fiber waiting on the same socket readiness key.
    socket_wait_next: ?*Fiber = null,

    /// Next fiber awaiting the same future.
    future_wait_next: ?*Fiber = null,

    /// Next fiber awaiting the same group.
    group_wait_next: ?*Fiber = null,

    /// Next fiber that belongs to the same group.
    group_member_next: ?*Fiber = null,

    /// Current position in the scheduler deadline heap.
    deadline_index: ?usize = null,

    /// Prevents duplicate insertion into the ready queue.
    queued: bool = false,

    /// Socket operations since the scheduler last resumed this fiber.
    socket_operations: u8 = 0,

    /// Socket whose last read by this fiber returned less than was asked for, so that
    /// another read would most likely find nothing.
    drained: ?Io.net.Socket.Handle = null,

    /// Set by scheduler after the callback returns.
    done: bool = false,

    /// True while the fiber is suspended awaiting an event or another fiber.
    parked: bool = false,

    /// Pending cancellation delivered at a cancellation point when unblocked.
    cancel_requested: bool = false,

    /// Cancellation shielding state carried across fiber switches.
    protection: Io.CancelProtection = .unblocked,

    /// Whether a wakeup may resume this fiber by delivering cancellation.
    cancelable: bool = true,

    /// Current wait target used by scheduler wakeup scans.
    wait: Wait = .none,

    /// Optional timeout deadline for timer and timed waits.
    deadline: ?Io.Clock.Timestamp = null,
};

/// Initializes native readiness, wakeup, guarded-stack, and scheduler state.
/// This backend must be deinitialized on its owner thread after all fibers finish.
/// It leaves the process's signal handlers alone; socket writes never raise SIGPIPE.
pub fn init(self: *Evented, allocator: std.mem.Allocator) !void {
    if (!Io.fiber.supported) @compileError("evented I/O requires a supported fiber architecture");

    var reactor = try Reactor.init(allocator);
    errdefer reactor.deinit();

    const wake_pipe = if (builtin.os.tag == .windows) {} else try Io.Threaded.pipe2(.{
        .NONBLOCK = true,
        .CLOEXEC = true,
    });
    errdefer if (builtin.os.tag != .windows) {
        Io.Threaded.closeFd(wake_pipe[0]);
        Io.Threaded.closeFd(wake_pipe[1]);
    };

    const stack = try Scheduler.allocateStack();
    errdefer Scheduler.freeStack(stack);

    if (builtin.os.tag != .windows) {
        try reactor.arm(.{ .fd = wake_pipe[0], .interest = .read });
    }

    self.* = .{
        .blocking = platformServices(allocator),
        .reactor = reactor,
        .allocator = allocator,
        .owner = std.Thread.getCurrentId(),
        .mutex = .{ .backend = self },
        .condition = .{ .backend = self },
        .scheduler = undefined,
        .main_fiber = .{},
        .scheduler_context = undefined,
        .scheduler_stack = stack,
    };

    self.scheduler.init(&self.main_fiber, wake_pipe);

    const closure: *Closure = @ptrCast(@alignCast(stack[stack.len - @sizeOf(Closure) ..].ptr));
    closure.* = .{ .backend = self, .fiber = null };
    self.scheduler_context = contextFor(closure);
}

/// `Io.Threaded.init` replaces the process's SIGIO and SIGPIPE handlers, which a
/// library must not do. They only serve its task scheduler, which stays unused.
fn platformServices(allocator: std.mem.Allocator) Io.Threaded {
    var services: Io.Threaded = .init_single_threaded;
    services.allocator = allocator;

    return services;
}

/// Makes the calling thread the owner of a backend that has no fibers. The caller
/// must ensure that the previous owner no longer uses it.
pub fn adopt(self: *Evented) void {
    std.debug.assert(self.scheduler.fibers == null);
    self.owner = std.Thread.getCurrentId();
}

/// Releases native resources and invalidates this backend.
/// The caller must ensure no asynchronous fibers remain; the suspended scheduler
/// then owns nothing besides its stack.
pub fn deinit(self: *Evented) void {
    std.debug.assert(self.scheduler.fibers == null);
    self.reactor.deinit();
    self.scheduler.deinit(self.allocator);

    if (builtin.os.tag != .windows) {
        Io.Threaded.closeFd(self.scheduler.wake_pipe[0]);
        Io.Threaded.closeFd(self.scheduler.wake_pipe[1]);
    }

    Scheduler.freeStack(self.scheduler_stack);
    self.blocking.deinit();
    self.* = undefined;
}

/// Sets the maximum number of completed fiber stacks retained by this backend.
pub fn setStackPoolCapacity(self: *Evented, capacity: usize) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    self.scheduler.setStackPoolCapacity(capacity);
}

/// Sets the guarded stack size used for subsequently allocated fibers.
pub fn setStackPoolSize(self: *Evented, stack_size: usize) !void {
    self.mutex.lock();
    defer self.mutex.unlock();

    try self.scheduler.setStackPoolSize(stack_size);
}

/// Builds the I/O interface whose task operations use this fiber scheduler.
pub fn io(self: *Evented) Io {
    return .{ .userdata = &self.blocking, .vtable = &vtable };
}

/// Starts from the threaded vtable and replaces supported operations with evented versions.
const vtable: Io.VTable = blk: {
    var services: Io.Threaded = undefined;
    var result = services.io().vtable.*;
    result.async = asyncStart;
    result.concurrent = concurrent;
    result.await = awaitFuture;
    result.cancel = cancelFuture;
    result.groupAsync = groupAsync;
    result.groupConcurrent = groupConcurrent;
    result.groupAwait = groupAwait;
    result.groupCancel = groupCancel;
    result.recancel = recancel;
    result.swapCancelProtection = swapCancelProtection;
    result.checkCancel = checkCancel;
    result.futexWait = futexWait;
    result.futexWaitUncancelable = futexWaitUncancelable;
    result.futexWake = futexWake;
    result.sleep = sleep;
    result.netListenIp = netListenIp;
    result.netAccept = netAccept;
    result.netClose = netClose;
    result.netConnectIp = netConnectIp;
    result.netBindIp = Operation.bindIp;
    result.netListenUnix = Operation.listenUnix;
    result.netConnectUnix = Operation.connectUnix;
    result.netSocketCreatePair = Operation.pair;
    result.netWriteFile = Operation.writeFile;
    result.netLookup = Operation.lookup;
    result.operate = operate;
    result.batchAwaitAsync = batchAwaitAsync;
    result.batchAwaitConcurrent = batchAwaitConcurrent;
    result.batchCancel = batchCancel;

    break :blk result;
};

/// Recovers the containing backend from the userdata pointer passed by `Io`.
fn from(userdata: ?*anyopaque) *Evented {
    const blocking: *Io.Threaded = @ptrCast(@alignCast(userdata));
    return @alignCast(@fieldParentPtr("blocking", blocking));
}

/// Returns the currently executing fiber only on the backend's owner thread.
pub fn active(self: *Evented) ?*Fiber {
    return if (std.Thread.getCurrentId() == self.owner) self.scheduler.current else null;
}

/// Constructs the initial ABI-specific context pointing at a launch closure.
fn contextFor(closure: *Closure) Io.fiber.Context {
    return switch (builtin.cpu.arch) {
        .aarch64 => .{ .sp = @intFromPtr(closure), .fp = 0, .pc = @intFromPtr(&entry) },
        .x86_64 => .{
            .rsp = @intFromPtr(closure) - if (builtin.os.tag == .windows) 56 else @sizeOf(usize),
            .rbp = 0,
            .rip = @intFromPtr(&entry),
        },
        else => @compileError("evented I/O currently supports aarch64 and x86_64"),
    };
}

/// Architecture entry stub that terminates unwinding before entering Zig code.
fn entry() callconv(.naked) noreturn {
    // Terminate stack unwinding at the fiber root instead of retaining the previous
    // fiber's return address.
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\ mov x0, sp
            \\ mov x30, xzr
            \\ b %[run]
            :
            : [run] "i" (&run),
        ),
        // Windows entry rsp is 8-byte aligned; 184 bytes restores 16-byte alignment for movaps.
        .x86_64 => if (builtin.os.tag == .windows) asm volatile (
            \\ leaq 56(%%rsp), %%rcx
            \\ movq $0, (%%rsp)
            \\ jmp %[run:P]
            :
            : [run] "X" (&run),
        ) else asm volatile (
            \\ leaq 8(%%rsp), %%rdi
            \\ movq $0, (%%rsp)
            \\ jmp %[run:P]
            :
            : [run] "X" (&run),
        ),
        else => unreachable,
    }
}

/// Dispatches a newly entered stack to its callback or to the scheduler loop.
fn run(closure: *Closure) callconv(.c) noreturn {
    const self = closure.backend;
    if (closure.fiber) |fiber| {
        if (fiber.group_start) |start| {
            start(fiber.arguments.?.ptr);
        } else {
            fiber.start.?(fiber.arguments.?.ptr, fiber.result.?.ptr);
        }

        self.finished = fiber;
        self.switchToScheduler();
        unreachable;
    }

    Scheduler.run(self);
}

/// Saves the current fiber and transfers execution to the scheduler context.
pub fn switchToScheduler(self: *Evented) void {
    const message: Io.fiber.Switch = .{
        .old = &self.scheduler.current.context,
        .new = &self.scheduler_context,
    };

    switchContext(&message);
}

/// Invokes the ABI-specific context switch with the supplied old/new contexts.
fn switchContext(message: *const Io.fiber.Switch) void {
    const call: *const fn (*const Io.fiber.Switch) callconv(.c) void = @ptrCast(&switchAssembly);
    call(message);
}

// Writing FPCR is slow, so it is restored only if it differs.
// Save the C ABI's callee-saved state explicitly; inline fiber asm loses live registers
// in optimized Zig 0.17 builds.
/// Saves and restores the ABI-preserved machine state during a fiber switch.
fn switchAssembly() callconv(.naked) void {
    switch (builtin.cpu.arch) {
        .aarch64 => asm volatile (
            \\ sub sp, sp, #176
            \\ stp x19, x20, [sp, #0]
            \\ stp x21, x22, [sp, #16]
            \\ stp x23, x24, [sp, #32]
            \\ stp x25, x26, [sp, #48]
            \\ stp x27, x28, [sp, #64]
            \\ stp x29, x30, [sp, #80]
            \\ mrs x9, fpcr
            \\ str x9, [sp, #96]
            \\ stp d8, d9, [sp, #112]
            \\ stp d10, d11, [sp, #128]
            \\ stp d12, d13, [sp, #144]
            \\ stp d14, d15, [sp, #160]
            \\ ldp x1, x2, [x0]
            \\ mov x4, sp
            \\ stp x4, x29, [x1]
            \\ adr x5, 0f
            \\ str x5, [x1, #16]
            \\ ldr x3, [x2, #16]
            \\ ldp x4, x29, [x2]
            \\ mov sp, x4
            \\ br x3
            \\0:
            \\ ldr x9, [sp, #96]
            \\ mrs x10, fpcr
            \\ cmp x9, x10
            \\ b.eq 1f
            \\ msr fpcr, x9
            \\1:
            \\ ldp d8, d9, [sp, #112]
            \\ ldp d10, d11, [sp, #128]
            \\ ldp d12, d13, [sp, #144]
            \\ ldp d14, d15, [sp, #160]
            \\ ldp x19, x20, [sp, #0]
            \\ ldp x21, x22, [sp, #16]
            \\ ldp x23, x24, [sp, #32]
            \\ ldp x25, x26, [sp, #48]
            \\ ldp x27, x28, [sp, #64]
            \\ ldp x29, x30, [sp, #80]
            \\ add sp, sp, #176
            \\ ret
        ),
        .x86_64 => if (builtin.os.tag == .windows) asm volatile (
            \\ pushq %%rbx
            \\ pushq %%rbp
            \\ pushq %%rsi
            \\ pushq %%rdi
            \\ pushq %%r12
            \\ pushq %%r13
            \\ pushq %%r14
            \\ pushq %%r15
            \\ subq $184, %%rsp
            \\ movaps %%xmm6, 0(%%rsp)
            \\ movaps %%xmm7, 16(%%rsp)
            \\ movaps %%xmm8, 32(%%rsp)
            \\ movaps %%xmm9, 48(%%rsp)
            \\ movaps %%xmm10, 64(%%rsp)
            \\ movaps %%xmm11, 80(%%rsp)
            \\ movaps %%xmm12, 96(%%rsp)
            \\ movaps %%xmm13, 112(%%rsp)
            \\ movaps %%xmm14, 128(%%rsp)
            \\ movaps %%xmm15, 144(%%rsp)
            \\ stmxcsr 160(%%rsp)
            \\ fnstcw 164(%%rsp)
            \\ movq (%%rcx), %%rax
            \\ movq 8(%%rcx), %%rdx
            \\ movq %%rsp, (%%rax)
            \\ movq %%rbp, 8(%%rax)
            \\ leaq 0f(%%rip), %%r8
            \\ movq %%r8, 16(%%rax)
            \\ movq (%%rdx), %%rsp
            \\ movq 8(%%rdx), %%rbp
            \\ jmpq *16(%%rdx)
            \\0:
            \\ movaps 0(%%rsp), %%xmm6
            \\ movaps 16(%%rsp), %%xmm7
            \\ movaps 32(%%rsp), %%xmm8
            \\ movaps 48(%%rsp), %%xmm9
            \\ movaps 64(%%rsp), %%xmm10
            \\ movaps 80(%%rsp), %%xmm11
            \\ movaps 96(%%rsp), %%xmm12
            \\ movaps 112(%%rsp), %%xmm13
            \\ movaps 128(%%rsp), %%xmm14
            \\ movaps 144(%%rsp), %%xmm15
            \\ ldmxcsr 160(%%rsp)
            \\ fldcw 164(%%rsp)
            \\ addq $184, %%rsp
            \\ popq %%r15
            \\ popq %%r14
            \\ popq %%r13
            \\ popq %%r12
            \\ popq %%rdi
            \\ popq %%rsi
            \\ popq %%rbp
            \\ popq %%rbx
            \\ retq
        ) else asm volatile (
            \\ pushq %%rbx
            \\ pushq %%rbp
            \\ pushq %%r12
            \\ pushq %%r13
            \\ pushq %%r14
            \\ pushq %%r15
            \\ subq $16, %%rsp
            \\ stmxcsr (%%rsp)
            \\ fnstcw 4(%%rsp)
            \\ movq (%%rdi), %%rax
            \\ movq 8(%%rdi), %%rdx
            \\ movq %%rsp, (%%rax)
            \\ movq %%rbp, 8(%%rax)
            \\ leaq 0f(%%rip), %%rcx
            \\ movq %%rcx, 16(%%rax)
            \\ movq (%%rdx), %%rsp
            \\ movq 8(%%rdx), %%rbp
            \\ jmpq *16(%%rdx)
            \\0:
            \\ ldmxcsr (%%rsp)
            \\ fldcw 4(%%rsp)
            \\ addq $16, %%rsp
            \\ popq %%r15
            \\ popq %%r14
            \\ popq %%r13
            \\ popq %%r12
            \\ popq %%rbp
            \\ popq %%rbx
            \\ retq
        ),
        else => unreachable,
    }
}

/// Places the current fiber on the ready queue before yielding to the scheduler.
fn yieldReady(self: *Evented) void {
    Scheduler.yieldReady(self);
}

/// Notifies a scheduler blocked in the reactor through the nonblocking wake pipe.
/// On the owner thread the scheduler is not blocked: it checks the ready queue
/// before it waits again.
fn notify(self: *Evented) void {
    if (std.Thread.getCurrentId() == self.owner) return;

    if (builtin.os.tag == .windows) {
        self.reactor.notify();
        return;
    }

    if (self.wake_pending.swap(true, .acq_rel)) return;

    const byte = [_]u8{1};
    while (true) {
        const result = posix.system.write(self.scheduler.wake_pipe[1], &byte, byte.len);
        switch (posix.errno(result)) {
            .SUCCESS, .AGAIN => return,
            .INTR => continue,
            else => |err| {
                self.wake_pending.store(false, .release);
                std.log.err("reactor wake failed: {s}", .{@tagName(err)});
                @panic("reactor wake failed");
            },
        }
    }
}

/// Appends a live fiber once to the ready queue and clears its parked state.
pub fn enqueue(self: *Evented, fiber: *Fiber) void {
    Scheduler.enqueue(self, fiber);
}

pub fn switchToFiber(self: *Evented, fiber: *Fiber) void {
    const message: Io.fiber.Switch = .{ .old = &self.scheduler_context, .new = &fiber.context };
    switchContext(&message);
}

pub fn consumeWake(self: *Evented, key: Reactor.Key) bool {
    if (builtin.os.tag == .windows or key.fd != self.scheduler.wake_pipe[0]) return false;

    var bytes: [256]u8 = undefined;
    while (true) {
        const result = posix.system.read(key.fd, &bytes, bytes.len);
        switch (posix.errno(result)) {
            .SUCCESS, .AGAIN => break,
            .INTR => continue,
            else => |err| {
                std.log.err("reactor wake drain failed: {s}", .{@tagName(err)});
                @panic("reactor wake drain failed");
            },
        }
    }

    self.wake_pending.store(false, .release);

    self.reactor.arm(key) catch |err| {
        std.log.err("reactor wake registration failed: {s}", .{@errorName(err)});
        @panic("reactor wake registration failed");
    };

    return true;
}

/// Allocates a fiber stack and aligned argument/result storage.
/// Callback alignments above 64 bytes are rejected as unavailable.
fn create(
    self: *Evented,
    result_len: usize,
    alignment: std.mem.Alignment,
    arguments: []const u8,
    arguments_alignment: std.mem.Alignment,
) !*Fiber {
    if (alignment.compare(.gt, .@"64") or arguments_alignment.compare(.gt, .@"64")) {
        return error.ConcurrencyUnavailable;
    }

    const fiber = try self.allocator.create(Fiber);
    errdefer self.allocator.destroy(fiber);

    self.mutex.lock();

    const stack = self.scheduler.acquireStack() catch |err| {
        self.mutex.unlock();
        return err;
    };

    self.mutex.unlock();

    errdefer {
        self.mutex.lock();
        self.scheduler.releaseStack(stack);
        self.mutex.unlock();
    }

    const args = try self.allocator.alignedAlloc(u8, .@"64", @max(arguments.len, 1));
    errdefer self.allocator.free(args);

    const result = try self.allocator.alignedAlloc(u8, .@"64", @max(result_len, 1));
    fiber.* = .{ .stack = stack, .arguments = args, .result = result };
    @memcpy(args[0..arguments.len], arguments);

    const closure: *Closure = @ptrCast(@alignCast(stack[stack.len - @sizeOf(Closure) ..].ptr));
    closure.* = .{ .backend = self, .fiber = fiber };
    fiber.context = contextFor(closure);

    return fiber;
}

/// Releases all owned buffers and the stack of a completed fiber.
pub fn destroy(self: *Evented, fiber: *Fiber) void {
    self.scheduler.destroy(self.allocator, fiber);
}

/// Removes a fiber from the live list; the caller must hold the backend mutex.
pub fn unlink(self: *Evented, fiber: *Fiber) void {
    self.scheduler.unlink(fiber);
}

/// Creates and schedules a future-backed fiber, returning its opaque future handle.
/// Allocation or unsupported alignment is reported as concurrency unavailable.
fn concurrent(
    userdata: ?*anyopaque,
    result_len: usize,
    alignment: std.mem.Alignment,
    arguments: []const u8,
    arguments_alignment: std.mem.Alignment,
    start: *const fn (*const anyopaque, *anyopaque) void,
) Io.ConcurrentError!*Io.AnyFuture {
    const self = from(userdata);
    const fiber = self.create(
        result_len,
        alignment,
        arguments,
        arguments_alignment,
    ) catch return error.ConcurrencyUnavailable;

    fiber.start = start;
    self.mutex.lock();
    fiber.next = self.scheduler.fibers;
    self.scheduler.fibers = fiber;
    self.enqueue(fiber);
    self.mutex.unlock();
    self.notify();

    return @ptrCast(fiber);
}

/// Starts asynchronous work, falling back to inline execution if scheduling fails.
fn asyncStart(
    userdata: ?*anyopaque,
    result: []u8,
    alignment: std.mem.Alignment,
    arguments: []const u8,
    arguments_alignment: std.mem.Alignment,
    start: *const fn (*const anyopaque, *anyopaque) void,
) ?*Io.AnyFuture {
    return concurrent(
        userdata,
        result.len,
        alignment,
        arguments,
        arguments_alignment,
        start,
    ) catch {
        start(arguments.ptr, result.ptr);
        return null;
    };
}

/// Marks cancellation pending and makes an eligible parked fiber runnable.
fn requestCancel(self: *Evented, fiber: *Fiber) void {
    @atomicStore(bool, &fiber.cancel_requested, true, .monotonic);

    if (fiber.parked and fiber.cancelable and fiber.protection == .unblocked) {
        self.enqueue(fiber);
    }
}

/// Waits for a future, copies its result to caller storage, and reclaims it.
/// Owner-thread callers suspend as fibers; foreign callers block on a condition.
fn awaitFuture(
    userdata: ?*anyopaque,
    future: *Io.AnyFuture,
    result: []u8,
    _: std.mem.Alignment,
) void {
    const self = from(userdata);
    const fiber: *Fiber = @ptrCast(@alignCast(future));
    self.mutex.lock();

    while (!fiber.done) {
        if (self.active()) |caller| {
            caller.wait = .{ .future = fiber };
            caller.cancelable = false;
            caller.parked = true;
            self.scheduler.addFutureWaiter(self.allocator, caller, fiber);
            self.mutex.unlock();
            self.switchToScheduler();
            self.mutex.lock();
            self.scheduler.removeFutureWaiter(caller, fiber);
            caller.wait = .none;
        } else {
            self.condition.wait(&self.mutex);
        }
    }

    @memcpy(result, fiber.result.?[0..result.len]);
    self.unlink(fiber);
    self.destroy(fiber);
    self.mutex.unlock();
}

/// Requests cancellation, wakes the target if needed, then awaits its final result.
fn cancelFuture(
    userdata: ?*anyopaque,
    future: *Io.AnyFuture,
    result: []u8,
    alignment: std.mem.Alignment,
) void {
    const self = from(userdata);
    self.mutex.lock();
    self.requestCancel(@ptrCast(@alignCast(future)));
    self.mutex.unlock();
    self.notify();
    awaitFuture(userdata, future, result, alignment);
}

/// Adds a group task and increments group accounting before scheduling it.
fn groupConcurrent(
    userdata: ?*anyopaque,
    group: *Io.Group,
    arguments: []const u8,
    alignment: std.mem.Alignment,
    start: *const fn (*const anyopaque) void,
) Io.ConcurrentError!void {
    const self = from(userdata);
    const fiber = self.create(0, .@"1", arguments, alignment) catch {
        return error.ConcurrencyUnavailable;
    };

    fiber.group_start = start;
    fiber.group = group;
    self.mutex.lock();

    self.scheduler.addGroupMember(self.allocator, fiber, group) catch {
        self.destroy(fiber);
        self.mutex.unlock();

        return error.ConcurrencyUnavailable;
    };

    group.state += 2;
    group.token.store(group, .release);
    fiber.cancel_requested = group.state & 1 != 0;
    fiber.next = self.scheduler.fibers;

    self.scheduler.fibers = fiber;
    self.enqueue(fiber);
    self.mutex.unlock();
    self.notify();
}

/// Adds group work or runs the callback inline if fiber creation is unavailable.
fn groupAsync(
    userdata: ?*anyopaque,
    group: *Io.Group,
    arguments: []const u8,
    alignment: std.mem.Alignment,
    start: *const fn (*const anyopaque) void,
) void {
    groupConcurrent(
        userdata,
        group,
        arguments,
        alignment,
        start,
    ) catch {
        start(arguments.ptr);
    };
}

/// Waits for group completion and propagates cancellation to group members when requested.
fn waitGroup(self: *Evented, group: *Io.Group, cancel_requested: bool) bool {
    self.mutex.lock();

    var canceled = cancel_requested;
    while (group.token.load(.acquire) != null) {
        if (canceled) {
            group.state |= 1;

            var fiber = self.scheduler.groupMembers(group);
            while (fiber) |member| {
                fiber = member.group_member_next;
                self.requestCancel(member);
            }
        }

        if (self.active()) |caller| {
            if (!cancel_requested and caller.cancel_requested and caller.protection == .unblocked) {
                caller.cancel_requested = false;
                canceled = true;

                continue;
            }

            caller.wait = .{ .group = group };
            caller.cancelable = !cancel_requested;
            caller.parked = true;
            self.scheduler.addGroupWaiter(self.allocator, caller, group);
            self.mutex.unlock();
            self.notify();
            self.switchToScheduler();
            self.mutex.lock();
            self.scheduler.removeGroupWaiter(caller, group);
            caller.wait = .none;
        } else {
            self.notify();
            self.condition.wait(&self.mutex);
        }
    }

    self.mutex.unlock();

    return canceled;
}

/// Awaits every group member and reports cancellation to the caller.
fn groupAwait(userdata: ?*anyopaque, group: *Io.Group, _: *anyopaque) Io.Cancelable!void {
    if (from(userdata).waitGroup(group, false)) return error.Canceled;
}

/// Cancels outstanding group members and waits for their cleanup to finish.
fn groupCancel(userdata: ?*anyopaque, group: *Io.Group, _: *anyopaque) void {
    _ = from(userdata).waitGroup(group, true);
}

/// Persistent state shared by asynchronous batch operation callbacks.
const BatchState = struct {
    /// Tracks tasks launched for the batch so cancellation joins them.
    group: Io.Group = .init,

    /// Signals that a worker has updated completion or pending state.
    event: Io.Event = .unset,
};

/// Executes one submitted batch item and moves it to completed or reusable storage.
fn batchRun(
    self: *Evented,
    batch: *Io.Batch,
    state: *BatchState,
    index: Io.Operation.OptionalIndex,
    operation: Io.Operation,
) void {
    const result = self.io().operate(operation) catch error.Canceled;
    self.mutex.lock();

    const slot = &batch.storage[index.toIndex()];
    const node = slot.pending.node;
    if (node.prev == .none) {
        batch.pending.head = node.next;
    } else {
        batch.storage[node.prev.toIndex()].pending.node.next = node.next;
    }

    if (node.next == .none) {
        batch.pending.tail = node.prev;
    } else {
        batch.storage[node.next.toIndex()].pending.node.prev = node.prev;
    }

    if (result) |completed| {
        if (batch.completed.tail == .none) {
            batch.completed.head = index;
        } else {
            batch.storage[batch.completed.tail.toIndex()].completion.node.next = index;
        }

        batch.completed.tail = index;
        slot.* = .{ .completion = .{ .node = .{ .next = .none }, .result = completed } };
    } else |_| {
        slot.* = .{ .unused = .{ .prev = batch.unused.tail, .next = .none } };

        if (batch.unused.tail == .none) {
            batch.unused.head = index;
        } else {
            batch.storage[batch.unused.tail.toIndex()].unused.next = index;
        }

        batch.unused.tail = index;
    }

    self.mutex.unlock();
    state.event.set(self.io());
}

/// Dispatches submitted batch operations concurrently until a result, timeout,
/// or idle state is reached; timed-out work remains cancelable through the batch.
fn batchAwaitConcurrent(
    userdata: ?*anyopaque,
    batch: *Io.Batch,
    timeout: Io.Timeout,
) Io.Batch.AwaitConcurrentError!void {
    const self = from(userdata);
    if (self.active() == null) {
        var future = try self.io().concurrent(batchAwaitConcurrent, .{ userdata, batch, timeout });
        return future.await(self.io());
    }

    errdefer batch.cancel(self.io());

    const deadline = timeout.toDeadline(self.io());
    if (soleSocketOperation(batch)) |operation| {
        completeSubmission(batch, try self.operateSocket(operation, deadline));
        return;
    }

    const state: *BatchState = if (batch.userdata) |ptr| @ptrCast(@alignCast(ptr)) else blk: {
        const allocated = self.allocator.create(
            BatchState,
        ) catch return error.ConcurrencyUnavailable;

        allocated.* = .{};
        batch.userdata = allocated;

        break :blk allocated;
    };

    while (batch.submitted.head != .none) {
        const index = batch.submitted.head;
        const slot = &batch.storage[index.toIndex()];
        const submission = slot.submission;
        try state.group.concurrent(
            self.io(),
            batchRun,
            .{ self, batch, state, index, submission.operation },
        );

        self.mutex.lock();
        batch.submitted.head = submission.node.next;
        if (batch.submitted.head == .none) {
            batch.submitted.tail = .none;
        }

        slot.* = .{ .pending = .{
            .node = .{ .prev = batch.pending.tail, .next = .none },
            .tag = std.meta.activeTag(submission.operation),
            .userdata = undefined,
        } };

        if (batch.pending.tail == .none) {
            batch.pending.head = index;
        } else {
            batch.storage[batch.pending.tail.toIndex()].pending.node.next = index;
        }

        batch.pending.tail = index;
        self.mutex.unlock();
    }

    while (true) {
        self.mutex.lock();

        if (batch.completed.head != .none or batch.pending.head == .none) {
            const idle = batch.pending.head == .none;
            self.mutex.unlock();

            if (idle) {
                batchCancel(userdata, batch);
            }

            return;
        }

        state.event.reset();
        self.mutex.unlock();
        try state.event.waitTimeout(self.io(), deadline);
    }
}

/// Returns the operation of a batch that consists of a single unstarted socket read
/// or write. The calling fiber can run it itself, with the deadline as its park limit.
fn soleSocketOperation(batch: *const Io.Batch) ?Io.Operation {
    if (batch.userdata != null or batch.completed.head != .none or batch.pending.head != .none) {
        return null;
    }

    if (batch.submitted.head == .none or batch.submitted.head != batch.submitted.tail) return null;

    const operation = batch.storage[batch.submitted.head.toIndex()].submission.operation;

    return switch (operation) {
        .net_read, .net_write => operation,
        else => null,
    };
}

/// Moves the first submitted operation to the completed list.
fn completeSubmission(batch: *Io.Batch, result: Io.Operation.Result) void {
    const index = batch.submitted.head;
    batch.submitted.head = batch.storage[index.toIndex()].submission.node.next;
    if (batch.submitted.head == .none) {
        batch.submitted.tail = .none;
    }

    batch.storage[index.toIndex()] = .{ .completion = .{
        .node = .{ .next = .none },
        .result = result,
    } };

    if (batch.completed.tail == .none) {
        batch.completed.head = index;
    } else {
        batch.storage[batch.completed.tail.toIndex()].completion.node.next = index;
    }

    batch.completed.tail = index;
}

/// Completes one submitted operation inline or waits for concurrent work.
fn batchAwaitAsync(userdata: ?*anyopaque, batch: *Io.Batch) Io.Cancelable!void {
    const self = from(userdata);
    errdefer batch.cancel(self.io());

    if (batch.submitted.head != .none) {
        const submission = batch.storage[batch.submitted.head.toIndex()].submission;
        completeSubmission(batch, try self.io().operate(submission.operation));
    } else if (batch.pending.head != .none) {
        batchAwaitConcurrent(userdata, batch, .none) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout, error.ConcurrencyUnavailable => unreachable,
        };
    } else {
        batchCancel(userdata, batch);
    }
}

/// Cancels and joins batch work, then frees its persistent state.
fn batchCancel(userdata: ?*anyopaque, batch: *Io.Batch) void {
    const self = from(userdata);
    if (batch.userdata) |ptr| {
        const state: *BatchState = @ptrCast(@alignCast(ptr));
        state.group.cancel(self.io());
        self.allocator.destroy(state);
        batch.userdata = null;
    }
}

/// Delivers pending cancellation at an unblocked cancellation point.
fn checkCancel(userdata: ?*anyopaque) Io.Cancelable!void {
    const self = from(userdata);
    if (self.active()) |fiber| {
        // Other threads set this flag. A request missed here is seen before parking.
        if (!@atomicLoad(bool, &fiber.cancel_requested, .monotonic)) return;

        self.mutex.lock();
        defer self.mutex.unlock();

        if (fiber.cancel_requested and fiber.protection == .unblocked) {
            fiber.cancel_requested = false;
            return error.Canceled;
        }
    } else {
        try self.blocking.io().checkCancel();
    }
}

/// Marks cancellation pending for the active fiber or threaded caller.
fn recancel(userdata: ?*anyopaque) void {
    const self = from(userdata);
    if (self.active()) |fiber| {
        self.mutex.lock();
        fiber.cancel_requested = true;
        self.mutex.unlock();
    } else {
        self.blocking.io().recancel();
    }
}

/// Replaces cancellation shielding and returns the prior protection state.
fn swapCancelProtection(
    userdata: ?*anyopaque,
    protection: Io.CancelProtection,
) Io.CancelProtection {
    const self = from(userdata);
    if (self.active()) |fiber| {
        self.mutex.lock();
        defer self.mutex.unlock();

        const previous = fiber.protection;
        fiber.protection = protection;

        return previous;
    }

    return self.blocking.io().swapCancelProtection(protection);
}

/// Parks the active fiber on a wait condition and optional deadline.
/// Socket watches are shared among matching fibers and disarmed only when the
/// final waiter leaves; cancellation is checked before and after the wait.
fn park(self: *Evented, wait: Wait, timeout: Io.Timeout, cancelable: bool) Io.Cancelable!void {
    return Scheduler.park(self, wait, timeout, cancelable, false);
}

/// Waits until a futex word changes, times out, or the fiber is canceled.
fn futexWait(
    userdata: ?*anyopaque,
    ptr: *const u32,
    expected: u32,
    timeout: Io.Timeout,
) Io.Cancelable!void {
    const self = from(userdata);
    if (self.active() == null) return self.blockThread(ptr, expected, timeout, true);
    if (@atomicLoad(u32, ptr, .acquire) != expected) return;

    try self.parkFutex(ptr, expected, timeout, true);
}

/// Waits on a futex without cancellation or a deadline.
fn futexWaitUncancelable(userdata: ?*anyopaque, ptr: *const u32, expected: u32) void {
    const self = from(userdata);
    if (self.active() == null) {
        return self.blockThread(ptr, expected, .none, false) catch unreachable;
    }

    if (@atomicLoad(u32, ptr, .acquire) != expected) return;

    self.parkFutex(ptr, expected, .none, false) catch unreachable;
}

/// Blocks a thread that runs no fiber until a wake on `ptr`, the timeout, or
/// cancellation; may also return early. Threads queue together with fibers:
/// a mutex wakes one waiter at a time, and fibers would otherwise starve them.
fn blockThread(
    self: *Evented,
    ptr: *const u32,
    expected: u32,
    timeout: Io.Timeout,
    cancelable: bool,
) Io.Cancelable!void {
    const services = self.blocking.io();
    const bucket = futexes.bucket(ptr);
    var waiter: FutexTable.Waiter = .{ .sleeper = .{ .thread = 0 }, .address = ptr };

    // Selecting the union field reads the union without synchronization, which is
    // only safe while no waker can reach `waiter`.
    const word = &waiter.sleeper.thread;

    bucket.mutex.lockUncancelable(services);
    if (@atomicLoad(u32, ptr, .acquire) != expected) return bucket.mutex.unlock(services);

    bucket.append(&waiter);
    bucket.mutex.unlock(services);

    const outcome = if (cancelable)
        services.vtable.futexWait(services.userdata, word, 0, timeout)
    else
        services.vtable.futexWaitUncancelable(services.userdata, word, 0);

    // Taking the mutex also waits for the waker to finish with `waiter`.
    bucket.mutex.lockUncancelable(services);

    const woken = !waiter.linked;
    if (!woken) {
        bucket.remove(&waiter);
    }

    bucket.mutex.unlock(services);

    outcome catch |err| {
        if (!woken) return err;

        // Reporting cancellation here would lose a wake that no other waiter received.
        services.recancel();
    };
}

/// Parks the active fiber until a wake on `ptr`, the timeout, or cancellation.
/// The value is checked under the bucket mutex, which a waker takes after changing
/// it, so either the check sees the change or the waker sees the waiter.
fn parkFutex(
    self: *Evented,
    ptr: *const u32,
    expected: u32,
    timeout: Io.Timeout,
    cancelable: bool,
) Io.Cancelable!void {
    const fiber = self.active().?;
    const services = self.blocking.io();
    const bucket = futexes.bucket(ptr);

    var waiter: FutexTable.Waiter = .{
        .sleeper = .{ .fiber = .{ .backend = self, .fiber = fiber } },
        .address = ptr,
    };

    if (cancelable) {
        try checkCancel(&self.blocking);
    }

    bucket.mutex.lockUncancelable(services);

    if (@atomicLoad(u32, ptr, .acquire) != expected) {
        bucket.mutex.unlock(services);
        return;
    }

    bucket.append(&waiter);
    self.mutex.lock();

    // A cancellation from another thread since the check above must not be slept through.
    const canceled = cancelable and fiber.cancel_requested and fiber.protection == .unblocked;
    if (!canceled) {
        Scheduler.beginPark(self, fiber, .futex, timeout, cancelable);
    }

    self.mutex.unlock();
    bucket.mutex.unlock(services);

    if (!canceled) {
        self.switchToScheduler();
        self.mutex.lock();
        Scheduler.endPark(self, fiber);
        self.mutex.unlock();
    }

    // Taking the mutex also waits for the waker to finish with this backend.
    bucket.mutex.lockUncancelable(services);

    const woken = !waiter.linked;
    if (!woken) {
        bucket.remove(&waiter);
    }

    bucket.mutex.unlock(services);

    // Reporting cancellation here would lose a wake that no other waiter received.
    if (cancelable and !woken) {
        try checkCancel(&self.blocking);
    }
}

/// Wakes the longest waiting fibers and threads, then passes the remaining quota
/// to the threaded implementation, for threads that wait without this runtime.
fn futexWake(userdata: ?*anyopaque, ptr: *const u32, max_waiters: u32) void {
    const self = from(userdata);
    const services = self.blocking.io();
    const bucket = futexes.bucket(ptr);
    var remaining = max_waiters;
    bucket.mutex.lockUncancelable(services);

    var candidate = bucket.head;
    while (candidate) |waiter| {
        if (remaining == 0) break;

        candidate = waiter.next;
        if (waiter.address != ptr) continue;

        switch (waiter.sleeper) {
            .thread => |*word| {
                bucket.remove(waiter);
                @atomicStore(u32, word, 1, .release);
                services.vtable.futexWake(services.userdata, word, 1);
            },
            .fiber => |parked| {
                const peer = parked.backend;
                peer.mutex.lock();

                // A fiber already resumed by its deadline or cancellation must not use up a wake.
                const asleep = parked.fiber.parked;
                if (asleep) {
                    bucket.remove(waiter);
                    peer.enqueue(parked.fiber);
                }

                peer.mutex.unlock();
                if (!asleep) continue;

                peer.notify();
            },
        }

        remaining -= 1;
    }

    bucket.mutex.unlock(services);

    if (remaining != 0) {
        self.blocking.io().vtable.futexWake(userdata, ptr, remaining);
    }
}

/// Suspends the current fiber until the timeout expires or cancellation arrives.
fn sleep(userdata: ?*anyopaque, timeout: Io.Timeout) Io.Cancelable!void {
    const self = from(userdata);
    if (self.active() == null) return self.blocking.io().vtable.sleep(userdata, timeout);

    try self.park(.timer, timeout, true);
}

/// Establishes a stream TCP connection, suspending the owner-thread fiber while
/// connect is pending and honoring the optional timeout/cancellation.
fn netConnectIp(
    userdata: ?*anyopaque,
    address: *const Io.net.IpAddress,
    options: Io.net.IpAddress.ConnectOptions,
) Io.net.IpAddress.ConnectError!Io.net.Socket {
    const self = from(userdata);
    if (self.active() == null) {
        var future = self.io().concurrent(
            netConnectIp,
            .{ userdata, address, options },
        ) catch return error.SystemResources;

        return future.await(self.io());
    }

    self.yieldReady();
    try checkCancel(userdata);
    if (options.mode != .stream) return error.SocketModeUnsupported;
    if (builtin.os.tag == .windows) return Windows.connect(self, address, options);

    return Posix.connect(self, address, options);
}

/// Creates a listening IP socket through threaded services, then enables
/// nonblocking mode so the reactor can drive accepts.
fn netListenIp(
    userdata: ?*anyopaque,
    address: *const Io.net.IpAddress,
    options: Io.net.IpAddress.ListenOptions,
) Io.net.IpAddress.ListenError!Io.net.Socket {
    const self = from(userdata);
    if (builtin.os.tag == .windows) return Windows.listen(self, address, options);

    return Posix.listen(self, address, options);
}

/// Accepts one connection, parking on read readiness when the listener is empty.
/// The returned socket is nonblocking and close-on-exec.
fn netAccept(
    userdata: ?*anyopaque,
    fd: Io.net.Socket.Handle,
    options: Io.net.Server.AcceptOptions,
) Io.net.Server.AcceptError!Io.net.Socket {
    const self = from(userdata);
    if (self.active() == null) {
        var future = self.io().concurrent(
            netAccept,
            .{ userdata, fd, options },
        ) catch return error.SystemResources;

        return future.await(self.io());
    }

    if (builtin.os.tag == .windows) return Windows.accept(self, fd, options);

    return Posix.accept(self, fd, options);
}

/// Routes supported stream operations to evented handlers and delegates other
/// operations to threaded I/O; unsupported datagram requests return their API errors.
fn operate(userdata: ?*anyopaque, operation: Io.Operation) Io.Cancelable!Io.Operation.Result {
    const self = from(userdata);

    switch (operation) {
        .net_receive, .net_send => {
            std.log.err("datagram operations are not supported by the TCP reactor backend", .{});
            return Io.failingOperate(userdata, operation);
        },
        else => {},
    }

    if (self.active() == null) {
        switch (operation) {
            .net_read, .net_write => {
                var future = self.io().concurrent(operate, .{ userdata, operation }) catch {
                    std.log.err(
                        "cannot dispatch socket operation to reactor: concurrency unavailable",
                        .{},
                    );

                    return switch (operation) {
                        .net_read => .{ .net_read = error.SystemResources },
                        .net_write => .{ .net_write = error.SystemResources },
                        else => unreachable,
                    };
                };

                return future.await(self.io());
            },
            else => return self.blocking.io().operate(operation),
        }
    }

    switch (operation) {
        .net_read, .net_write => return self.operateSocket(
            operation,
            .none,
        ) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => unreachable,
        },
        else => {
            try checkCancel(userdata);
            return self.blocking.io().operate(operation);
        },
    }
}

/// Runs a socket read or write in the active fiber until it transfers data, fails,
/// or `deadline` passes. An operation that can complete at once ignores the deadline.
fn operateSocket(
    self: *Evented,
    operation: Io.Operation,
    deadline: Io.Timeout,
) (Io.Cancelable || Io.Timeout.Error)!Io.Operation.Result {
    const fiber = self.scheduler.current;

    // Let other fibers run, except between a request and its reply.
    if (!drainedRead(fiber, operation)) {
        if (fiber.socket_operations >= 2) {
            self.yieldReady();
        }

        fiber.socket_operations += 1;
    }

    try checkCancel(&self.blocking);

    return switch (operation) {
        .net_read => |read| .{ .net_read = readSocket(
            self,
            read,
            deadline,
        ) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => return error.Timeout,
            else => @as(Io.Operation.NetRead.Error, @errorCast(err)),
        } },
        .net_write => |write| .{ .net_write = writeSocket(
            self,
            write,
            deadline,
        ) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.Timeout => return error.Timeout,
            else => @as(Io.Operation.NetWrite.Error, @errorCast(err)),
        } },
        else => unreachable,
    };
}

/// Receives stream data and ancillary control bytes, retrying after read readiness.
fn drainedRead(fiber: *const Fiber, operation: Io.Operation) bool {
    if (builtin.os.tag == .windows or operation != .net_read) return false;

    return fiber.drained == operation.net_read.socket_handle;
}

fn readSocket(
    self: *Evented,
    operation: Io.Operation.NetRead,
    deadline: Io.Timeout,
) (Io.Cancelable || Io.Timeout.Error || Io.Operation.NetRead.Error)!Io.net.Stream.ReadResult {
    if (builtin.os.tag == .windows) return Windows.readSocket(self, operation, deadline);

    return Posix.readSocket(self, operation, deadline);
}

/// Sends stream headers, payload slices, and control data, parking on write readiness.
fn writeSocket(
    self: *Evented,
    operation: Io.Operation.NetWrite,
    deadline: Io.Timeout,
) (Io.Cancelable || Io.Timeout.Error || Io.Operation.NetWrite.Error)!usize {
    if (builtin.os.tag == .windows) return Windows.writeSocket(self, operation, deadline);

    return Posix.writeSocket(self, operation, deadline);
}

fn netClose(userdata: ?*anyopaque, sockets: []const Io.net.Socket) void {
    if (builtin.os.tag != .windows) {
        userdataFromThreaded(userdata).io().vtable.netClose(userdata, sockets);
        return;
    }

    const self = from(userdata);
    if (self.active() == null) {
        var future = self.io().concurrent(netClose, .{ userdata, sockets }) catch {
            std.log.err("cannot dispatch socket close to reactor: concurrency unavailable", .{});
            @panic("socket close dispatch failed");
        };

        future.await(self.io());

        return;
    }

    for (sockets) |socket| {
        self.closeWindowsSocket(socket.handle);
    }
}

pub fn closeWindowsSocket(self: *Evented, handle: Io.net.Socket.Handle) void {
    self.mutex.lock();
    defer self.mutex.unlock();

    self.reactor.forgetSocket(handle);
    winsock.close(winsock.fromHandle(handle));
}

pub fn parkScheduler(
    self: *Evented,
    wait: Wait,
    timeout: Io.Timeout,
    cancelable: bool,
) Io.Cancelable!void {
    return self.park(wait, timeout, cancelable);
}

pub fn parkSchedulerSocket(self: *Evented, key: Reactor.Key, timeout: Io.Timeout) anyerror!void {
    return Scheduler.park(
        self,
        Wait{ .socket = key },
        timeout,
        true,
        true,
    );
}

pub fn yieldReadyScheduler(self: *Evented) void {
    self.yieldReady();
}

pub fn checkCancelScheduler(self: *Evented) Io.Cancelable!void {
    return checkCancel(&self.blocking);
}

fn userdataFromThreaded(userdata: ?*anyopaque) *Io.Threaded {
    return @ptrCast(@alignCast(userdata));
}
