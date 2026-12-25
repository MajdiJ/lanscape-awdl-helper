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
    /// Runs `words` (an absolute path, then its arguments) with no input or output, and every signal at
    /// its default (the helper itself ignores SIGTERM). Past `limit` it gets SIGTERM, then SIGKILL,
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
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK))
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

/// The helper's bookkeeping, apart from XPC and the system calls (passed in, so it can be checked without
/// root: `awdlkit-selftest`): which connections want AWDL off, runs of ifconfig that haven't ended, and
/// the safety switch that turns AWDL back on when the last connection wanting it off goes away or the
/// helper is told to quit. Not thread-safe: the helper uses it on one queue only.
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

    /// What a safety switch did.
    public enum Restore: Equatable {
        /// Nothing was owed, AWDL is already up, or another connection still wants it off.
        case notNeeded
        case done
        /// Owed, but a run of ifconfig that hasn't ended may still change awdl0: it's tried when that run
        /// ends (`commandEnded`).
        case waiting
        /// It failed. `retry`: the generation to pass to `retryRestore` after a short wait, or nil when
        /// the helper gives up.
        case failed(String, retry: Int?)
    }

    /// How many times a safety switch is tried in all before the helper gives up on it.
    public static let restoreTries = 3
    /// At most this many runs of ifconfig that haven't ended: past it, the helper starts no more.
    public static let maxStuck = 2
    /// How long ifconfig may run before it's stopped, then the gap between its SIGTERM and SIGKILL.
    public static let ifconfigLimit: TimeInterval = 1.5
    public static let killAfter: TimeInterval = 0.15
    /// From the moment a call arrives, how long the helper may take to answer it: under the 2 s
    /// `AWDLHelperClient` waits, even when the call waited in line behind another.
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
    /// A safety switch is owed (to connections that have gone).
    private var owed = false
    /// It's owed, but waits for a stuck run to end.
    private var waiting = false
    /// Tries left for the safety switch that's owed.
    public private(set) var restoreTriesLeft = 0
    /// Goes up with every new safety switch owed, so a retry left from an earlier one does nothing.
    public private(set) var generation = 0

    public init(run: @escaping (_ up: Bool, _ limit: TimeInterval) -> AWDLCommandResult, isUp: @escaping () -> Bool) {
        self.run = run
        self.isUp = isUp
    }

    public var stuck: Int { stuckDowns + stuckUps }

    /// No connection is counted, no safety switch is owed and no run is outstanding: the helper may exit.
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
    /// problem. Nothing runs once `c` is closed, while too many runs are stuck, or when the call has waited
    /// too long to be answered in time.
    public func set(_ c: Connection, up: Bool, waited: TimeInterval = 0) -> String? {
        guard !c.closed else { return "the connection is closed" }
        guard stuck < Self.maxStuck else { return "ifconfig is stuck: \(stuck) earlier runs haven't ended" }
        guard let limit = Self.limit(waited: waited) else { return "the helper was busy; try again" }
        // Owed the safety switch before ifconfig starts: a down that times out may still turn AWDL off.
        if !up { c.wantsOff = true }
        let result = run(up, limit)
        switch result {
        case .ok: c.wantsOff = !up
        case .failed: if isUp() { c.wantsOff = false }  // over, and AWDL is up: nothing to put back
        case .unsure: if up { stuckUps += 1 } else { stuckDowns += 1 }  // owed whatever it was owed
        }
        return result.problem
    }

    /// A run that came back `.unsure` has ended. A down that nobody live wants any more is undone; a
    /// safety switch that was waiting for it is tried now.
    public func commandEnded(up: Bool) -> Restore {
        if up { stuckUps = max(0, stuckUps - 1) } else { stuckDowns = max(0, stuckDowns - 1) }
        if !up && !live.values.contains(where: \.wantsOff) { return owe() }
        return owed && waiting ? restore() : .notNeeded
    }

    /// `c` went away: it no longer counts, and later calls from it are turned away. If it wanted AWDL off
    /// and no other connection does, AWDL goes back on. A connection that didn't want it off leaves a
    /// safety switch that's already owed (and its retry) alone.
    public func close(_ c: Connection) -> Restore {
        c.closed = true
        guard live.removeValue(forKey: ObjectIdentifier(c)) != nil, c.wantsOff else { return .notNeeded }
        return owe()
    }

    /// Tries the safety switch of `generation` again (after `.failed(_, retry: generation)`). Nothing
    /// when a newer one is owed since, or none.
    public func retryRestore(generation g: Int) -> Restore {
        guard g == generation, owed, !waiting else { return .notNeeded }
        return restore()
    }

    /// The helper is told to quit: AWDL goes back on if a connection still wants it off, a safety switch
    /// is owed, or a down was still running. One try, since launchd doesn't wait long (the helper first
    /// gives stuck runs a moment to end: `AWDLCommand.waitOutstanding`).
    public func quit() -> Restore {
        let needed = owed || stuckDowns > 0 || live.values.contains(where: \.wantsOff)
        owed = false
        waiting = false
        restoreTriesLeft = 0
        generation += 1
        for c in live.values { c.closed = true }
        live.removeAll()
        guard needed, !isUp() else { return .notNeeded }
        let result = run(true, Self.ifconfigLimit)
        return result == .ok ? .done : .failed(result.problem ?? "", retry: nil)
    }

    private func owe() -> Restore {
        owed = true
        generation += 1
        restoreTriesLeft = Self.restoreTries
        return restore()
    }

    private func restore() -> Restore {
        waiting = false
        guard owed, restoreTriesLeft > 0, !live.values.contains(where: \.wantsOff) else {
            owed = false  // given up, or a live connection is owed it now
            return .notNeeded
        }
        if stuck >= Self.maxStuck || (stuckDowns > 0 && isUp()) {
            waiting = true  // a down still running may turn AWDL off yet: decide once it's over
            return .waiting
        }
        if isUp() {
            owed = false
            return .notNeeded
        }
        restoreTriesLeft -= 1
        let result = run(true, Self.ifconfigLimit)
        if case .unsure = result { stuckUps += 1 }
        if result == .ok {
            owed = false
            return .done
        }
        if restoreTriesLeft == 0 { owed = false }
        return .failed(result.problem ?? "", retry: owed ? generation : nil)
    }
}
