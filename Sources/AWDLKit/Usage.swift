// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// Decides whether AWDL is *in use* from the bytes moved each second on awdl0 and llw0.
///
/// Idle AWDL still carries short bursts now and then (discovery, background sync): measured, data in
/// ~3% of seconds. Something real (an open AirDrop picker, a transfer, Universal Control, Sidecar) moves
/// data in most seconds (Universal Control: ~40%; transfers and Sidecar: nearly all). So the rule is
/// **data in at least 3 of the last 10 seconds, on either interface**, not "any byte".
public struct UsageTracker: Sendable {
    public struct Rule: Sendable, Equatable {
        public var window: TimeInterval = 10
        public var activeSeconds = 3
        public init(window: TimeInterval = 10, activeSeconds: Int = 3) {
            self.window = window
            self.activeSeconds = activeSeconds
        }
    }

    /// What was moving over the window: helps name the feature in the UI.
    public struct Activity: Sendable, Equatable {
        public var awdlBytes: UInt64 = 0
        public var llwBytes: UInt64 = 0
        /// The busiest single second on awdl0.
        public var awdlPeakPerSecond: UInt64 = 0
        public var activeSeconds = 0

        public init() {}

        /// A best guess, for wording only: Sidecar uses llw0; AirDrop transfers move hundreds of KB a
        /// second; Universal Control, an open AirDrop picker and the like trickle.
        public var likelyFeature: Feature {
            if llwBytes >= 1_000_000 { return .sidecar }
            if awdlPeakPerSecond >= 200_000 { return .transfer }
            return .nearbyDevices
        }
    }

    public enum Feature: String, Sendable {
        case sidecar        // Sidecar (llw0)
        case transfer       // an AirDrop transfer
        case universalControl  // Universal Control linked (its connections: AWDLSessions)
        case nearbyDevices  // AirDrop, Universal Control or another nearby-device feature
    }

    public var rule: Rule
    private var seconds: [(at: Date, awdl: UInt64, llw: UInt64)] = []

    public init(rule: Rule = Rule()) { self.rule = rule }

    /// Adds one second's worth of bytes (call about once a second).
    public mutating func record(at time: Date, awdlBytes: UInt64, llwBytes: UInt64) {
        seconds.append((time, awdlBytes, llwBytes))
        seconds.removeAll { time.timeIntervalSince($0.at) >= rule.window }
    }

    public func activity(at time: Date) -> Activity {
        var a = Activity()
        for s in seconds where time.timeIntervalSince(s.at) < rule.window {
            a.awdlBytes += s.awdl
            a.llwBytes += s.llw
            a.awdlPeakPerSecond = max(a.awdlPeakPerSecond, s.awdl)
            if s.awdl > 0 || s.llw > 0 { a.activeSeconds += 1 }
        }
        return a
    }

    public func inUse(at time: Date) -> Bool { activity(at: time).activeSeconds >= rule.activeSeconds }

    /// Something really uses AWDL: Sidecar or a transfer. Not discovery (an open AirDrop picker, a device
    /// looking for others) or a Universal Control link (its connections: `AWDLSessions`).
    public func busy(at time: Date) -> Bool { activity(at: time).likelyFeature != .nearbyDevices }

    public mutating func reset() { seconds.removeAll() }
}
