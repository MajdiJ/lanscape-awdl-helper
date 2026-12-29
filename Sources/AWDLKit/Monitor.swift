// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// Watches awdl0 and llw0 without any privileges:
/// - up/down the moment it happens, from a routing socket (`PF_ROUTE`, `RTM_IFINFO`);
/// - bytes moved each second (`getifaddrs` counters), fed to a `UsageTracker`;
/// - each second, Universal Control's open connections over awdl0 (`AWDLSessions`): while it's
///   linked, AWDL is in use however little it sends.
///
/// `onUpdate` is called on the monitor's queue: at once for an up/down change, and every second.
public final class AWDLMonitor: @unchecked Sendable {
    /// Why `onUpdate` was called: awdl0 or llw0 went up or down, or the once-a-second traffic check.
    public enum Reason: Sendable { case interfaceChanged, tick }

    public struct Snapshot: Sendable, Equatable {
        public var time: Date
        /// nil on a Mac without the interface.
        public var awdlUp: Bool?
        public var llwUp: Bool?
        /// Traffic in use (the `UsageTracker` rule), or a Universal Control link open.
        public var inUse: Bool
        /// Something really uses it, not only looks for a device or keeps a link open (`UsageTracker.busy`; links: `sessions`).
        public var busy: Bool
        public var activity: UsageTracker.Activity
        /// Universal Control's open connections over awdl0.
        public var sessions = 0

        public init(time: Date, awdlUp: Bool?, llwUp: Bool?, inUse: Bool, activity: UsageTracker.Activity, sessions: Int = 0,
                    busy: Bool? = nil) {
            self.time = time
            self.awdlUp = awdlUp
            self.llwUp = llwUp
            self.inUse = inUse
            self.busy = busy ?? inUse
            self.activity = activity
            self.sessions = sessions
        }

        /// What is probably using AWDL: Sidecar's traffic first, then a Universal Control link, then
        /// the traffic's own guess.
        public var likelyFeature: UsageTracker.Feature {
            let guess = activity.likelyFeature
            return guess == .sidecar || sessions == 0 ? guess : .universalControl
        }
    }

    public var onUpdate: ((Snapshot, Reason) -> Void)?
    public private(set) var snapshot: Snapshot

    private let queue: DispatchQueue
    private var tracker: UsageTracker
    private var last: [String: AWDLInterfaces.Reading] = [:]
    private var routeFD: Int32 = -1
    private var routeSource: DispatchSourceRead?
    private var timer: DispatchSourceTimer?

    /// All work and every `onUpdate` happen on `queue`.
    public init(queue: DispatchQueue = .main, rule: UsageTracker.Rule = .init()) {
        self.queue = queue
        self.tracker = UsageTracker(rule: rule)
        let now = AWDLInterfaces.read()
        last = now
        snapshot = Snapshot(time: Date(), awdlUp: now[AWDLInterfaces.awdl]?.up, llwUp: now[AWDLInterfaces.llw]?.up,
                            inUse: false, activity: .init())
    }

    deinit { stop() }

    public func start() {
        queue.async { [self] in
            guard timer == nil else { return }
            let fd = socket(PF_ROUTE, SOCK_RAW, 0)
            if fd >= 0 {
                routeFD = fd
                let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
                source.setEventHandler { [weak self] in self?.readRoutingMessages() }
                source.setCancelHandler { close(fd) }
                source.resume()
                routeSource = source
            }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(50))
            t.setEventHandler { [weak self] in self?.sample() }
            t.resume()
            timer = t
        }
    }

    public func stop() {
        routeSource?.cancel()
        routeSource = nil
        routeFD = -1
        timer?.cancel()
        timer = nil
    }

    /// The routing socket delivers one message per read. Only interface changes matter here; any of
    /// them gets the two interfaces read again (cheaper than matching indexes, which can change).
    private func readRoutingMessages() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        let n = buffer.withUnsafeMutableBytes { read(routeFD, $0.baseAddress, $0.count) }
        // rt_msghdr: u_short msglen, u_char version, u_char type
        guard n >= 4, Int32(buffer[3]) == RTM_IFINFO else { return }
        let now = AWDLInterfaces.read()
        let changed = now[AWDLInterfaces.awdl]?.up != snapshot.awdlUp || now[AWDLInterfaces.llw]?.up != snapshot.llwUp
        guard changed else { return }
        snapshot.time = Date()
        snapshot.awdlUp = now[AWDLInterfaces.awdl]?.up
        snapshot.llwUp = now[AWDLInterfaces.llw]?.up
        onUpdate?(snapshot, .interfaceChanged)
    }

    private func sample() {
        let now = AWDLInterfaces.read()
        func moved(_ name: String) -> UInt64 {
            guard let a = last[name], let b = now[name] else { return 0 }
            return b.bytes(since: a)
        }
        let time = Date()
        tracker.record(at: time, awdlBytes: moved(AWDLInterfaces.awdl), llwBytes: moved(AWDLInterfaces.llw))
        last = now
        let awdlUp = now[AWDLInterfaces.awdl]?.up
        let sessions = awdlUp == true ? AWDLSessions.count(interfaceIndex: Int(if_nametoindex(AWDLInterfaces.awdl))) : 0
        snapshot = Snapshot(time: time, awdlUp: awdlUp, llwUp: now[AWDLInterfaces.llw]?.up,
                            inUse: tracker.inUse(at: time) || sessions > 0, activity: tracker.activity(at: time),
                            sessions: sessions, busy: tracker.busy(at: time))
        onUpdate?(snapshot, .tick)
    }
}
