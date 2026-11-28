/// Small `@trusted` wrappers around Phobos / libcurl / POSIX that the rest of
/// the SDK can call from `@safe` code. Each annotation is an unchecked
/// promise; keep this file as small as the C boundary. Review it like Rust
/// `unsafe`.
module camunda.safeio;

@safe:

import std.json;
import std.stdio : File;

/// `std.file.read` as bytes. The `void[]` it returns is freshly allocated
/// and untyped, so viewing it as `ubyte[]` aliases nothing else.
ubyte[] readBytes(string path) @trusted
{
    import std.file : read;
    return cast(ubyte[]) read(path);
}

/// `std.file.read` as (possibly invalid) UTF-8 text, without validating it.
string readRawText(string path) @trusted
{
    import std.file : read;
    return cast(string) read(path);
}

/// Write `bytes` to `path`, replacing any existing file.
void writeBytes(string path, const(ubyte)[] bytes) @trusted
{
    import std.file : write;
    write(path, bytes);
}

/// Write `text` to `path`, replacing any existing file.
void writeText(string path, string text) @trusted
{
    import std.file : write;
    write(path, text);
}

/// `std.file.exists`.
bool pathExists(string path) @trusted
{
    import std.file : exists;
    return exists(path);
}

/// `std.file.mkdirRecurse`.
void makeDirRecurse(string path) @trusted
{
    import std.file : mkdirRecurse;
    mkdirRecurse(path);
}

/// `std.file.rename`.
void renamePath(string from, string to) @trusted
{
    import std.file : rename;
    rename(from, to);
}

/// `std.file.remove`; ignore missing files.
void removePath(string path) @trusted
{
    import std.file : exists, remove;
    if (exists(path)) remove(path);
}

/// `std.stdio.stderr`.
@property ref File stdErr() @trusted
{
    import std.stdio : stderr;
    return stderr;
}

/// `environment.get`. Phobos marks the process environment `@system`.
string envGet(string key) @trusted
{
    import std.process : environment;
    return environment.get(key, null);
}

/// `thisProcessID` as a decimal string, for temp-file names.
string thisPidString() @trusted
{
    import std.conv : to;
    import std.process : thisProcessID;
    return thisProcessID.to!string;
}

/// Sleep for `ms` milliseconds. `Thread.sleep` is `@system`.
void sleepMs(long ms) @trusted
{
    import core.thread : Thread;
    import core.time : msecs;
    if (ms < 0) ms = 0;
    Thread.sleep(ms.msecs);
}

/// A byte buffer nothing else references, viewed as (possibly invalid) UTF-8.
string ownText(ubyte[] unique) @trusted pure nothrow
{
    return cast(string) unique;
}

/// `ownText` for a `char[]` buffer the caller uniquely owns.
string ownText(char[] unique) @trusted pure nothrow
{
    return cast(string) unique;
}

/// Uniform random in `[0, 1)`. `std.random.uniform01` is `@system` because
/// it touches thread-local RNG state.
double unitRandom() @trusted
{
    import std.random : uniform01;
    return uniform01();
}

/// Current wall-clock milliseconds since the Unix epoch.
long wallNowMs() @trusted
{
    import std.datetime.systime : Clock, unixTimeToStdTime;
    import core.time : hnsecs;
    auto st = Clock.currTime();
    return st.toUnixTime!long * 1000
        + (st.fracSecs.total!"msecs");
}

/// Current monotonic milliseconds (steady clock).
long monoNowMs() @trusted
{
    import core.time : MonoTime;
    return MonoTime.currTime.ticks / (MonoTime.ticksPerSecond / 1000);
}

/// Process-wide singleton: the first caller on any thread creates it, and
/// every thread gets that same object.
/// `@trusted`: the slot is `shared` and confined to this function; it is
/// published once with release semantics under the process-wide
/// `synchronized` section, so concurrent first callers construct and see
/// exactly one object. `T` is required to be safe to share by its callers
/// (an immutable clock, an internally locked engine).
T liveSingleton(T)() @trusted
    if (is(T == class))
{
    import core.atomic : atomicLoad, atomicStore, MemoryOrder;
    static shared T slot;
    T v = cast(T) atomicLoad!(MemoryOrder.acq)(slot);
    if (v is null)
        synchronized
        {
            v = cast(T) atomicLoad!(MemoryOrder.acq)(slot);
            if (v is null)
            {
                v = new T;
                atomicStore!(MemoryOrder.rel)(slot, cast(shared) v);
            }
        }
    return v;
}

@safe unittest // liveSingleton publishes one object to concurrent first callers
{
    static final class Probe { }
    static void grab(Chan!size_t out_)
    {
        out_.put(liveSingleton!Probe.toHash);
    }
    auto ch = Chan!size_t.make;
    JoinHandle[] hs;
    foreach (_; 0 .. 16) hs ~= spawn(&grab, ch);
    foreach (ref h; hs) h.join();
    size_t first;
    foreach (i; 0 .. 16)
    {
        size_t v;
        ch.take(v);
        if (i == 0) first = v;
        assert(v == first);
    }
}

// ---- Threads and shared state ----------------------------------------------
//
// The "E profile" (as in nano-coder-d): threads start only through `spawn`,
// which takes a plain `function` (no hidden closure context) and sendable
// arguments; threads talk through `Chan`s of sendable values or `Locked`
// state. check-safe.sh bans `new Thread` and `__gshared` outside this module,
// so data shared between threads is visible in the types.

import core.sync.condition : Condition;
import core.thread : Thread;
import std.meta : allSatisfy, staticMap;
import std.traits : hasUnsharedAliasing, Unqual;

/// A value shared between threads that is only reachable under its lock.
/// Declare it `shared` (`shared Locked!T x = new shared Locked!T;`): the
/// compiler then rejects any access that bypasses `get`/`update`/`await`.
/// `T` may not hold unshared mutable references, so neither a copy out of
/// `get` nor anything `update` stores can alias the locked value from
/// another thread.
final class Locked(T) if (!hasUnsharedAliasing!T)
{
    import core.sync.mutex : Mutex;
    private T value;
    private Mutex mutex;
    private Condition changed;

    /// `@trusted`: casts away `shared` only on a freshly built object.
    this(T v = T.init) shared @trusted
    {
        auto self = cast() this;
        self.value = v;
        self.mutex = new Mutex;
        self.changed = new Condition(self.mutex);
    }

    /// A copy of the value.
    /// `@trusted`: the unshared view of `value` is used only under the lock.
    T get() shared @trusted
    {
        auto self = cast() this;
        self.mutex.lock();
        scope (exit) self.mutex.unlock();
        return self.value;
    }

    /// Run `f` on the value under the lock, and wake `await`ers. `f` is
    /// `scope`: it can't keep the reference.
    /// `@trusted`: as for `get`; the `ref` can't outlive `f` (DIP1000).
    R update(R = void)(scope R delegate(ref T) @safe f) shared @trusted
    {
        auto self = cast() this;
        self.mutex.lock();
        scope (exit) self.mutex.unlock();
        scope (exit) self.changed.notifyAll();
        return f(self.value);
    }

    /// Block until `ready(value)` holds (or `timeoutMs` passes, when it is
    /// positive), then run `f` under the same lock.
    /// `@trusted`: as for `update`.
    R await(R = void)(scope bool delegate(ref const T) @safe ready, scope R delegate(ref T) @safe f,
        long timeoutMs = 0) shared @trusted
    {
        import core.time : MonoTime, msecs;
        auto self = cast() this;
        self.mutex.lock();
        scope (exit) self.mutex.unlock();
        const deadline = MonoTime.currTime + timeoutMs.msecs;
        while (!ready(self.value))
        {
            if (timeoutMs <= 0) self.changed.wait();
            else
            {
                const left = deadline - MonoTime.currTime;
                if (left <= 0.msecs) break;
                self.changed.wait(left);
            }
        }
        scope (exit) self.changed.notifyAll();
        return f(self.value);
    }
}

@safe unittest
{
    static struct S { int n; string s; }
    shared Locked!S l = new shared Locked!S(S(1, "a"));
    l.update((ref S v) { v.n++; });
    assert(l.get == S(2, "a"));
    static assert(!__traits(compiles, new shared Locked!(int[])));
    // A bounded await returns once the timeout passes, even if not ready.
    l.await((ref const S v) => v.n == 99, (ref S v) {}, 20);
}

/// A reference to an object of a class whose every method is internally
/// synchronized (Rust's `Sync`), so it may be used from several threads at
/// once. The compiler can't check that promise; each `assumeThreadSafe`
/// call site is the reviewed claim, and must say why it holds.
struct ThreadSafe(T) if (is(T == class))
{
    private shared T payload;

    /// Claim that every method of `value` may be called from any thread
    /// concurrently.
    /// `@trusted`: the claim is the caller's; the cast only records it.
    static ThreadSafe assumeThreadSafe(T value) @trusted
    {
        import core.atomic : atomicStore;
        ThreadSafe r;
        atomicStore(r.payload, cast(shared) value);
        return r;
    }

    /// The object, for this thread to call.
    /// `@trusted`: sound by the `assumeThreadSafe` claim.
    T get() const @trusted
    {
        import core.atomic : atomicLoad;
        return cast(T) atomicLoad(payload);
    }
}

/// Whether a value of type `T` may be handed to another thread: it holds no
/// unshared mutable references (immutable, `shared` or plain data, function
/// pointers), or it is a `ThreadSafe` reference. Delegates are not sendable:
/// their context can reach anything.
enum bool isSendable(T) = !hasUnsharedAliasing!T || is(T : ThreadSafe!U, U);

/// A started thread; `join` waits for it and rethrows what killed it.
struct JoinHandle
{
    private Thread thread;

    /// Wait for the thread to finish. With `rethrow` (the default) it
    /// rethrows what killed it; without, that is dropped (for a thread
    /// whose abnormal exit was already reported another way).
    /// `@trusted`: `Thread.join` is unattributed; it only waits.
    void join(bool rethrow = true) @trusted
    {
        if (thread is null) return;
        // Deregister even when the join rethrows, or a caught failure
        // would leave its entry in the exit registry for good.
        scope (exit) endedDaemons(thread, ExitEvent.joined);
        thread.join(rethrow);
    }

    /// Stop waiting for the thread: it no longer keeps the process alive
    /// at exit. Call it instead of `join`, at most once. Once the thread
    /// has returned, the next `spawn` or `spawnDaemon` joins it, so its
    /// native resources are released without anyone waiting for it.
    void detach()
    {
        if (thread !is null)
        {
            markDaemon(this);
            endedDaemons(thread, ExitEvent.detached);
        }
        thread = null;
    }

    /// Whether the thread is still running (false once it has returned).
    /// `@trusted`: `Thread.isRunning` is unattributed; it only reads state.
    bool running() const @trusted
    {
        return thread !is null && (cast() thread).isRunning;
    }
}

private final class SpawnBox(Args...) { staticMap!(Unqual, Args) args; }

/// Run `fn(args)` on a new thread. `fn` is a plain function, so it can only
/// reach what it is given (and `shared` or thread-local globals), and every
/// argument must be sendable.
JoinHandle spawn(Args...)(void function(Args) @safe fn, auto ref Args args)
    if (allSatisfy!(isSendable, Args))
{
    endedDaemons(null);
    return startSpawned(fn, false, args);
}

/// `@trusted`: the arguments (checked sendable by `spawn`) are moved into a
/// box only the new thread can reach; `shared` is stripped for the move and
/// restored for the call. `fn` is a context-free function.
/// A `daemon` thread retires itself when `fn` ends (see `reapDaemons`).
private JoinHandle startSpawned(Args...)(void function(Args) @safe fn, bool daemon, ref Args args) @trusted
{
    import core.lifetime : move;
    auto box = new SpawnBox!Args;
    static foreach (i; 0 .. Args.length)
        box.args[i] = move(*cast(Unqual!(Args[i])*) &args[i]);
    auto t = new Thread({
        // Every spawned thread passes the exit fence, whether it is a
        // daemon, detached later, or joined by its owner: once shutdown
        // has begun (`fenceDaemonExits`), a thread that would end parks
        // instead. A claimed exit is released only once the thread is
        // registered where `fenceDaemonExits` (or its owner) joins it.
        scope (exit)
        {
            if (!daemonExits.claim()) daemonExits.park();
            endedDaemons(Thread.getThis, daemon ? ExitEvent.daemonEnded : ExitEvent.ended);
            daemonExits.release();
        }
        mixin("fn(" ~ callArgs!(Args.length) ~ ");");
    });
    JoinHandle h;
    h.thread = t.start();
    return h;
}

/// `spawn` for a background thread the program does not wait for at exit
/// (an I/O thread that idles until it is needed).
///
/// Nobody joins such a thread, but a thread that is never joined keeps its
/// stack and runtime bookkeeping after it ends (about 8 KB of RSS each). A
/// daemon that ends therefore queues itself, and the next `spawnDaemon`
/// joins every one queued, so starting daemons again and again (an idle
/// I/O thread exiting and restarting) does not grow memory
/// (camunda/orchestration-cluster-api-dlang#61).
///
/// Returns nothing: the thread is joined only by that reaping, so no caller
/// can join it a second time (or concurrently), which would be undefined.
void spawnDaemon(Args...)(void function(Args) @safe fn, auto ref Args args)
    if (allSatisfy!(isSendable, Args))
{
    endedDaemons(null);
    auto h = startSpawned(fn, true, args);
    markDaemon(h);
}

/// Coordinates daemon threads that end with program shutdown: a daemon
/// thread that exits while druntime tears down its thread list crashes the
/// process at exit. A daemon `claim`s its exit before it commits to ending;
/// `close` refuses every later claim, waits for the claimed ones to finish,
/// and only then returns. A refused daemon `park`s until the process ends.
final class ExitFence
{
    private static struct State { bool closed; int exiting; }
    private shared Locked!State state;
    private static bool claimed; // thread-local: this thread holds a claim

    this() { state = new shared Locked!State; }

    /// Ask to end the calling thread: false once `close` has begun.
    bool claim()
    {
        if (claimed) return true;
        claimed = state.update((ref State s) {
            if (s.closed) return false;
            s.exiting++;
            return true;
        });
        return claimed;
    }

    /// Give back a claim (the thread keeps running after all), or mark the
    /// claimed exit complete. No-op without a claim.
    void release()
    {
        if (!claimed) return;
        claimed = false;
        state.update((ref State s) { s.exiting--; });
    }

    /// Refuse new claims and wait until every claimed exit is released.
    void close()
    {
        state.update((ref State s) { s.closed = true; });
        state.await((ref const State s) => s.exiting == 0, (ref State s) {});
    }

    /// Block the calling thread for good (it was refused an exit).
    void park()
    {
        state.await((ref const State s) => false, (ref State s) {});
    }
}

/// The process-wide fence for `spawnDaemon` threads; a daemon's claim is
/// released once it is queued for joining, so `fenceDaemonExits` can join it.
package(camunda) ExitFence daemonExits() { return liveSingleton!ExitFence; }

/// At shutdown: stop daemons from ending, and join every one that already
/// claimed its exit, so no daemon thread is still exiting once this returns.
shared static ~this() { fenceDaemonExits(); }

/// See the module destructor above.
void fenceDaemonExits()
{
    daemonExits.close();
    // Every claimed exit is now registered: join the queued threads, then
    // wait for joins a concurrent reaper took off the queue before us.
    endedDaemons(null);
    import core.atomic : atomicLoad;
    while (atomicLoad(joiningDaemons) != 0) sleepMs(1);
}

@safe unittest
{
    import core.atomic : atomicLoad, atomicStore;
    static shared bool holding, exited, refused;
    // `ExitFence` is internally synchronized; its claim flag is thread-local.
    auto fence = ThreadSafe!ExitFence.assumeThreadSafe(new ExitFence);
    // A thread that has claimed its exit and is still on its way out.
    static void leaving(ThreadSafe!ExitFence f) @safe
    {
        assert(f.get.claim());
        atomicStore(holding, true);
        sleepMs(50);
        atomicStore(exited, true);
        f.get.release();
    }
    auto h = spawn(&leaving, fence);
    scope (exit) h.join();
    foreach (_; 0 .. 5_000)
        if (atomicLoad(holding)) break;
        else sleepMs(1);
    assert(atomicLoad(holding));
    fence.get.close();
    // `close` returned only after the claimed exit completed.
    assert(atomicLoad(exited));
    // A thread asking to exit after `close` is refused (and would park).
    static void late(ThreadSafe!ExitFence f) @safe { atomicStore(refused, !f.get.claim()); }
    spawn(&late, fence).join();
    assert(atomicLoad(refused));
}

/// Ended daemons joined so far (for tests).
private shared size_t reapedDaemons;

/// Threads taken off `ended` by a reaper and not yet joined; shutdown
/// waits for these as well as for the queue.
private shared size_t joiningDaemons;

/// What `endedDaemons` records about a thread.
private enum ExitEvent
{
    reap,        // join every queued thread (`self` is null)
    daemonEnded, // a `spawnDaemon` thread returned from its function
    ended,       // a `spawn` thread returned from its function
    detached,    // the owner of a `spawn` thread stopped waiting for it
    joined,      // the owner of a `spawn` thread joined it
    query,       // (tests) whether `self` is an owned thread that ended
}

/// Threads whose function has returned and that nobody else joins.
private __gshared Thread[] ended;

/// Detached threads whose function is still running.
private __gshared bool[Thread] detached;

/// Owned (`spawn`) threads whose function has returned, not yet joined or
/// detached by their owner.
private __gshared bool[Thread] exitedOwned;

/// Registers thread exits and joins ended threads. A thread reaches
/// `ended` exactly once, from its own exit hook (daemon or already
/// detached) or from `detach` (already returned), so it is joined exactly
/// once. Each queued thread has already returned from its function, so
/// the join waits only for its exit.
/// `@trusted`: the lists are only touched inside this function's one
/// `synchronized` section; `Thread.join` is unattributed and only waits
/// (`false`: what killed the thread was reported where it ran).
private bool endedDaemons(Thread self, ExitEvent ev = ExitEvent.reap) @trusted nothrow
{
    import core.atomic : atomicOp;
    Thread[] reap;
    bool found;
    // The one `synchronized` statement for every list: D gives each
    // argumentless `synchronized` its own mutex.
    try synchronized
    {
        final switch (ev)
        {
        case ExitEvent.reap:
            reap = ended;
            ended = null;
            // Counted under the lock, so shutdown never sees the queue
            // empty while a join is still to come.
            joiningDaemons.atomicOp!"+="(reap.length);
            break;
        case ExitEvent.daemonEnded:
            ended ~= self;
            break;
        case ExitEvent.ended:
            if (self in detached) { detached.remove(self); ended ~= self; }
            else exitedOwned[self] = true;
            break;
        case ExitEvent.detached:
            if (self in exitedOwned) { exitedOwned.remove(self); ended ~= self; }
            else detached[self] = true;
            break;
        case ExitEvent.joined:
            exitedOwned.remove(self);
            break;
        case ExitEvent.query:
            found = (self in exitedOwned) !is null;
            break;
        }
    }
    catch (Exception) {}
    foreach (t; reap)
    {
        try t.join(false);
        catch (Exception) {}
        reapedDaemons.atomicOp!"+="(1);
        joiningDaemons.atomicOp!"-="(1);
    }
    return found;
}

/// `@trusted`: `Thread.isDaemon` is unattributed; it only sets a flag the
/// runtime reads at exit.
private void markDaemon(ref JoinHandle h) @trusted
{
    h.thread.isDaemon = true;
}


/// A value handed to exactly one other thread: the sender built it, keeps
/// no reference to it, and the receiver `take`s it once. Use it for parsed
/// data (a `JSONValue` tree) that would otherwise have to be serialized to
/// cross a `Chan`.
struct Isolated(T)
{
    private shared T payload;

    /// The value, for the receiving thread.
    /// `@trusted`: sound by the `assumeIsolated` claim: no other thread
    /// holds a reference to it.
    T take() @trusted
    {
        return *cast(T*) &payload;
    }
}

/// Claim that nothing but the returned `Isolated` references `value` (its
/// whole graph), so the receiving thread may own it.
/// `@trusted`: the claim is the caller's; the cast only records it.
Isolated!T assumeIsolated(T)(T value) @trusted
{
    return Isolated!T(cast(shared) value);
}

private template callArgs(size_t n)
{
    import std.conv : to;
    enum callArgs = () {
        string r;
        foreach (i; 0 .. n) r ~= (i ? ", " : "") ~ "cast(Args[" ~ i.to!string ~ "]) move(box.args[" ~ i.to!string ~ "])";
        return r;
    }();
}

/// A handle to a `Channel`: copyable and sendable, so each thread holds its
/// own. `Chan!T.make` creates one.
struct Chan(T)
{
    import core.atomic : atomicLoad;
    private shared Channel!T impl;

    /// A new, open channel.
    static Chan make() { return Chan(new shared Channel!T); }
    /// See `Channel`.
    void put(T v) { atomicLoad(impl).put(v); }
    /// ditto
    void close() { atomicLoad(impl).close(); }
    /// ditto
    bool take(out T v) { return atomicLoad(impl).take(v); }
    /// ditto
    bool tryTake(out T v) { return atomicLoad(impl).tryTake(v); }
    /// ditto
    bool takeFor(out T v, long ms) { return atomicLoad(impl).takeFor(v, ms); }
}

/// A blocking FIFO of sendable values between threads, closable. Use it
/// through `Chan`.
final class Channel(T) if (!hasUnsharedAliasing!T)
{
    import core.sync.mutex : Mutex;
    private Mutex lock;
    private Condition ready;
    private T[] items;
    private size_t head;
    private bool closed;

    /// `@trusted`: initialises the fresh object's own lock.
    this() shared @trusted
    {
        auto self = cast() this;
        self.lock = new Mutex;
        self.ready = new Condition(self.lock);
    }

    /// Append `v`; wakes one taker.
    /// `@trusted`: the unshared view is used only while holding `lock`.
    void put(T v) shared @trusted
    {
        auto self = cast() this;
        self.lock.lock();
        scope (exit) self.lock.unlock();
        self.items ~= v;
        self.ready.notify();
    }

    /// No more values: takers drain what is left, then get false.
    /// `@trusted`: as for `put`.
    void close() shared @trusted
    {
        auto self = cast() this;
        self.lock.lock();
        scope (exit) self.lock.unlock();
        self.closed = true;
        self.ready.notifyAll();
    }

    /// Wait for the next value; false once closed and empty.
    bool take(out T v) shared { return takeImpl(v, true); }

    /// The next value if one is queued now (never waits); false otherwise.
    bool tryTake(out T v) shared { return takeImpl(v, false); }

    /// Wait up to `ms` milliseconds for the next value; false on timeout
    /// or once closed and empty.
    bool takeFor(out T v, long ms) shared { return takeImpl(v, true, ms); }

    /// `@trusted`: as for `put`.
    private bool takeImpl(out T v, bool wait, long ms = -1) shared @trusted
    {
        import core.time : MonoTime, msecs;
        const deadline = ms >= 0 ? MonoTime.currTime + ms.msecs : MonoTime.max;
        auto self = cast() this;
        self.lock.lock();
        scope (exit) self.lock.unlock();
        while (wait && self.head == self.items.length && !self.closed)
        {
            if (ms < 0) self.ready.wait();
            else
            {
                const left = deadline - MonoTime.currTime;
                if (left <= left.zero) break;
                self.ready.wait(left);
            }
        }
        if (self.head == self.items.length) return false;
        v = self.items[self.head];
        self.items[self.head] = T.init;
        self.head++;
        if (self.head == self.items.length)
        {
            self.items.length = 0;
            self.items.assumeSafeAppend();
            self.head = 0;
        }
        return true;
    }
}

@safe unittest // spawn + Chan carry values between threads
{
    static void worker(Chan!int input, Chan!int output)
    {
        int v;
        while (input.take(v)) output.put(v * 2);
        output.close();
    }
    auto input = Chan!int.make;
    auto output = Chan!int.make;
    auto h = spawn(&worker, input, output);
    foreach (i; 1 .. 4) input.put(i);
    input.close();
    int v, sum;
    while (output.take(v)) sum += v;
    h.join();
    assert(sum == 12);
    static assert(isSendable!string && isSendable!(Chan!int) && isSendable!(ThreadSafe!Object));
    static assert(!isSendable!(int[]) && !isSendable!(void delegate()) && !isSendable!Object);
    static void bad(int[] a) {}
    static assert(!__traits(compiles, spawn(&bad, [1])));
}

/// A mutex for a class that synchronizes its own methods (see
/// `ThreadSafe`): `run` executes `f` while holding it. Not reentrant across
/// objects: never call out to another `Lock` holder's methods from `f` in a
/// cycle.
final class Lock
{
    import core.sync.mutex : Mutex;
    private Mutex mutex;

    /// `@trusted`: builds the object's own mutex.
    this() @trusted { mutex = new Mutex; }

    /// Run `f` under the lock. Usable from `const` methods: locking changes
    /// no observable state of the owner.
    /// `@trusted`: `Mutex` methods are unattributed; the cast only drops
    /// `const` from the mutex, which is locked and unlocked, never replaced.
    R run(R)(scope R delegate() @safe f) const @trusted
    {
        auto m = cast() mutex;
        m.lock();
        scope (exit) m.unlock();
        return f();
    }
}

@safe unittest // Lock serializes increments from several threads
{
    static final class Counter
    {
        Lock lock;
        long n;
        this() { lock = new Lock; }
        void bump() { lock.run({ n++; }); }
    }
    static void hammer(ThreadSafe!Counter c)
    {
        foreach (_; 0 .. 10_000) c.get.bump();
    }
    // Counter synchronizes every access to `n` through `lock`.
    auto c = ThreadSafe!Counter.assumeThreadSafe(new Counter);
    JoinHandle[4] hs;
    foreach (ref h; hs) h = spawn(&hammer, c);
    foreach (ref h; hs) h.join();
    assert(c.get.lock.run(() => c.get.n) == 40_000);
}

@safe unittest // takeFor times out on an empty channel and returns a queued value
{
    auto c = Chan!int.make;
    int v;
    assert(!c.takeFor(v, 5));
    c.put(7);
    assert(c.takeFor(v, 5) && v == 7);
}

version (linux) @safe unittest // daemons that start and end again and again keep RSS flat (#61)
{
    import std.algorithm.searching : startsWith;
    import std.array : split;
    import std.conv : to;
    import std.file : readText;
    import std.string : lineSplitter, strip;
    static long rssKb()
    {
        foreach (l; readText("/proc/self/status").lineSplitter)
            if (l.startsWith("VmRSS:")) return l["VmRSS:".length .. $].strip.split[0].to!long;
        return 0;
    }
    // An idle I/O thread exits and the next request starts a new one; an
    // unjoined ended thread kept ~8 KB, so 3,000 restarts grew RSS ~25 MB.
    static void once(Chan!int done) { done.put(1); }
    void churn(int n)
    {
        auto done = Chan!int.make;
        int v;
        foreach (_; 0 .. n)
        {
            spawnDaemon(&once, done);
            done.take(v);
        }
    }
    churn(300); // warm up thread caches and the GC pool
    const before = rssKb();
    churn(3_000);
    const grown = rssKb() - before;
    assert(grown < 8_000, "RSS grew " ~ grown.to!string ~ " KB over 3,000 daemon restarts");
}

@safe unittest // a detached thread is joined once it has returned
{
    import core.atomic : atomicLoad;
    static void once(Chan!int go) { int v; go.take(v); }
    auto go = Chan!int.make;
    auto h = spawn(&once, go);
    h.detach();
    assert(!h.running);
    go.put(1);
    const before = atomicLoad(reapedDaemons);
    foreach (_; 0 .. 500)
    {
        endedDaemons(null);
        if (atomicLoad(reapedDaemons) > before) break;
        sleepMs(2);
    }
    assert(atomicLoad(reapedDaemons) > before, "detached thread never joined");
}

@safe unittest // daemons ending while many threads spawn and reap them are each joined once
{
    import core.atomic : atomicLoad;
    import core.thread : Thread;
    import core.time : msecs;
    static void once(Chan!int done) { done.put(1); }
    static void churn(Chan!int done)
    {
        foreach (_; 0 .. 200) spawnDaemon(&once, done);
    }
    const before = atomicLoad(reapedDaemons);
    auto done = Chan!int.make;
    JoinHandle[8] hs;
    foreach (ref h; hs) h = spawn(&churn, done);
    foreach (ref h; hs) h.join();
    int v;
    foreach (_; 0 .. 1_600) done.take(v);
    // Each daemon queues itself just after `done.put`; drain the queue.
    foreach (_; 0 .. 500)
    {
        endedDaemons(null);
        if (atomicLoad(reapedDaemons) - before >= 1_600) break;
        Thread.sleep(10.msecs);
    }
    assert(atomicLoad(reapedDaemons) - before >= 1_600);
}

@safe unittest // a thread detached after it returned is queued by `detach` and joined once
{
    import core.atomic : atomicLoad;
    static void quick(int) {}
    auto h = spawn(&quick, 0);
    // Wait until its exit hook has registered it as an owned, ended thread.
    auto t = h.thread;
    foreach (_; 0 .. 5_000)
        if (endedDaemons(t, ExitEvent.query)) break;
        else sleepMs(1);
    assert(endedDaemons(t, ExitEvent.query),
        "exit hook never registered the thread");
    h.detach();
    const before = atomicLoad(reapedDaemons);
    endedDaemons(null);
    assert(atomicLoad(reapedDaemons) > before, "thread detached after return never joined");
    assert(atomicLoad(joiningDaemons) == 0, "reaper left a join counted as in progress");
}

@safe unittest // a join that rethrows still removes the thread from the exit registry
{
    static void boom(int) { throw new Exception("boom"); }
    auto h = spawn(&boom, 0);
    auto t = h.thread;
    foreach (_; 0 .. 5_000)
        if (endedDaemons(t, ExitEvent.query)) break;
        else sleepMs(1);
    assert(endedDaemons(t, ExitEvent.query),
        "exit hook never registered the thread");
    bool threw;
    try h.join();
    catch (Exception) threw = true;
    assert(threw, "join must still rethrow");
    assert(!endedDaemons(t, ExitEvent.query), "failed join leaked its registry entry");
}
