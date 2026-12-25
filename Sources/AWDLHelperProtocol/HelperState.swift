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

