// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// How one run of `ifconfig awdl0 up|down` ended.
public enum AWDLCommandResult: Equatable {
    case ok
    /// It failed and it's over (it didn't start, exited with an error, or was killed and reaped): awdl0 is
    /// whatever it is now.
    case failed(String)
    /// It didn't finish and couldn't be reaped: it may still change awdl0. Its `lateExit` is called when
    /// it ends.
    case unsure(String)

    public var problem: String? {
        switch self {
        case .ok: return nil
        case .failed(let why), .unsure(let why): return why
        }
    }
}

/// Runs a program and waits for it, for the helper's `ifconfig` (kept here, with the path passed in, so
/// it can be checked without root: `awdlkit-selftest`).
public enum AWDLCommand {
    /// Runs `words` (an absolute path, then its arguments) with no input or output, no other file the
    /// helper has open, and every signal at its default (the helper itself ignores SIGTERM). Past `limit` it gets SIGTERM, then SIGKILL,
    /// `killAfter` apart. This reaps its own child (no `Process`), so until it has, the pid is still that
    /// child's: a signal never reaches a process the system reused it for. A child still there after the
    /// SIGKILL is `.unsure`: it's reaped later, without a thread waiting on it, and `lateExit` is called
    /// (on another queue) once it has ended.
    public static func run(_ words: [String], limit: TimeInterval, killAfter: TimeInterval,
                           lateExit: (() -> Void)? = nil) -> AWDLCommandResult {
        let name = (words[0] as NSString).lastPathComponent
        let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, argv[0], &actions, &attributes, argv, environ)
        guard spawned == 0 else { return .failed("couldn't run \(name): \(String(cString: strerror(spawned)))") }
        var status = reap(pid, within: limit)
        if status == nil {
            kill(pid, SIGTERM)
            status = reap(pid, within: killAfter)
            if status == nil {
                kill(pid, SIGKILL)
                status = reap(pid, within: killAfter)
            }
            guard status != nil else {
                // Stuck (in the kernel, say): reaped whenever it ends, and never signalled again.
                Stragglers.shared.add(pid, lateExit)
                return .unsure("\(name) didn't finish within \(limit) s, and is still running")
            }
            return .failed("\(name) didn't finish within \(limit) s")
        }
        switch status! {
        case 0: return .ok
        case let s where s & 0x7f == 0: return .failed("\(name) exited with \((s >> 8) & 0xff)")
        case let s: return .failed("\(name) ended by signal \(s & 0x7f)")
        }
    }

    /// Children that outlived their run and haven't ended yet.
    public static var outstanding: Int { Stragglers.shared.count }

    /// Waits up to `limit` for those children to end (for the helper's quit). true when none is left.
    @discardableResult
    public static func waitOutstanding(within limit: TimeInterval) -> Bool {
        let deadline = DispatchTime.now() + limit
        while true {
            Stragglers.shared.reap()
            if Stragglers.shared.count == 0 { return true }
            if DispatchTime.now() >= deadline { return false }
            usleep(10_000)
        }
    }

    /// Waits up to `limit` (on the monotonic clock) for the child `pid` to exit and reaps it: its wait
    /// status, or nil while it's still running.
    private static func reap(_ pid: pid_t, within limit: TimeInterval) -> Int32? {
        let deadline = DispatchTime.now() + limit
        while true {
            var status: Int32 = 0
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { return status }
            if r == -1 && errno != EINTR { return 0x7f }  // not ours to wait for (can't happen): over, as if by a signal
            if DispatchTime.now() >= deadline { return nil }
            usleep(5_000)
        }
    }
}

/// Children still running after their SIGKILL. A timer looks for their exit twice a second, so no
/// thread sits blocked on one (the helper starts no new run while `AWDLHelperState.maxStuck` are left).
private final class Stragglers {
    static let shared = Stragglers()
    private let lock = NSLock()
    private var children: [(pid: pid_t, ended: (() -> Void)?)] = []
    private var timer: DispatchSourceTimer?

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return children.count
    }

    func add(_ pid: pid_t, _ ended: (() -> Void)?) {
        lock.lock()
        defer { lock.unlock() }
        children.append((pid, ended))
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: .global())
        t.schedule(deadline: .now() + 0.5, repeating: 0.5)
        t.setEventHandler { [weak self] in self?.reap() }
        timer = t
        t.resume()
    }

    /// Reaps those that have ended, then calls their `ended`.
    func reap() {
        lock.lock()
        var done: [() -> Void] = []
        children.removeAll { child in
            var status: Int32 = 0
            let r = waitpid(child.pid, &status, WNOHANG)
            guard r == child.pid || (r == -1 && errno != EINTR) else { return false }
            if let e = child.ended { done.append(e) }
            return true
        }
        if children.isEmpty {
            timer?.cancel()
            timer = nil
        }
        lock.unlock()
        done.forEach { $0() }
    }
}

/// Calls that have arrived and haven't been answered, counted from the XPC queues (thread-safe). The
/// safety switch only runs when none is waiting, so a call never waits behind more than one of its runs.
public final class AWDLCallsWaiting {
    private let lock = NSLock()
    private var count = 0

    public init() {}

    public func arrive() { lock.lock(); count += 1; lock.unlock() }
    public func answered() { lock.lock(); count -= 1; lock.unlock() }
    public var any: Bool {
        lock.lock()
        defer { lock.unlock() }
        return count > 0
    }
}

/// The helper's bookkeeping, apart from XPC and the system calls (passed in, so it can be checked without
/// root: `awdlkit-selftest`): which connections want AWDL off, runs of ifconfig that haven't ended, and
/// the safety switch that turns AWDL back on. Not thread-safe: the helper uses it on one queue only.
///
/// The safety switch is owed when a connection that wanted AWDL off goes away, when a connection asks
/// for "up", and when the helper is told to quit. It's carried out by `tick()`, which the helper calls
/// at once and then every second while it's owed. Each tick looks at awdl0 itself (not at how runs of
/// ifconfig ended): down → `ifconfig up`; up → done, unless a down is still running and may land yet.
public final class AWDLHelperState {
    /// One XPC connection.
    public final class Connection {
        public let pid: Int32
        /// It asked for "down" last (and that may have worked): it's owed the safety switch.
        public fileprivate(set) var wantsOff = false
        /// It's gone: calls still on their way are turned away without running anything.
        public fileprivate(set) var closed = false

        public init(pid: Int32) { self.pid = pid }
    }

    /// What one tick of the safety switch did.
    public enum Restore: Equatable {
        /// Nothing owed (any more): AWDL is up with no down still running, or a live connection wants it off.
        case notNeeded
        /// It ran `ifconfig up`, which worked (still owed while a down is running).
        case done
        /// Owed, but nothing to do yet: AWDL is up while a down is still running, or too many are stuck.
        case waiting
        /// `ifconfig up` failed; `gaveUp` after `restoreTries` failures.
        case failed(String, gaveUp: Bool)
    }

    /// How many failed runs of `ifconfig up` the safety switch allows before it gives up.
    public static let restoreTries = 3
    /// At most this many runs of ifconfig that haven't ended for a call to start another; the safety
    /// switch may start one more.
    public static let maxStuck = 2
    /// How long a call's ifconfig may run before it's stopped, then the gap between SIGTERM and SIGKILL.
    public static let ifconfigLimit: TimeInterval = 1.5
    public static let killAfter: TimeInterval = 0.15
    /// The safety switch's own limit: short, since a call may arrive and wait behind it. (Its last try
    /// gets `ifconfigLimit`: a call behind that one is answered "busy", up to 1.8 s after arriving.)
    public static let restoreLimit: TimeInterval = 0.5
    /// From the moment a call arrives, how long the helper may take to answer it: under the 2 s
    /// `AWDLHelperClient` waits. A call waits behind earlier calls (each done within their own budget,
    /// so before this one's) and at most one safety-switch run (the switch doesn't start while a call
    /// waits): `limit(waited:)` takes that off its own run.
    public static let callBudget: TimeInterval = 1.8

    /// The time limit for the ifconfig of a call that has already waited `waited` s for the queue, so its
    /// answer still comes within `callBudget`. nil when too little is left to run it at all.
    public static func limit(waited: TimeInterval) -> TimeInterval? {
        let left = min(ifconfigLimit, callBudget - waited - 2 * killAfter)
        return left >= 0.1 ? left : nil
    }

    private let run: (_ up: Bool, _ limit: TimeInterval) -> AWDLCommandResult
    private let isUp: () -> Bool
    /// Connections that have made a call (only those keep the helper running).
    private var live: [ObjectIdentifier: Connection] = [:]
    /// Runs of ifconfig that came back `.unsure` and haven't ended.
    public private(set) var stuckDowns = 0, stuckUps = 0
    /// The safety switch is owed: AWDL should go (or stay) up.
    public private(set) var owed = false
    /// Failed runs the switch that's owed may still have.
    public private(set) var restoreTriesLeft = 0

    public init(run: @escaping (_ up: Bool, _ limit: TimeInterval) -> AWDLCommandResult, isUp: @escaping () -> Bool) {
        self.run = run
        self.isUp = isUp
    }

    public var stuck: Int { stuckDowns + stuckUps }

    /// No connection is counted, nothing is owed and no run is outstanding: the helper may exit.
    public var idle: Bool { live.isEmpty && !owed && stuck == 0 }

    /// Whether `c` counts: it has made a call and hasn't gone away.
    public func counts(_ c: Connection) -> Bool { live[ObjectIdentifier(c)] != nil }

    /// A connection's first call: it counts from now. false (not counted) once it's closed.
    @discardableResult
    public func start(_ c: Connection) -> Bool {
        guard !c.closed else { return false }
        live[ObjectIdentifier(c)] = c
        return true
    }

    /// A call to turn AWDL up or down that waited `waited` s for its turn: nil when it worked, or the
    /// problem. Nothing runs once `c` is closed. A down that can't run (too many stuck, no time left) is
    /// turned away; an up never is dropped: it's owed the safety switch, which `tick()` sees to.
    public func set(_ c: Connection, up: Bool, waited: TimeInterval = 0) -> String? {
        guard !c.closed else { return "the connection is closed" }
        if up {
            c.wantsOff = false
            owe()
        }
        guard stuck < Self.maxStuck else { return "ifconfig is stuck: \(stuck) earlier runs haven't ended" }
        guard let limit = Self.limit(waited: waited) else { return "the helper was busy; try again" }
        // Owed the safety switch before ifconfig starts: a down that times out may still turn AWDL off.
        if !up { c.wantsOff = true }
        let result = run(up, limit)
        switch result {
        case .ok: if up && stuckDowns == 0 { owed = false }
        case .failed: if !up && isUp() { c.wantsOff = false }  // over, and AWDL is up: nothing to put back
        case .unsure: if up { stuckUps += 1 } else { stuckDowns += 1 }
        }
        return result.problem
    }

    /// A run that came back `.unsure` has ended. (What it did to awdl0 is seen by the next `tick()`.)
    public func commandEnded(up: Bool) {
        if up { stuckUps = max(0, stuckUps - 1) } else { stuckDowns = max(0, stuckDowns - 1) }
    }

    /// `c` went away: it no longer counts, and later calls from it are turned away. If it wanted AWDL off,
    /// the safety switch is owed. A connection that didn't want it off changes nothing.
    public func close(_ c: Connection) {
        c.closed = true
        guard live.removeValue(forKey: ObjectIdentifier(c)) != nil, c.wantsOff else { return }
        owe()
    }

    /// The helper is told to quit: every connection is closed, and the safety switch is owed if any of
    /// them wanted AWDL off or a down is still running. Then the switch keeps going, `pause()` between
    /// ticks, until nothing is owed (done, or its tries used up) or `steps` pauses have passed. No call is
    /// answered any more, so each run may take the full `ifconfigLimit`. `outstanding()` is how many runs
    /// are really still going (`AWDLCommand.outstanding`): the helper's queue is blocked meanwhile, so
    /// `commandEnded` isn't called and the counts here would go stale. Returns each tick, for the log.
    public func quit(steps: Int, outstanding: () -> Int, pause: () -> Void) -> [Restore] {
        if live.values.contains(where: \.wantsOff) || stuckDowns > 0 { owe() }
        for c in live.values { c.closed = true }
        live.removeAll()
        var ticks: [Restore] = []
        var step = 0
        while owed {
            let left = outstanding()
            stuckDowns = min(stuckDowns, left)
            stuckUps = min(stuckUps, left - stuckDowns)
            ticks.append(tick(limit: Self.ifconfigLimit))
            guard owed, step < steps else { break }
            step += 1
            pause()
        }
        return ticks
    }

    /// One step of the safety switch (on `queue`, with no call waiting). Its run is limited to
    /// `restoreLimit`, except the last try, which gets the full `ifconfigLimit` so a slow Mac isn't left
    /// with AWDL off (a call arriving meanwhile is answered "busy", still within the 2 s).
    public func tick(limit: TimeInterval? = nil) -> Restore {
        guard owed else { return .notNeeded }
        if live.values.contains(where: \.wantsOff) {
            owed = false  // a live connection wants it off: it's owed the switch now, when it goes
            return .notNeeded
        }
        if isUp() {
            if stuckDowns > 0 { return .waiting }  // may land yet
            owed = false
            return .notNeeded
        }
        guard stuck <= Self.maxStuck else { return .waiting }
        let result = run(true, limit ?? (restoreTriesLeft <= 1 ? Self.ifconfigLimit : Self.restoreLimit))
        if result == .ok {
            if stuckDowns == 0 { owed = false }
            return .done
        }
        if case .unsure = result { stuckUps += 1 }
        restoreTriesLeft -= 1
        if restoreTriesLeft <= 0 { owed = false }
        return .failed(result.problem ?? "", gaveUp: !owed)
    }

    /// A new safety switch gets every try; one already owed keeps what it has left.
    private func owe() {
        if !owed { restoreTriesLeft = Self.restoreTries }
        owed = true
    }
}
