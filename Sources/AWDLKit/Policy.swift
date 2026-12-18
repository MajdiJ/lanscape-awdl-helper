// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// How an app wants AWDL handled while it needs smooth Wi-Fi.
public enum AWDLMode: String, Sendable, CaseIterable, Codable {
    /// Don't touch AWDL.
    case leaveOn
    /// Off while needed; if macOS turns it back on, let it run while it's in use and turn it off again
    /// once it's done (or straight away if nothing uses it). The user can also allow it for a while.
    case smart
    /// Off while needed, whatever asks for it (except while the user has allowed it for a while).
    case alwaysOff
}

/// What `AWDLPolicy` asks the app to do: turn awdl0 down or up (through `AWDLHelperClient.setAWDL(up:)`).
public enum AWDLAction: Equatable, Sendable {
    case down, up
}

/// The decisions behind `smart` and `alwaysOff`, as plain logic: no timers, no I/O, the time passed in.
/// The app feeds it what it sees and does what it returns:
///
///     policy.mode = .smart
///     policy.active = true                       // e.g. a stream over Wi-Fi started
///     if let action = policy.update(now: Date(), awdlUp: up, inUse: tracker.inUse(at: now)) {
///         try await helper.setAWDL(up: action == .up)
///     }
///
/// Call `update` on every awdl0 up/down event and about once a second.
///
/// - While active it turns AWDL off, remembering whether it was on, and keeps it off by the mode's rules.
/// - When `active` goes false it waits `restoreDelay` (a reconnect is often quick), then turns AWDL back
///   on if it was on before. Switching the mode to `leaveOn` restores at once.
public struct AWDLPolicy: Sendable {
    public struct Timing: Sendable, Equatable {
        /// smart: woken by macOS and never in use for this long → off.
        public var idleGrace: TimeInterval = 15
        /// smart: was in use, and hasn't been for this long → off. Long enough for the quiet spells
        /// inside one use: an AirDrop from a device on another account (a Pixel, measured) goes quiet
        /// for more than 10 s partway through, and is lost if AWDL goes off then. (60 s at first;
        /// 30 s keeps three times that margin and gives the picture back sooner.)
        public var afterUse: TimeInterval = 30
        /// smart: at most one "off" this often, so it can't flap against a feature starting up.
        public var minDownInterval: TimeInterval = 5
        /// After `active` goes false: how long to wait before restoring.
        public var restoreDelay: TimeInterval = 5
        /// `allow(now:)` hands AWDL back to macOS for this long.
        public var allowFor: TimeInterval = 300
        /// macOS waking AWDL this many times within `retryWindow` while it's kept off = something is
        /// being retried (AirDrop waiting, Universal Control failing): worth telling the user.
        public var retryCount = 3
        public var retryWindow: TimeInterval = 30

        public init() {}
    }

    /// Where it stands, for the UI.
    public enum Phase: Equatable, Sendable {
        case notManaging
        /// Managing, and AWDL is off.
        case keptOff
        /// smart: macOS turned AWDL on and something is using it.
        case inUse
        /// smart: AWDL is on but idle (or no longer in use); off at `offAt` (or as soon as allowed).
        case onIdle(offAt: Date)
        /// The user allowed AWDL until then (`Date.distantFuture`: until `active` goes false).
        case allowed(until: Date)
        /// No longer needed; AWDL is restored at that time.
        case restoring(at: Date)
    }

    public var mode: AWDLMode
    public var timing: Timing
    /// Whether smooth Wi-Fi is needed now (the app decides: e.g. something is streaming over Wi-Fi).
    public var active = false

    public private(set) var phase: Phase = .notManaging
    public var isManaging: Bool { managing }
    /// smart, `onIdle`: something used AWDL and stopped; it goes off `afterUse` after (not `idleGrace`).
    public var wasInUse: Bool { everInUse }

    private var managing = false
    private var wasUpBefore = true
    private var firstLook = false
    private var lastSeenUp: Bool?
    private var upSince: Date?
    private var everInUse = false
    private var lastInUse: Date?
    private var lastDown: Date?
    /// When the last "off" went out; until awdl0 is seen down (or `downSettles` passes), it still reads up.
    private var downSentAt: Date?
    static let downSettles: TimeInterval = 2
    private var allowUntil: Date?
    private var allowWantsUp = false
    private var restoreAt: Date?
    private var wakes: [Date] = []
    private var pauseWanted = false

    public init(mode: AWDLMode = .leaveOn, timing: Timing = Timing()) {
        self.mode = mode
        self.timing = timing
    }

    /// Hands AWDL back to macOS for `timing.allowFor` (and turns it on at the next update, so a waiting
    /// AirDrop goes through). Only while managing.
    public mutating func allow(now: Date) {
        allow(until: now.addingTimeInterval(timing.allowFor))
    }

    /// Hands AWDL back to macOS until `active` goes false (the end of the session).
    public mutating func allowUntilInactive() {
        allow(until: .distantFuture)
    }

    private mutating func allow(until: Date) {
        guard managing else { return }
        downSentAt = nil
        pauseWanted = false
        allowUntil = until
        allowWantsUp = true
    }

    /// smart: turns AWDL off at the next update if nothing is using it, without waiting for
    /// `idleGrace` or `afterUse`, and ends an allowance. Ignored (beyond ending the allowance) while
    /// something uses it.
    public mutating func pauseNow() {
        guard managing, mode == .smart else { return }
        endAllowance()
        pauseWanted = true
    }

    /// Ends an allowance early.
    public mutating func endAllowance() {
        allowUntil = nil
        allowWantsUp = false
    }

    /// Ends managing now, without the usual pause (the Mac is going to sleep, the app is quitting).
    /// Returns `.up` if AWDL was on before and is off now.
    public mutating func finish(awdlUp: Bool) -> AWDLAction? {
        guard managing else { return nil }
        lastSeenUp = awdlUp
        return endSession(awdlUp: awdlUp)
    }

    /// How many times macOS woke AWDL while it was kept off, within `timing.retryWindow`.
    public func wakeAttempts(now: Date) -> Int {
        wakes.filter { now.timeIntervalSince($0) <= timing.retryWindow }.count
    }

    /// Something keeps asking for AWDL while it's kept off.
    public func retrying(now: Date) -> Bool { wakeAttempts(now: now) >= timing.retryCount }

    /// What to do now. `awdlUp`: awdl0's state; `inUse`: the `UsageTracker` rule.
    public mutating func update(now: Date, awdlUp: Bool, inUse: Bool) -> AWDLAction? {
        let woke = lastSeenUp == false && awdlUp
        let wasKeptOff = phase == .keptOff
        lastSeenUp = awdlUp
        if awdlUp && inUse { lastInUse = now }

        // Not needed (or leave on): restore, after a pause unless the mode itself changed.
        if mode == .leaveOn || !active {
            guard managing else {
                phase = .notManaging
                return nil
            }
            if mode != .leaveOn {
                let at = restoreAt ?? now.addingTimeInterval(timing.restoreDelay)
                restoreAt = at
                if now < at {
                    phase = .restoring(at: at)
                    return nil
                }
            }
            return endSession(awdlUp: awdlUp)
        }
        restoreAt = nil

        if !managing {
            managing = true
            wasUpBefore = awdlUp
            firstLook = true
            upSince = awdlUp ? now : nil
            everInUse = false
            wakes = []
        }

        if woke {
            upSince = now
            everInUse = false
            if wasKeptOff && allowUntil == nil { wakes.append(now) }
        }
        wakes.removeAll { now.timeIntervalSince($0) > timing.retryWindow }

        // Allowed for a while: hands off (turning it on once, if it's off).
        if let until = allowUntil {
            if now < until {
                phase = .allowed(until: until)
                firstLook = false
                defer { allowWantsUp = false }
                return allowWantsUp && !awdlUp ? .up : nil
            }
            allowUntil = nil
            upSince = awdlUp ? now : nil
            everInUse = false
        }

        // Just turned it off, and the interface hasn't caught up yet: still kept off (not a wake, not
        // a second "off").
        if awdlUp, let sent = downSentAt, now.timeIntervalSince(sent) < Self.downSettles {
            phase = .keptOff
            lastSeenUp = false
            return nil
        }
        downSentAt = nil

        guard awdlUp else {
            phase = .keptOff
            upSince = nil
            firstLook = false
            pauseWanted = false
            return nil
        }
        let since = upSince ?? now
        upSince = since

        switch mode {
        case .alwaysOff:
            firstLook = false
            return turnOff(now: now, limited: false)
        case .smart:
            if inUse {
                // In use (also when it was already in use as managing started, e.g. Sidecar): leave it.
                everInUse = true
                firstLook = false
                pauseWanted = false
                phase = .inUse
                return nil
            }
            if firstLook || pauseWanted {
                // Managing just started, or the user asked, and nothing uses it: off now.
                firstLook = false
                pauseWanted = false
                return turnOff(now: now, limited: false)
            }
            let offAt = everInUse
                ? (lastInUse ?? since).addingTimeInterval(timing.afterUse)
                : since.addingTimeInterval(timing.idleGrace)
            if now >= offAt, let action = turnOff(now: now, limited: true) { return action }
            phase = .onIdle(offAt: offAt)
            return nil
        case .leaveOn:
            return nil  // handled above
        }
    }

    private mutating func turnOff(now: Date, limited: Bool) -> AWDLAction? {
        if limited, let last = lastDown, now.timeIntervalSince(last) < timing.minDownInterval { return nil }
        lastDown = now
        downSentAt = now
        upSince = nil
        everInUse = false
        phase = .keptOff
        return .down
    }

    private mutating func endSession(awdlUp: Bool) -> AWDLAction? {
        managing = false
        downSentAt = nil
        restoreAt = nil
        allowUntil = nil
        allowWantsUp = false
        pauseWanted = false
        upSince = nil
        everInUse = false
        wakes = []
        phase = .notManaging
        // Back to how it was: on if it was on. (If it was off and macOS has since turned it on, leave it.)
        return wasUpBefore && !awdlUp ? .up : nil
    }
}
