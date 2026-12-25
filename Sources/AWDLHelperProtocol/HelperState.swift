// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// How one run of `ifconfig awdl0 up|down` ended.
public enum AWDLCommandResult: Equatable {
    case ok
    /// It failed and it's over (it didn't start, exited with an error, or was killed and reaped): awdl0 is
    /// whatever it is now.
    case failed(String)
    /// It didn't finish and couldn't be reaped: it may still change awdl0.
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
    /// Runs `words` (an absolute path, then its arguments) with no input or output. Past `limit` it gets
    /// SIGTERM, then SIGKILL, `killAfter` apart. This reaps its own child (no `Process`), so until it
    /// has, the pid is still that child's: a signal never reaches a process the system reused it for.
    public static func run(_ words: [String], limit: TimeInterval, killAfter: TimeInterval) -> AWDLCommandResult {
        let name = (words[0] as NSString).lastPathComponent
        let argv: [UnsafeMutablePointer<CChar>?] = words.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, argv[0], &actions, nil, argv, environ)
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
                DispatchQueue.global().async { var s: Int32 = 0; while waitpid(pid, &s, 0) == -1 && errno == EINTR {} }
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

    /// Waits up to `limit` for the child `pid` to exit and reaps it: its wait status, or nil while it's
    /// still running.
    private static func reap(_ pid: pid_t, within limit: TimeInterval) -> Int32? {
        let deadline = Date().addingTimeInterval(limit)
        while true {
            var status: Int32 = 0
            let r = waitpid(pid, &status, WNOHANG)
            if r == pid { return status }
            if r == -1 && errno != EINTR { return 0x7f }  // not ours to wait for (can't happen): over, as if by a signal
            if Date() >= deadline { return nil }
            usleep(5_000)
        }
    }
}

/// The helper's bookkeeping, apart from XPC and the system calls (passed in, so it can be checked without
/// root: `awdlkit-selftest`): which connections want AWDL off, and the safety switch that turns it back on
/// when the last of them goes away or the helper is told to quit. Not thread-safe: the helper uses it on
/// one queue only.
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
        /// It failed; `retry` when the helper should try again (`retryRestore`) after a short wait.
        case failed(String, retry: Bool)
    }

    /// How many times a safety switch is tried in all before the helper gives up on it.
    public static let restoreTries = 3

    private let run: (_ up: Bool) -> AWDLCommandResult
    private let isUp: () -> Bool
    /// Connections that have made a call (only those keep the helper running).
    private var live: [ObjectIdentifier: Connection] = [:]
    /// Tries left for a safety switch that's owed.
    public private(set) var restoreTriesLeft = 0

    public init(run: @escaping (_ up: Bool) -> AWDLCommandResult, isUp: @escaping () -> Bool) {
        self.run = run
        self.isUp = isUp
    }

    /// No connection is counted and no safety switch is owed: the helper may exit when idle.
    public var idle: Bool { live.isEmpty && restoreTriesLeft == 0 }

    /// Whether `c` counts: it has made a call and hasn't gone away.
    public func counts(_ c: Connection) -> Bool { live[ObjectIdentifier(c)] != nil }

    /// A connection's first call: it counts from now. false (not counted) once it's closed.
    @discardableResult
    public func start(_ c: Connection) -> Bool {
        guard !c.closed else { return false }
        live[ObjectIdentifier(c)] = c
        return true
    }

    /// A call to turn AWDL up or down: nil when it worked, or the problem. Nothing runs once `c` is closed.
    public func set(_ c: Connection, up: Bool) -> String? {
        guard !c.closed else { return "the connection is closed" }
        guard up else {
            // Owed the safety switch before ifconfig starts: one that times out may still turn AWDL off.
            c.wantsOff = true
            let result = run(false)
            if case .failed = result, isUp() { c.wantsOff = false }
            return result.problem
        }
        let result = run(true)
        switch result {
        case .ok: c.wantsOff = false
        case .failed: if isUp() { c.wantsOff = false }
        case .unsure: break  // still owed whatever it was owed
        }
        return result.problem
    }

    /// `c` went away: it no longer counts, and later calls from it are turned away. If it wanted AWDL off
    /// and no other connection does, AWDL goes back on.
    public func close(_ c: Connection) -> Restore {
        c.closed = true
        guard live.removeValue(forKey: ObjectIdentifier(c)) != nil else { return .notNeeded }
        if c.wantsOff { restoreTriesLeft = Self.restoreTries }
        return restore()
    }

    /// Tries an owed safety switch again (after `close` returned `.failed(_, retry: true)`).
    public func retryRestore() -> Restore { restore() }

    /// The helper is told to quit: AWDL goes back on if a connection still wants it off or a safety
    /// switch is still owed. One try, since launchd doesn't wait long.
    public func quit() -> Restore {
        let owed = restoreTriesLeft > 0 || live.values.contains(where: \.wantsOff)
        restoreTriesLeft = 0
        for c in live.values { c.closed = true }
        live.removeAll()
        guard owed, !isUp() else { return .notNeeded }
        let result = run(true)
        return result == .ok ? .done : .failed(result.problem ?? "", retry: false)
    }

    private func restore() -> Restore {
        guard restoreTriesLeft > 0 else { return .notNeeded }
        if live.values.contains(where: \.wantsOff) || isUp() {
            restoreTriesLeft = 0  // another connection is owed it now, or there's nothing to do
            return .notNeeded
        }
        restoreTriesLeft -= 1
        let result = run(true)
        if result == .ok { restoreTriesLeft = 0; return .done }
        return .failed(result.problem ?? "", retry: restoreTriesLeft > 0)
    }
}
