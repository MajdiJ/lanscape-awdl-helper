// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

// Checks for AWDLPolicy and UsageTracker, driven by a made-up clock. `swift run awdlkit-selftest`
// (the Command Line Tools have no XCTest). Exits 1 if any check fails.

import AWDLKit
import Foundation

var failures = 0
var checks = 0

func check(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
    checks += 1
    if !condition {
        failures += 1
        print("FAIL (line \(line)): \(message())")
    }
}

/// A policy plus a fake world: AWDL's state, whether it's in use, and the time.
struct World {
    var policy: AWDLPolicy
    var t0 = Date(timeIntervalSince1970: 1_000_000)
    var now: TimeInterval = 0
    var up = true
    var inUse = false
    var actions: [(TimeInterval, AWDLAction)] = []

    init(_ mode: AWDLMode, timing: AWDLPolicy.Timing = .init()) { policy = AWDLPolicy(mode: mode, timing: timing) }

    var date: Date { t0.addingTimeInterval(now) }

    /// One update; an action is carried out at once (like the helper would).
    @discardableResult
    mutating func step() -> AWDLAction? {
        let a = policy.update(now: date, awdlUp: up, inUse: inUse)
        if let a {
            actions.append((now, a))
            up = a == .up
            _ = policy.update(now: date, awdlUp: up, inUse: inUse)  // the interface event that follows
        }
        return a
    }

    /// Steps once a second until `until` (inclusive); returns the actions taken meanwhile.
    mutating func run(until end: TimeInterval) -> [(TimeInterval, AWDLAction)] {
        let before = actions.count
        while now < end {
            now += 1
            step()
        }
        return Array(actions[before...])
    }

    /// macOS turns AWDL on by itself.
    mutating func macOSWakes() {
        up = true
        step()
    }
}

func test(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print("\(failures == before ? "ok  " : "FAIL") \(name)")
}

// MARK: - UsageTracker

test("usage: 2 active seconds of 10 isn't in use, 3 is") {
    var u = UsageTracker()
    let t = Date(timeIntervalSince1970: 0)
    for s in 0..<10 { u.record(at: t.addingTimeInterval(Double(s)), awdlBytes: s == 2 || s == 6 ? 1500 : 0, llwBytes: 0) }
    check(!u.inUse(at: t.addingTimeInterval(9)), "two blips counted as in use")
    u.record(at: t.addingTimeInterval(10), awdlBytes: 0, llwBytes: 800)
    check(u.inUse(at: t.addingTimeInterval(10)), "three active seconds (one on llw0) not in use")
}

test("usage: seconds older than the window drop out") {
    var u = UsageTracker()
    let t = Date(timeIntervalSince1970: 0)
    for s in 0..<3 { u.record(at: t.addingTimeInterval(Double(s)), awdlBytes: 4000, llwBytes: 0) }
    check(u.inUse(at: t.addingTimeInterval(2)), "three busy seconds not in use")
    for s in 3..<13 { u.record(at: t.addingTimeInterval(Double(s)), awdlBytes: 0, llwBytes: 0) }
    check(!u.inUse(at: t.addingTimeInterval(12)), "still in use 10 s later")
}

test("usage: the feature guess") {
    var u = UsageTracker()
    let t = Date(timeIntervalSince1970: 0)
    u.record(at: t, awdlBytes: 0, llwBytes: 2_000_000)
    check(u.activity(at: t).likelyFeature == .sidecar, "llw0 megabytes aren't Sidecar")
    u.reset()
    u.record(at: t, awdlBytes: 3_000_000, llwBytes: 0)
    check(u.activity(at: t).likelyFeature == .transfer, "MB/s on awdl0 isn't a transfer")
    u.reset()
    u.record(at: t, awdlBytes: 20_000, llwBytes: 0)
    check(u.activity(at: t).likelyFeature == .nearbyDevices, "a trickle isn't 'nearby devices'")
}

test("usage: byte counters wrap") {
    let a = AWDLInterfaces.Reading(up: true, bytesIn: UInt32.max - 10, bytesOut: 5)
    let b = AWDLInterfaces.Reading(up: true, bytesIn: 20, bytesOut: 5)
    check(b.bytes(since: a) == 31, "wrapped difference \(b.bytes(since: a))")
}

// MARK: - Smart

test("smart: off as soon as managing starts, when nothing uses it") {
    var w = World(.smart)
    check(w.step() == nil, "acted while not active")
    w.policy.active = true
    check(w.step() == .down, "didn't turn AWDL off at the start")
    check(w.policy.phase == .keptOff, "phase \(w.policy.phase)")
}

test("smart: woken by macOS and never used → off after 15 s, not before") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 100
    w.macOSWakes()
    check(w.run(until: 114).isEmpty, "turned off before 15 s")
    let a = w.run(until: 115)
    check(a.count == 1 && a[0].1 == .down && a[0].0 == 115, "not off at 15 s: \(a)")
}

test("smart: in use → stays on; off 30 s after use ends (quiet spells inside one use survive)") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 100
    w.macOSWakes()
    w.inUse = true
    check(w.run(until: 160).isEmpty, "turned off while in use")
    check(w.policy.phase == .inUse, "phase \(w.policy.phase)")
    w.inUse = false
    check(w.run(until: 189).isEmpty, "off before 30 s after use")
    let a = w.run(until: 190)
    check(a.count == 1 && a[0].1 == .down, "not off 30 s after use: \(a)")
}

test("smart: already in use when managing starts (Sidecar) → left on") {
    var w = World(.smart)
    w.inUse = true
    w.policy.active = true
    check(w.step() == nil, "turned AWDL off under a feature in use")
    check(w.run(until: 30).isEmpty, "turned off while in use")
    w.inUse = false
    let a = w.run(until: 90)
    check(a.count == 1 && a[0].0 == 60, "not off 30 s after use: \(a)")
}

test("smart: never two offs within 5 s") {
    var timing = AWDLPolicy.Timing()
    timing.idleGrace = 1
    var w = World(.smart, timing: timing)
    w.policy.active = true
    w.step()  // down at 0
    w.now = 1
    w.macOSWakes()
    let a = w.run(until: 6)
    check(a.count == 1 && a[0].0 == 5, "second off not held to 5 s after the first: \(a)")
}

test("smart: Pause Now turns an idle wake off at once") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 100
    w.macOSWakes()
    check(!w.policy.wasInUse, "an idle wake counted as used")
    w.policy.pauseNow()
    w.now = 101
    check(w.step() == .down, "Pause Now didn't turn AWDL off")
    check(w.policy.phase == .keptOff, "phase \(w.policy.phase)")
}

test("smart: Pause Now also skips the wait after use") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 100
    w.macOSWakes()
    w.inUse = true
    _ = w.run(until: 110)
    w.inUse = false
    _ = w.run(until: 115)
    check(w.policy.wasInUse, "not marked as used")
    w.policy.pauseNow()
    w.now = 116
    check(w.step() == .down, "Pause Now didn't skip the wait after use")
}

test("smart: Pause Now never cuts a feature in use, and doesn't linger") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 100
    w.macOSWakes()
    w.inUse = true
    w.step()
    w.policy.pauseNow()
    check(w.run(until: 130).isEmpty, "Pause Now cut a feature in use")
    w.inUse = false
    check(w.run(until: 159).isEmpty, "an old Pause Now skipped the wait after use")
    check(w.run(until: 160).count == 1, "not off 30 s after use")
}

test("smart: Allow for 5 minutes turns a paused AWDL on, then pauses it after the idle wait") {
    var w = World(.smart)
    w.policy.active = true
    check(w.step() == .down, "not off at the start")
    w.now = 10
    w.policy.allow(now: w.date)
    check(w.step() == .up, "allow didn't turn AWDL on")
    check(w.run(until: 309).isEmpty, "acted during the allowance")
    check(w.policy.phase == .allowed(until: w.t0.addingTimeInterval(310)), "phase \(w.policy.phase)")
    check(w.run(until: 324).isEmpty, "paused before the idle wait after the allowance")
    let a = w.run(until: 325)
    check(a.count == 1 && a[0].1 == .down, "not paused 15 s after the allowance: \(a)")
}

test("smart: an allowance that ends while AWDL is in use leaves it on until it's done") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 10
    w.policy.allow(now: w.date)
    w.step()
    w.inUse = true
    check(w.run(until: 400).isEmpty, "cut a feature in use when the allowance ended")
    check(w.policy.phase == .inUse, "phase \(w.policy.phase)")
    w.inUse = false
    check(w.run(until: 429).isEmpty, "paused before 30 s after use")
    check(w.run(until: 430).count == 1, "not paused 30 s after use")
}

test("smart: Pause Now ends an allowance, but never cuts a feature in use") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 10
    w.policy.allow(now: w.date)
    w.step()
    w.now = 20
    w.policy.pauseNow()
    check(w.step() == .down, "Pause Now didn't end the allowance")
    check(w.policy.phase == .keptOff, "phase \(w.policy.phase)")
    w.now = 30
    w.policy.allow(now: w.date)
    check(w.step() == .up, "allow didn't turn AWDL on again")
    w.inUse = true
    w.now = 40
    w.policy.pauseNow()
    check(w.run(until: 60).isEmpty, "Pause Now cut a feature in use")
    check(w.policy.phase == .inUse, "allowance not ended: \(w.policy.phase)")
    w.inUse = false
    check(w.run(until: 89).isEmpty, "paused before 30 s after use")
    check(w.run(until: 90).count == 1, "not paused 30 s after use")
}

test("smart: Pause Now does nothing in always off or when not managing") {
    var w = World(.alwaysOff)
    w.policy.pauseNow()
    w.policy.active = true
    check(w.step() == .down, "not off at the start")
    w.policy.allow(now: w.date)
    w.step()
    w.policy.pauseNow()
    check(w.run(until: 20).isEmpty, "Pause Now ended an allowance in always off")
}

// MARK: - Always off

test("always off: every wake is undone at once; retries are noticed") {
    var w = World(.alwaysOff)
    w.policy.active = true
    check(w.step() == .down, "not off at the start")
    for s in [10.0, 15, 20] {
        w.now = s
        w.up = true
        check(w.step() == .down, "wake at \(s) not undone")
    }
    check(w.policy.retrying(now: w.date), "3 wakes in 30 s not noticed (\(w.policy.wakeAttempts(now: w.date)))")
    w.now = 60
    check(!w.policy.retrying(now: w.date), "old wakes still counted")
}

test("always off: Allow for 5 minutes turns it on, then off again") {
    var w = World(.alwaysOff)
    w.policy.active = true
    w.step()
    w.now = 10
    w.policy.allow(now: w.date)
    check(w.step() == .up, "allow didn't turn AWDL on")
    check(w.run(until: 309).isEmpty, "acted during the allowance")
    check(w.policy.phase == .allowed(until: w.t0.addingTimeInterval(310)), "phase \(w.policy.phase)")
    let a = w.run(until: 310)
    check(a.count == 1 && a[0].1 == .down, "not off when the allowance ended: \(a)")
}

test("always off: Allow Until You Stop Viewing lasts until the session ends") {
    var w = World(.alwaysOff)
    w.policy.active = true
    w.step()
    w.now = 10
    w.policy.allowUntilInactive()
    check(w.step() == .up, "allow didn't turn AWDL on")
    check(w.run(until: 4000).isEmpty, "acted during an open-ended allowance")
    check(w.policy.phase == .allowed(until: .distantFuture), "phase \(w.policy.phase)")
    w.policy.endAllowance()
    let a = w.run(until: 4001)
    check(a.count == 1 && a[0].1 == .down, "Turn Off Now didn't end it: \(a)")
    w.policy.allowUntilInactive()
    w.step()
    w.policy.active = false
    _ = w.run(until: 4010)
    w.policy.active = true
    w.now = 4011
    check(w.step() == .down, "the allowance outlived the session")
}

test("off: awdl0 still reading up just after an off is no wake, and gets no second off") {
    var p = AWDLPolicy(mode: .alwaysOff)
    p.active = true
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    check(p.update(now: t0, awdlUp: true, inUse: false) == .down, "not off at the start")
    check(p.update(now: t0.addingTimeInterval(0.1), awdlUp: true, inUse: false) == nil, "a second off before awdl0 caught up")
    check(p.phase == .keptOff, "phase flickered to \(p.phase)")
    _ = p.update(now: t0.addingTimeInterval(0.3), awdlUp: false, inUse: false)
    check(p.wakeAttempts(now: t0.addingTimeInterval(1)) == 0, "our own off counted as a wake")
    check(p.update(now: t0.addingTimeInterval(10), awdlUp: true, inUse: false) == .down, "a real wake not undone")
    check(p.wakeAttempts(now: t0.addingTimeInterval(10)) == 1, "a real wake not counted")
}

test("smart: an off that didn't take is tried again after it settles") {
    var p = AWDLPolicy(mode: .smart)
    p.active = true
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    check(p.update(now: t0, awdlUp: true, inUse: false) == .down, "not off at the start")
    check(p.update(now: t0.addingTimeInterval(1), awdlUp: true, inUse: false) == nil, "acted before it settled")
    var acted = false
    for s in stride(from: 3.0, through: 25, by: 1) where p.update(now: t0.addingTimeInterval(s), awdlUp: true, inUse: false) == .down {
        acted = true
        break
    }
    check(acted, "never tried again")
}

// MARK: - Sessions (Universal Control's open connections)

test("sessions: a link-local address gives its interface; others none") {
    var a = in6_addr()
    withUnsafeMutableBytes(of: &a) { b in b[0] = 0xfe; b[1] = 0x80; b[2] = 0; b[3] = 14; b[15] = 1 }
    check(AWDLSessions.linkScope(a) == 14, "fe80:e:: not on interface 14")
    var g = in6_addr()
    withUnsafeMutableBytes(of: &g) { b in b[0] = 0x20; b[1] = 0x01; b[3] = 14 }
    check(AWDLSessions.linkScope(g) == 0, "a global address got an interface")
    check(AWDLSessions.count(interfaceIndex: 0) == 0, "counted on no interface")
}

test("sessions: a Universal Control link is the likely feature, after Sidecar") {
    var s = AWDLMonitor.Snapshot(time: Date(), awdlUp: true, llwUp: true, inUse: true, activity: .init())
    check(s.likelyFeature == .nearbyDevices, "no sessions: \(s.likelyFeature)")
    s.sessions = 4
    check(s.likelyFeature == .universalControl, "with sessions: \(s.likelyFeature)")
    s.activity.llwBytes = 5_000_000
    check(s.likelyFeature == .sidecar, "Sidecar's traffic should win: \(s.likelyFeature)")
}

// MARK: - Restoring

test("restore: 5 s after it's no longer needed, back on") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 50
    w.policy.active = false
    w.step()
    check(w.policy.phase == .restoring(at: w.t0.addingTimeInterval(55)), "phase \(w.policy.phase)")
    check(w.run(until: 54).isEmpty, "restored before 5 s")
    let a = w.run(until: 55)
    check(a.count == 1 && a[0].1 == .up, "not restored at 5 s: \(a)")
    check(w.policy.phase == .notManaging && !w.policy.isManaging, "still managing")
}

test("restore: needed again within 5 s → stays off, no restore") {
    var w = World(.alwaysOff)
    w.policy.active = true
    w.step()
    w.now = 50
    w.policy.active = false
    w.step()
    w.now = 53
    w.policy.active = true
    check(w.run(until: 80).isEmpty, "acted after coming back: \(w.actions)")
    check(w.policy.phase == .keptOff, "phase \(w.policy.phase)")
}

test("restore: switching to leave on restores at once") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 20
    w.policy.mode = .leaveOn
    check(w.step() == .up, "not restored at once")
}

test("restore: off before managing started → left off") {
    var w = World(.smart)
    w.up = false
    w.policy.active = true
    check(w.step() == nil, "acted on AWDL that was already off")
    w.policy.active = false
    check(w.run(until: 10).isEmpty, "turned on AWDL that was off before")
}

test("restore: an allowance doesn't outlive the session") {
    var w = World(.alwaysOff)
    w.policy.active = true
    w.step()
    w.policy.allow(now: w.date)
    w.step()
    w.policy.active = false
    _ = w.run(until: 10)
    w.policy.active = true
    w.now = 11
    check(w.step() == .down, "next session started inside an old allowance")
}

test("finish: ends at once and restores") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    check(w.policy.finish(awdlUp: w.up) == .up, "finish didn't restore")
    check(!w.policy.isManaging && w.policy.phase == .notManaging, "still managing")
    check(w.policy.finish(awdlUp: false) == nil, "finish acted while not managing")
}

test("install location: only a copy directly in /Applications, writable, not translocated") {
    check(AWDLInstallLocation.isInstalled(path: "/Applications/Lanscape.app", readOnly: false), "/Applications refused")
    check(!AWDLInstallLocation.isInstalled(path: "/Applications/Lanscape.app", readOnly: true), "read-only volume accepted")
    check(!AWDLInstallLocation.isInstalled(path: "/Applications/Utilities/Lanscape.app", readOnly: false), "subfolder accepted")
    check(!AWDLInstallLocation.isInstalled(path: "/Users/me/Applications/Lanscape.app", readOnly: false), "~/Applications accepted")
    check(!AWDLInstallLocation.isInstalled(path: "/Volumes/Lanscape/Lanscape.app", readOnly: true), "DMG accepted")
    check(!AWDLInstallLocation.isInstalled(path: "/Users/me/Downloads/Lanscape.app", readOnly: false), "Downloads accepted")
    check(!AWDLInstallLocation.isInstalled(path: "/private/var/folders/x/T/AppTranslocation/ABC/d/Lanscape.app", readOnly: true), "translocated accepted")
    check(!AWDLInstallLocation.isInstalled(URL(fileURLWithPath: "/tmp/Nowhere.app")), "a missing app in /tmp accepted")
    let client = AWDLHelperClient(label: "com.example.none", bundle: URL(fileURLWithPath: "/tmp/Nowhere.app"))
    check(!client.installed && client.status == .notRegistered, "a copy outside /Applications asked macOS")
    check((try? client.register()) == nil, "a copy outside /Applications registered")
}

print("\(checks - failures)/\(checks) checks passed")
exit(failures == 0 ? 0 : 1)
