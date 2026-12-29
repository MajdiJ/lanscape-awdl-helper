// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

// Checks for AWDLPolicy and UsageTracker, driven by a made-up clock. `swift run awdlkit-selftest`
// (the Command Line Tools have no XCTest). Exits 1 if any check fails.

import AWDLHelperProtocol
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
    /// nil: as `inUse` (the policy's default).
    var busy: Bool?
    var linked = false
    var actions: [(TimeInterval, AWDLAction)] = []

    init(_ mode: AWDLMode, timing: AWDLPolicy.Timing = .init()) { policy = AWDLPolicy(mode: mode, timing: timing) }

    var date: Date { t0.addingTimeInterval(now) }

    /// One update; an action is carried out at once (like the helper would).
    @discardableResult
    mutating func step() -> AWDLAction? {
        let a = policy.update(now: date, awdlUp: up, inUse: inUse, busy: busy, linked: linked)
        if let a {
            actions.append((now, a))
            up = a == .up
            _ = policy.update(now: date, awdlUp: up, inUse: inUse, busy: busy, linked: linked)  // the interface event that follows
        }
        return a
    }

    /// Steps once a second until `until` (inclusive); returns the actions taken meanwhile.
    @discardableResult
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

test("smart: woken by macOS and never used → off after 8 s, not before") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 100
    w.macOSWakes()
    check(w.run(until: 107).isEmpty, "turned off before 8 s")
    let a = w.run(until: 108)
    check(a.count == 1 && a[0].1 == .down && a[0].0 == 108, "not off at 8 s: \(a)")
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

test("smart: background traffic as managing starts doesn't keep it on; a transfer does") {
    var w = World(.smart)
    (w.inUse, w.busy) = (true, false)
    w.policy.active = true
    check(w.step() == .down, "background traffic kept AWDL on at the start")
    w = World(.smart)
    (w.inUse, w.busy) = (true, true)
    w.policy.active = true
    check(w.step() == nil && w.run(until: 60).isEmpty, "cut a transfer under way at the start")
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
    check(w.run(until: 317).isEmpty, "paused before the idle wait after the allowance")
    let a = w.run(until: 318)
    check(a.count == 1 && a[0].1 == .down, "not paused 8 s after the allowance: \(a)")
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

// MARK: - Smart: something that only keeps looking

/// Smart, managing, AWDL off, then woken at 100 s by something that looks for a device and does no more.
func looking() -> World {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 100
    w.inUse = true
    w.busy = false
    w.macOSWakes()
    return w
}

test("smart: something that only keeps looking is cut after 90 s, then kept off for a minute") {
    var w = looking()
    check(w.run(until: 189).isEmpty, "cut before 90 s")
    let a = w.run(until: 190)
    check(a.count == 1 && a[0].1 == .down && w.policy.isQuiet(now: w.date), "not cut at 90 s: \(a)")
    w.now = 200
    w.macOSWakes()
    check(!w.up && w.policy.phase == .keptOff, "a wake in the quiet time stayed on")
    w.now = 250
    check(!w.policy.isQuiet(now: w.date), "still quiet after a minute")
}

test("smart: still looking after the quiet time → 30 s, then longer quiet times") {
    var w = looking()
    w.run(until: 190)
    var quiet: [TimeInterval] = []
    for _ in 0..<3 {
        while w.policy.isQuiet(now: w.date) { w.now += 1 }
        let start = w.now
        w.macOSWakes()
        check(w.run(until: start + 29).isEmpty, "cut before 30 s")
        check(w.run(until: start + 30).count == 1, "not cut at 30 s")
        var end = w.date
        while w.policy.isQuiet(now: end) { end += 1 }
        quiet.append(end.timeIntervalSince(w.date))
    }
    check(quiet == [120, 300, 300], "quiet times \(quiet)")
}

test("smart: looking again and again, a minute at a time, is cut too") {
    var w = looking()
    while w.now < 189 {
        w.inUse = Int(w.now) % 62 < 60
        w.now += 1
        w.step()
    }
    w.inUse = true
    check(w.run(until: 192).count == 1, "relinking kept AWDL on")
}

test("smart: real use is never cut, and a transfer after looking gets through") {
    var w = looking()
    w.run(until: 180)
    w.busy = true
    check(w.run(until: 2000).isEmpty, "cut while in real use")
    w.busy = false
    check(w.run(until: 2089).isEmpty, "cut before 90 s after real use")
    check(w.run(until: 2090).count == 1, "not cut 90 s after real use")
}

test("smart: Allow ends the quiet time; it's forgotten 10 minutes on; a new session starts afresh") {
    var w = looking()
    w.run(until: 190)
    w.policy.allow(now: w.date)
    check(w.step() == .up && !w.policy.isQuiet(now: w.date), "Allow didn't end the quiet time")
    w = looking()
    w.run(until: 190)
    w.now = 190 + 60 + 600
    w.macOSWakes()
    let start = w.now
    check(w.run(until: start + 89).isEmpty, "an old quiet time still counts")
    w = looking()
    w.run(until: 190)
    w.policy.active = false
    w.run(until: 200)
    w.policy.active = true
    w.step()
    check(!w.policy.isQuiet(now: w.date), "quiet carried over to a new session")
}

test("smart: without `busy`, everything in use is left on (as before)") {
    var w = looking()
    w.busy = nil
    check(w.run(until: 3000).isEmpty, "cut without being told what's busy")
}

/// Smart that doesn't keep links, woken at 100 s; Universal Control links 2 s later.
func linking(keeps: Bool) -> World {
    var w = World(.smart)
    w.policy.keepsLinks = keeps
    w.policy.active = true
    w.busy = false
    w.step()
    w.now = 100
    w.macOSWakes()
    w.run(until: 101)
    w.linked = true
    w.inUse = true
    return w
}

test("smart: a Universal Control link that isn't kept is cut at once, without a quiet time") {
    var w = linking(keeps: false)
    let a = w.run(until: 102)
    check(a.count == 1 && a[0].1 == .down, "not cut: \(a)")
    check(!w.policy.isQuiet(now: w.date), "one link started a quiet time")
    // An AirDrop from another device right after gets through.
    w.linked = false
    w.inUse = false
    w.now = 110
    w.macOSWakes()
    w.now = 113
    w.inUse = true
    check(w.run(until: 160).isEmpty, "an AirDrop after a cut link was cut")
}

test("smart: a link that keeps being made again gets a quiet time") {
    var w = linking(keeps: false)
    w.run(until: 102)
    for t in [108.0, 114] {
        w.now = t
        w.macOSWakes()
        w.step()
        check(!w.up, "a new link stayed on")
    }
    check(w.policy.isQuiet(now: w.date), "no quiet time after three links")
}

test("smart: a link never cuts a transfer or Sidecar; one there from the start is cut") {
    var w = linking(keeps: false)
    w.busy = true
    check(w.run(until: 400).isEmpty, "cut a transfer because of a link")
    w.busy = false
    check(w.run(until: 401).count == 1, "link kept after the transfer")
    w = World(.smart)
    w.policy.keepsLinks = false
    (w.busy, w.linked, w.inUse) = (false, true, true)
    w.policy.active = true
    check(w.step() == .down, "a link from before wasn't cut")
}

test("smart: a link that's kept stays however quiet it is; Allow lets one through either way") {
    var w = linking(keeps: true)
    check(w.run(until: 3000).isEmpty, "a kept link was cut")
    w = linking(keeps: false)
    w.run(until: 102)
    w.policy.allow(now: w.date)
    check(w.step() == .up, "Allow didn't turn it on")
    check(w.run(until: 401).isEmpty, "a link was cut while allowed")
    check(w.run(until: 402).count == 1, "the link was kept after the 5 minutes")
}

test("always off: never quiet") {
    var w = World(.alwaysOff)
    w.policy.active = true
    w.busy = false
    w.inUse = true
    w.step()
    check(w.run(until: 300).isEmpty && !w.policy.isQuiet(now: w.date), "always off went quiet")
}

test("usage: busy is Sidecar or a transfer, not looking") {
    let t = Date(timeIntervalSince1970: 0)
    func tracker(_ bytes: (Int) -> (UInt64, UInt64)) -> UsageTracker {
        var u = UsageTracker()
        for s in 0..<30 { u.record(at: t.addingTimeInterval(Double(s)), awdlBytes: bytes(s).0, llwBytes: bytes(s).1) }
        return u
    }
    let end = t.addingTimeInterval(29)
    check(!tracker { _ in (20_000, 0) }.busy(at: end), "an open picker is busy")
    check(tracker { _ in (300_000, 0) }.busy(at: end), "a transfer isn't busy")
    check(tracker { _ in (0, 500_000) }.busy(at: end), "Sidecar isn't busy")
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

test("install location: near misses") {
    check(!AWDLInstallLocation.isInstalled(path: "/Applications", readOnly: false), "the folder itself accepted")
    check(!AWDLInstallLocation.isInstalled(path: "/ApplicationsOld/Example.app", readOnly: false), "a look-alike folder accepted")
    check(!AWDLInstallLocation.isInstalled(path: "/Volumes/Disk/Applications/Example.app", readOnly: false), "another volume's Applications accepted")
}

// MARK: - More pure logic

test("defaults: the timings and the in-use rule the README describes") {
    let t = AWDLPolicy.Timing()
    check(t.idleGrace == 8 && t.afterUse == 30 && t.minDownInterval == 5, "smart timings \(t)")
    check(t.restoreDelay == 5 && t.allowFor == 300, "restore / allow timings \(t)")
    check(t.retryCount == 3 && t.retryWindow == 30, "retry rule \(t)")
    let r = UsageTracker.Rule()
    check(r.window == 10 && r.activeSeconds == 3, "in-use rule \(r)")
}

test("usage: a custom rule") {
    var u = UsageTracker(rule: .init(window: 5, activeSeconds: 2))
    let t = Date(timeIntervalSince1970: 0)
    for s in 0...3 { u.record(at: t.addingTimeInterval(Double(s)), awdlBytes: s == 0 || s == 3 ? 100 : 0, llwBytes: 0) }
    check(u.inUse(at: t.addingTimeInterval(3)), "2 of 5 s not in use under a 2-of-5 rule")
    for s in 4...5 { u.record(at: t.addingTimeInterval(Double(s)), awdlBytes: 0, llwBytes: 0) }
    check(!u.inUse(at: t.addingTimeInterval(5)), "a second 5 s old still counted")
}

test("usage: feature thresholds, and the peak is one second, not the sum") {
    var u = UsageTracker()
    let t = Date(timeIntervalSince1970: 0)
    u.record(at: t, awdlBytes: 0, llwBytes: 1_000_000)
    check(u.activity(at: t).likelyFeature == .sidecar, "1 MB on llw0 isn't Sidecar")
    u.reset()
    u.record(at: t, awdlBytes: 199_999, llwBytes: 999_999)
    check(u.activity(at: t).likelyFeature == .nearbyDevices, "just under both thresholds: \(u.activity(at: t).likelyFeature)")
    u.reset()
    u.record(at: t, awdlBytes: 200_000, llwBytes: 0)
    check(u.activity(at: t).likelyFeature == .transfer, "200 KB in a second isn't a transfer")
    u.reset()
    u.record(at: t, awdlBytes: 150_000, llwBytes: 0)
    u.record(at: t.addingTimeInterval(1), awdlBytes: 150_000, llwBytes: 0)
    let a = u.activity(at: t.addingTimeInterval(1))
    check(a.awdlBytes == 300_000 && a.awdlPeakPerSecond == 150_000, "sum \(a.awdlBytes), peak \(a.awdlPeakPerSecond)")
    check(a.likelyFeature == .nearbyDevices, "two 150 KB seconds taken for a transfer")
}

test("usage: byte counters without a wrap") {
    let a = AWDLInterfaces.Reading(up: true, bytesIn: 10, bytesOut: 20)
    let b = AWDLInterfaces.Reading(up: true, bytesIn: 110, bytesOut: 70)
    check(b.bytes(since: a) == 150, "difference \(b.bytes(since: a))")
    check(a.bytes(since: a) == 0, "no traffic isn't 0")
}

test("sessions: the whole fe80::/10 range is link-local, with a two-byte scope") {
    func address(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8, _ b3: UInt8) -> in6_addr {
        var a = in6_addr()
        withUnsafeMutableBytes(of: &a) { b in b[0] = b0; b[1] = b1; b[2] = b2; b[3] = b3 }
        return a
    }
    check(AWDLSessions.linkScope(address(0xfe, 0x80, 0x01, 0x02)) == 258, "scope bytes 01 02 aren't interface 258")
    check(AWDLSessions.linkScope(address(0xfe, 0xbf, 0, 7)) == 7, "febf:: isn't link-local")
    check(AWDLSessions.linkScope(address(0xfe, 0xc0, 0, 7)) == 0, "fec0:: (site-local) taken for link-local")
}

test("leave on: never acts, even while active") {
    var w = World(.leaveOn)
    w.policy.active = true
    check(w.step() == nil, "acted in leave on")
    check(w.run(until: 60).isEmpty, "acted in leave on")
    check(!w.policy.isManaging && w.policy.phase == .notManaging, "managing in leave on")
}

test("allow and Pause Now do nothing before managing starts") {
    var w = World(.smart)
    w.policy.allow(now: w.date)
    w.policy.pauseNow()
    w.policy.active = true
    check(w.step() == .down, "an allowance from before managing kept AWDL on")
    check(w.policy.phase == .keptOff, "phase \(w.policy.phase)")
}

test("always off: wakes during an allowance aren't counted as retries") {
    var w = World(.alwaysOff)
    w.policy.active = true
    w.step()
    w.now = 10
    w.policy.allow(now: w.date)
    w.step()
    for s in [11.0, 13, 15, 17] {
        w.now = s
        w.up = false
        w.step()
        w.now = s + 1
        w.up = true
        check(w.step() == nil, "acted during an allowance")
    }
    check(w.policy.wakeAttempts(now: w.date) == 0, "wakes during an allowance counted")
}

test("always off: off before managing started → a wake is undone, and left off after") {
    var w = World(.alwaysOff)
    w.up = false
    w.policy.active = true
    check(w.step() == nil, "acted on AWDL that was already off")
    w.now = 10
    w.macOSWakes()
    check(w.actions.count == 1 && w.actions[0].1 == .down, "wake not undone: \(w.actions)")
    w.policy.active = false
    check(w.run(until: 30).isEmpty, "turned on AWDL that was off before managing")
    check(!w.policy.isManaging, "still managing")
}

test("mode change: smart → always off undoes an in-use wake at once") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 100
    w.inUse = true
    w.macOSWakes()
    check(w.policy.phase == .inUse, "phase \(w.policy.phase)")
    w.policy.mode = .alwaysOff
    w.now = 101
    check(w.step() == .down, "always off left an in-use AWDL on")
}

test("restore: switching to leave on during the restore wait restores at once") {
    var w = World(.smart)
    w.policy.active = true
    w.step()
    w.now = 50
    w.policy.active = false
    w.step()
    w.now = 51
    w.policy.mode = .leaveOn
    check(w.step() == .up, "waited out the delay after switching to leave on")
    check(!w.policy.isManaging, "still managing")
}

test("helper client: status names and error text") {
    check(AWDLHelperClient.describe(.enabled) == "enabled", "enabled")
    check(AWDLHelperClient.describe(.requiresApproval) == "requiresApproval", "requiresApproval")
    check(AWDLHelperError.notEnabled("requiresApproval").description.contains("requiresApproval"), "status missing from the error")
    check(AWDLHelperError.helper("ifconfig exited with 1").description.contains("ifconfig exited with 1"), "the helper's message missing")
}

// MARK: - Signing requirements (audit: the helper checked before registering; the helper's own requirement)

test("requirements: the client requirement the helper builds") {
    check(AWDLRequirement.client(team: "ABCDE12345", bundleID: "com.example.app")
          == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\" and identifier \"com.example.app\"",
          "team requirement not in the format build scripts write")
    check(AWDLRequirement.client(team: nil, bundleID: "dev.lanscape.app.dev") == "identifier \"dev.lanscape.app.dev\"",
          "ad-hoc requirement")
    check(AWDLRequirement.client(team: "abcde12345", bundleID: "com.example.app") == nil, "lower-case team accepted")
    check(AWDLRequirement.client(team: "ABCDE1234", bundleID: "com.example.app") == nil, "9-character team accepted")
    check(AWDLRequirement.client(team: "ABCDE12345", bundleID: "x\" or identifier \"y") == nil, "quote in bundle id accepted")
    check(AWDLRequirement.client(team: "ABCDE12345", bundleID: "") == nil, "empty bundle id accepted")
    check(AWDLRequirement.client(team: "ABCDE12345", bundleID: "a b") == nil, "space in bundle id accepted")
}

test("requirements: the team the app around the helper must be signed by") {
    check(AWDLRequirement.team("ABCDE12345") == "anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\"",
          "team requirement")
    check(AWDLRequirement.client(team: "ABCDE12345", bundleID: "com.example.app")?
            .hasPrefix(AWDLRequirement.team("ABCDE12345")! + " and ") == true, "not the client requirement's team part")
    check(AWDLRequirement.team("abcde12345") == nil, "lower-case team accepted")
    check(AWDLRequirement.team("ABCDE12345\" or anchor apple") == nil, "quote in team accepted")
    check(AWDLRequirement.team("") == nil, "empty team accepted")
}

test("requirements: same certificate, for the helper file") {
    let hash = Array(0..<20).map { UInt8($0 * 13) }
    check(AWDLRequirement.sameCertificate(identifier: "lanscape-awdl-helper", leafSHA1: hash)
          == "identifier \"lanscape-awdl-helper\" and certificate leaf = H\"000D1A2734414E5B6875828F9CA9B6C3D0DDEAF7\"",
          "same-certificate requirement: \(AWDLRequirement.sameCertificate(identifier: "lanscape-awdl-helper", leafSHA1: hash) ?? "nil")")
    check(AWDLRequirement.sameCertificate(identifier: "x", leafSHA1: Array(hash.prefix(19))) == nil, "short hash accepted")
    check(AWDLRequirement.sameCertificate(identifier: "x\"", leafSHA1: hash) == nil, "quote in identifier accepted")
}

test("requirements: the app around the helper") {
    check(AWDLRequirement.appBundle(forHelperAt: "/Applications/Lanscape Dev.app/Contents/MacOS/lanscape-awdl-helper")
          == "/Applications/Lanscape Dev.app", "app bundle")
    check(AWDLRequirement.appBundle(forHelperAt: "/Applications/X.app/Contents/MacOS/../MacOS/h") == "/Applications/X.app", "dot-dot")
    check(AWDLRequirement.appBundle(forHelperAt: "/usr/local/bin/awdl-helper") == nil, "outside a bundle")
    check(AWDLRequirement.appBundle(forHelperAt: "/Applications/X/Contents/MacOS/h") == nil, "folder not ending in .app")
    check(AWDLRequirement.appBundle(forHelperAt: "/X.app/Contents/Resources/h") == nil, "not in MacOS")
    check(AWDLRequirement.appBundle(forHelperAt: "h") == nil, "bare name")
}

test("requirements: the helper's decision about --requirement") {
    let built = AWDLRequirement.client(team: "ABCDE12345", bundleID: "com.example.app")!
    check(AWDLRequirement.decide(given: nil, team: "ABCDE12345", bundleID: "com.example.app", allowNoTeam: false) == .use(built),
          "no --requirement: build it")
    check(AWDLRequirement.decide(given: built, team: "ABCDE12345", bundleID: "com.example.app", allowNoTeam: false) == .use(built),
          "matching --requirement refused")
    let loose = "identifier \"com.example.app\""
    check(AWDLRequirement.decide(given: loose, team: "ABCDE12345", bundleID: "com.example.app", allowNoTeam: false)
          == .mismatch(given: loose, expected: built), "a looser --requirement accepted")
    check(AWDLRequirement.decide(given: "anchor apple generic and certificate leaf[subject.OU] = \"ZZZZZ99999\" and identifier \"com.example.app\"",
                                 team: "ABCDE12345", bundleID: "com.example.app", allowNoTeam: true) != .use(built),
          "another team's --requirement accepted")
    check(AWDLRequirement.decide(given: nil, team: nil, bundleID: "com.example.app", allowNoTeam: false) == .noTeam,
          "no team accepted outside development")
    check(AWDLRequirement.decide(given: loose, team: nil, bundleID: "com.example.app", allowNoTeam: true) == .use(loose),
          "development build without a team")
    check(AWDLRequirement.decide(given: nil, team: "ABCDE12345", bundleID: "bad id", allowNoTeam: false) == .invalid,
          "bad bundle id")
    check(AWDLRequirement.decide(given: nil, team: "not a team", bundleID: "com.example.app", allowNoTeam: true) == .invalid,
          "bad team")
}

test("signature: checking real files (this test, signed ad hoc by the linker)") {
    guard let me = Bundle.main.executableURL else { return check(false, "no executable URL") }
    func error(_ s: AWDLHelperSignature) -> AWDLHelperError? {
        do { try s.verify(); return nil } catch let e as AWDLHelperError { return e } catch { return .connection("\(error)") }
    }
    check(error(.sameCertificate(executable: me, identifier: "x", bundle: nil)) == .adHoc,
          "an ad-hoc app passed without allowAdHoc")
    check(error(.sameCertificate(executable: me, identifier: "x", bundle: nil, allowAdHoc: true)) == nil,
          "a valid ad-hoc file failed with allowAdHoc: \(String(describing: error(.sameCertificate(executable: me, identifier: "x", bundle: nil, allowAdHoc: true))))")
    if case .damaged? = error(AWDLHelperSignature(executable: me, requirement: "identifier \"definitely.not.this\"")) {} else {
        check(false, "a file not meeting the requirement passed")
    }
    if case .damaged? = error(AWDLHelperSignature(executable: me, requirement: "certificate leaf = H\"0000000000000000000000000000000000000000\"")) {} else {
        check(false, "an ad-hoc file passed a certificate requirement")
    }
    let missing = URL(fileURLWithPath: "/nonexistent/awdl-helper")
    if case .damaged? = error(.sameCertificate(executable: missing, identifier: "x", bundle: nil, allowAdHoc: true)) {} else {
        check(false, "a missing helper passed")
    }
    // A copy with one byte of its code changed: its pages no longer match the signature.
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("awdlkit-selftest-\(getpid())")
    defer { try? FileManager.default.removeItem(at: dir) }
    do {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let copy = dir.appendingPathComponent("helper")
        var bytes = try Data(contentsOf: me)
        check(error(.sameCertificate(executable: me, identifier: "x", bundle: nil, allowAdHoc: true)) == nil, "the original")
        bytes[0x4100] ^= 0xFF  // inside __TEXT, past the header
        try bytes.write(to: copy)
        if case .damaged? = error(.sameCertificate(executable: copy, identifier: "x", bundle: nil, allowAdHoc: true)) {} else {
            check(false, "a changed copy passed")
        }
    } catch {
        check(false, "couldn't make the changed copy: \(error)")
    }
    check(AWDLHelperError.damaged("why").description.contains("why"), "damaged's reason missing")
    check(AWDLHelperError.adHoc.description.contains("ad hoc"), "adHoc's text")
}

// MARK: - The helper's command runner (its ifconfig, run here with harmless programs)

test("command: exit status, a missing program, and a run past its limit is killed and reaped") {
    check(AWDLCommand.run(["/usr/bin/true"], limit: 5, killAfter: 0.5) == .ok, "true")
    check(AWDLCommand.run(["/usr/bin/false"], limit: 5, killAfter: 0.5) == .failed("false exited with 1"), "false")
    if case .failed(let why) = AWDLCommand.run(["/nonexistent/ifconfig"], limit: 5, killAfter: 0.5) {
        check(why.hasPrefix("couldn't run ifconfig"), "missing program: \(why)")
    } else { check(false, "a missing program ran") }
    let start = Date()
    check(AWDLCommand.run(["/bin/sleep", "10"], limit: 0.2, killAfter: 0.5) == .failed("sleep didn't finish within 0.2 s"),
          "a run past its limit, stopped by SIGTERM")
    // Ignores SIGTERM, so it takes the SIGKILL; reaped either way, so it's .failed, not .unsure.
    check(AWDLCommand.run(["/bin/sh", "-c", "trap '' TERM; while :; do :; done"], limit: 0.2, killAfter: 0.3)
          == .failed("sh didn't finish within 0.2 s"), "a run that ignores SIGTERM")
    check(Date().timeIntervalSince(start) < 2, "the kills took too long")
    var status: Int32 = 0
    check(waitpid(-1, &status, WNOHANG) == -1 && errno == ECHILD, "a child left unreaped")
}

// MARK: - The helper's bookkeeping and safety switch (a fake ifconfig)

/// A fake awdl0 and ifconfig: each run's result is queued up front (`.ok` once the queue is empty), and
/// `changes` says whether a failed or unsure run still changed the interface.
final class FakeAWDL {
    var up = true
    var results: [AWDLCommandResult] = []
    var changes = false
    var runs: [Bool] = []
    var limits: [TimeInterval] = []
    lazy var state = AWDLHelperState(run: { [unowned self] up, limit in
        self.runs.append(up)
        self.limits.append(limit)
        let r = self.results.isEmpty ? .ok : self.results.removeFirst()
        if r == .ok || self.changes { self.up = up }
        return r
    }, isUp: { [unowned self] in self.up })

    /// A counted connection.
    func connect(_ pid: Int32) -> AWDLHelperState.Connection {
        let c = AWDLHelperState.Connection(pid: pid)
        state.start(c)
        return c
    }
}

test("helper state: a down that times out after turning AWDL off is still owed the safety switch") {
    let w = FakeAWDL()
    let a = w.connect(1)
    w.results = [.unsure("timed out")]
    w.changes = true
    check(w.state.set(a, up: false) == "timed out", "the problem isn't passed on")
    check(a.wantsOff, "a down that may have worked isn't owed the safety switch")
    w.state.close(a)
    check(w.state.tick() == .done && w.up, "AWDL not back up when the connection went away")
    check(w.state.owed && !w.state.idle, "dropped while the down is still running")
    w.state.commandEnded(up: false)
    check(w.state.tick() == .notNeeded && w.state.idle, "not over once the down ended with AWDL up")
}

test("helper state: a down that failed and changed nothing isn't owed anything") {
    let w = FakeAWDL()
    let a = w.connect(1)
    w.results = [.failed("exited with 1")]
    _ = w.state.set(a, up: false)
    check(!a.wantsOff && w.up, "owed a safety switch for nothing")
    w.state.close(a)
    check(!w.state.owed && w.runs == [false] && w.state.idle, "owed after closing: \(w.runs)")
}

test("helper state: up and down, and the switch waits for the last connection that wants it off") {
    let w = FakeAWDL()
    let a = w.connect(1), b = w.connect(2)
    check(w.state.set(a, up: false) == nil && a.wantsOff && !w.up, "down")
    check(w.state.set(b, up: false) == nil, "second down")
    w.state.close(a)
    check(w.state.tick() == .notNeeded && !w.up && !w.state.owed, "AWDL back up while another connection wants it off")
    check(w.state.set(b, up: true) == nil && !b.wantsOff && w.up && !w.state.owed, "up")
    w.state.close(b)
    check(!w.state.owed && w.state.idle, "owed after an up")
}

test("helper state: calls after the connection closed run nothing and don't count it") {
    let w = FakeAWDL()
    let a = w.connect(1)
    w.state.close(a)
    check(a.closed, "not marked closed")
    check(w.state.set(a, up: false) != nil && w.state.set(a, up: true) != nil, "a late call was accepted")
    check(w.runs.isEmpty && w.up && !w.state.owed, "a late call ran ifconfig or owed something: \(w.runs)")
    check(!w.state.start(a) && !w.state.counts(a) && w.state.idle, "a late call counted the connection")
    let b = AWDLHelperState.Connection(pid: 2)  // closed before it ever made a call
    w.state.close(b)
    check(!w.state.start(b) && w.state.set(b, up: false) != nil && w.runs.isEmpty, "its late call ran ifconfig")
}

test("helper state: a failed safety switch is tried on each tick, \(AWDLHelperState.restoreTries) times, then given up") {
    let w = FakeAWDL()
    let a = w.connect(1)
    _ = w.state.set(a, up: false)
    w.results = [.failed("busy"), .failed("busy"), .failed("busy")]
    w.state.close(a)
    check(w.state.tick() == .failed("busy", gaveUp: false) && !w.state.idle, "first failure")
    check(w.state.tick() == .failed("busy", gaveUp: false), "second failure")
    check(w.state.tick() == .failed("busy", gaveUp: true), "not given up after \(AWDLHelperState.restoreTries) failures")
    check(w.state.tick() == .notNeeded && w.state.idle && w.runs == [false, true, true, true], "tried past the limit: \(w.runs)")
    let b = w.connect(2)  // one that works on the second tick
    _ = w.state.set(b, up: false)
    w.results = [.failed("busy")]
    w.state.close(b)
    _ = w.state.tick()
    check(w.state.tick() == .done && w.up && w.state.idle, "a retry that works")
}

test("helper state: a down that lands after the switch started waiting, and never ends, is still undone") {
    let w = FakeAWDL()
    let a = w.connect(1)
    w.results = [.unsure("stuck")]
    _ = w.state.set(a, up: false)
    w.state.close(a)
    check(w.state.tick() == .waiting && w.state.owed, "not waiting while the down still runs")
    w.up = false  // it lands; its process never ends
    check(w.state.tick() == .done && w.up, "a down that landed wasn't undone without its process ending")
    check(w.state.tick() == .waiting && !w.state.idle, "stopped watching while the down still runs")
}

test("helper state: a late end and unrelated disconnects don't reset or use up the switch's tries") {
    let w = FakeAWDL()
    let a = w.connect(1)
    let readers = [w.connect(2), w.connect(3)]
    w.results = [.unsure("stuck")]
    _ = w.state.set(a, up: false)
    w.state.close(a)
    w.up = false
    w.results = [.failed("busy")]
    check(w.state.tick() == .failed("busy", gaveUp: false), "first try")
    let left = w.state.restoreTriesLeft, runs = w.runs.count
    w.state.commandEnded(up: false)
    readers.forEach { w.state.close($0) }
    check(w.state.restoreTriesLeft == left && w.runs.count == runs, "tries reset or used: \(w.state.restoreTriesLeft) left, \(w.runs)")
    check(w.state.tick() == .done && w.up && w.state.idle, "the next tick")
    // An up asked for while a switch is owed doesn't hand it fresh tries either.
    let b = w.connect(4), c = w.connect(5)
    _ = w.state.set(b, up: false)
    w.state.close(b)
    w.results = [.failed("busy")]
    _ = w.state.tick()
    let before = w.state.restoreTriesLeft
    _ = w.state.set(c, up: true, waited: 1.7)  // too late to run: owed, nothing more
    check(w.state.restoreTriesLeft == before, "an up reset the tries: \(w.state.restoreTriesLeft)")
}

test("helper state: an up that can't run now (busy, or too many stuck) isn't dropped") {
    let w = FakeAWDL()
    let a = w.connect(1)
    _ = w.state.set(a, up: false)
    check(w.state.set(a, up: true, waited: 1.7) != nil && w.runs == [false], "a busy up ran or was answered ok")
    check(!a.wantsOff && w.state.owed, "a busy up was dropped")
    check(w.state.tick() == .done && w.up && !w.state.owed, "the switch didn't turn it up")
    let b = w.connect(2)
    w.results = [.unsure("stuck"), .unsure("stuck")]
    _ = w.state.set(b, up: false)
    _ = w.state.set(b, up: false)
    w.up = false
    check(w.state.set(b, up: true)?.hasPrefix("ifconfig is stuck") == true && w.runs.count == 4, "a third call run started: \(w.runs)")
    check(w.state.tick() == .done && w.up, "the switch's own run past \(AWDLHelperState.maxStuck) stuck")
}

test("helper state: quit with a down still running keeps the switch going until it lands") {
    let w = FakeAWDL()
    let a = w.connect(1)
    w.results = [.unsure("stuck")]
    _ = w.state.set(a, up: false)
    _ = w.state.set(a, up: true)  // it worked, but the down may still land
    var pauses = 0
    let ticks = w.state.quit(steps: 3, outstanding: { 1 }, pause: { pauses += 1; if pauses == 1 { w.up = false } })
    check(a.closed, "quit left the connection open")
    check(ticks.first == .waiting && ticks.contains(.done) && w.up, "a down landing during quit wasn't undone: \(ticks)")
    check(pauses == 3, "didn't keep watching while the down still runs: \(pauses) pauses")
    // The switch gave up while a down was still running: quit tries again.
    let w3 = FakeAWDL()
    let d = w3.connect(1)
    w3.results = [.unsure("stuck"), .failed("busy"), .failed("busy"), .failed("busy")]
    _ = w3.state.set(d, up: false)
    w3.state.close(d)
    w3.up = false
    for _ in 0..<AWDLHelperState.restoreTries { _ = w3.state.tick() }
    check(!w3.state.owed, "setup: not given up")
    check(w3.state.quit(steps: 0, outstanding: { 1 }, pause: {}) == [.done] && w3.up, "quit didn't try again with a down still running")
    let w2 = FakeAWDL()
    let b = w2.connect(1)
    check(w2.state.quit(steps: 10, outstanding: { 0 }, pause: {}).isEmpty && !w2.state.owed && w2.runs.isEmpty,
          "quit with nothing owed ran ifconfig")
    check(w2.state.set(b, up: false) != nil && w2.runs.isEmpty, "a call after quit ran")
}

test("helper state: on quit a cleanly failed up gets every try, at the full limit") {
    let w = FakeAWDL()
    let a = w.connect(1)
    _ = w.state.set(a, up: false)
    w.results = [.failed("exited with 1"), .failed("didn't finish")]
    var pauses = 0
    let ticks = w.state.quit(steps: 40, outstanding: { 0 }, pause: { pauses += 1 })
    check(ticks == [.failed("exited with 1", gaveUp: false), .failed("didn't finish", gaveUp: false), .done] && w.up,
          "quit stopped after a failed up: \(ticks)")
    check(w.limits.suffix(3).allSatisfy { $0 == AWDLHelperState.ifconfigLimit }, "quit runs not at the full limit: \(w.limits)")
    let w2 = FakeAWDL()  // every try fails: given up, without waiting out the steps
    let b = w2.connect(1)
    _ = w2.state.set(b, up: false)
    w2.results = Array(repeating: .failed("busy"), count: AWDLHelperState.restoreTries)
    pauses = 0
    let all = w2.state.quit(steps: 40, outstanding: { 0 }, pause: { pauses += 1 })
    check(all.count == AWDLHelperState.restoreTries && all.last == .failed("busy", gaveUp: true) && pauses == AWDLHelperState.restoreTries - 1,
          "tries on quit: \(all), \(pauses) pauses")
}

test("helper state: on quit, stuck counts follow the runs really left") {
    let w = FakeAWDL()
    let a = w.connect(1)
    w.results = [.unsure("stuck"), .unsure("stuck")]
    _ = w.state.set(a, up: false)
    _ = w.state.set(a, up: false)
    w.up = false
    w.results = [.unsure("stuck")]  // the quit's own first up gets stuck too: 3 in all
    var looks = 0
    let ticks = w.state.quit(steps: 5, outstanding: { looks += 1; return looks == 1 ? 2 : 0 }, pause: {})
    check(ticks.contains(.done) && w.up, "stale stuck counts kept the switch from running: \(ticks)")
}

test("helper state: a normal switch's last try gets the full limit") {
    let w = FakeAWDL()
    let a = w.connect(1)
    _ = w.state.set(a, up: false)
    w.results = Array(repeating: .failed("slow"), count: AWDLHelperState.restoreTries)
    w.state.close(a)
    for _ in 0..<AWDLHelperState.restoreTries { _ = w.state.tick() }
    check(Array(w.limits.suffix(3)) == [AWDLHelperState.restoreLimit, AWDLHelperState.restoreLimit, AWDLHelperState.ifconfigLimit],
          "limits: \(w.limits)")
}

test("helper state: the time limit leaves room for time spent waiting in line") {
    check(AWDLHelperState.limit(waited: 0) == AWDLHelperState.ifconfigLimit, "no wait")
    check(AWDLHelperState.ifconfigLimit + 2 * AWDLHelperState.killAfter <= AWDLHelperState.callBudget, "budget")
    check(AWDLHelperState.callBudget < 2, "not under the client's 2 s")
    let behindSwitch = AWDLHelperState.restoreLimit + 2 * AWDLHelperState.killAfter
    check(AWDLHelperState.limit(waited: behindSwitch) != nil, "a call behind one safety-switch run can't run")
    check(AWDLHelperState.limit(waited: 1).map { 1 + $0 + 2 * AWDLHelperState.killAfter <= AWDLHelperState.callBudget + 1e-9 } == true,
          "a call that waited 1 s can overrun")
    check(AWDLHelperState.limit(waited: 1.5) == nil, "a call that waited 1.5 s still runs")
}

/// The helper's queue with real runs of `sleep` for ifconfig (every run hits its limit) and awdl0 down,
/// so every safety-switch tick runs too. Calls and ticks go in line as in the helper: a tick runs only
/// with no call waiting. Returns how long `b`'s call took from its arrival.
func lineUp(tickFirst: Bool) -> TimeInterval {
    let s = AWDLHelperState(run: { _, limit in
        AWDLCommand.run(["/bin/sleep", "10"], limit: limit, killAfter: AWDLHelperState.killAfter)
    }, isUp: { false })
    let calls = AWDLCallsWaiting()
    let line = DispatchQueue(label: "selftest-line")
    let a = AWDLHelperState.Connection(pid: 1), b = AWDLHelperState.Connection(pid: 2), gone = AWDLHelperState.Connection(pid: 3)
    var tookB: TimeInterval = 0
    let done = DispatchGroup()
    func call(_ c: AWDLHelperState.Connection) {
        let arrival = DispatchTime.now()
        calls.arrive()
        done.enter()
        line.async {
            let waited = Double(DispatchTime.now().uptimeNanoseconds - arrival.uptimeNanoseconds) / 1e9
            _ = s.set(c, up: true, waited: waited)  // ups: nobody wants it off, so the ticks do run
            if c === b { tookB = Double(DispatchTime.now().uptimeNanoseconds - arrival.uptimeNanoseconds) / 1e9 }
            calls.answered()
            done.leave()
        }
    }
    func tick() { done.enter(); line.async { if s.owed && !calls.any { _ = s.tick() }; done.leave() } }
    line.sync {
        [a, b, gone].forEach { s.start($0) }
        _ = s.set(gone, up: true)  // owes the switch: awdl0 reads down (and this run takes its limit)
    }
    if tickFirst {
        tick()
        usleep(50_000)
        call(b)
    } else {
        call(a)
        tick()  // a disconnect's tick, in line behind a's call
        call(b)
    }
    done.wait()
    return tookB
}

test("command: a call behind a stuck call and a safety-switch tick, or behind a tick, answered within the budget (real runs)") {
    let behindCall = lineUp(tickFirst: false)
    check(behindCall < AWDLHelperState.callBudget + 0.1, "behind a call and a tick: \(behindCall) s")
    let behindTick = lineUp(tickFirst: true)
    check(behindTick < AWDLHelperState.callBudget + 0.1, "behind a tick: \(behindTick) s")
}

test("command: the child gets SIGTERM at its default even when the helper ignores it") {
    signal(SIGTERM, SIG_IGN)
    defer { signal(SIGTERM, SIG_DFL) }
    let start = DispatchTime.now()
    let r = AWDLCommand.run(["/bin/sleep", "10"], limit: 0.2, killAfter: 1)
    let took = Double(DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1e9
    check(r == .failed("sleep didn't finish within 0.2 s"), "result \(r)")
    check(took < 0.8, "it took the SIGKILL (\(took) s): SIGTERM was inherited as ignored")
}

test("command: a child still there after SIGKILL is reaped later, and its end reported") {
    let ended = DispatchSemaphore(value: 0)
    // killAfter 0: no time to die before the last look, so it's very likely left as a straggler.
    let r = AWDLCommand.run(["/bin/sh", "-c", "trap '' TERM; while :; do :; done"], limit: 0.1, killAfter: 0) { ended.signal() }
    if case .unsure = r {
        check(AWDLCommand.outstanding == 1, "not counted as outstanding")
        check(ended.wait(timeout: .now() + 3) == .success, "its end wasn't reported")
        check(AWDLCommand.outstanding == 0 && AWDLCommand.waitOutstanding(within: 0), "still outstanding")
    } else {
        check(r == .failed("sh didn't finish within 0.1 s"), "result \(r)")
    }
    var status: Int32 = 0
    check(waitpid(-1, &status, WNOHANG) == -1 && errno == ECHILD, "a child left unreaped")
}

print("\(checks - failures)/\(checks) checks passed")
exit(failures == 0 ? 0 : 1)
