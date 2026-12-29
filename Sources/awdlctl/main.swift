// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

// awdlctl: an example of embedding AWDLKit, and the test bed. It must run from inside its app bundle
// (scripts/make-test-app.sh builds AWDLCtl.app), because SMAppService finds the daemon's plist there.
//
//   awdlctl status                       interfaces, the helper's status and version
//   awdlctl register | unregister        the daemon (the first time: allow it in Login Items)
//   awdlctl login-items                  open System Settings › Login Items
//   awdlctl monitor [seconds]            up/down events and traffic, no helper needed
//   awdlctl down [seconds]               AWDL off, held until the time is up or Ctrl-C; then exits and
//                                        the helper's safety switch turns it back on
//   awdlctl up                           AWDL on
//   awdlctl run smart|always-off [seconds] [--allow-after N]
//                                        the policy, active for that long (default 60 s), then restores

import AWDLKit
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let label = (Bundle.main.object(forInfoDictionaryKey: "AWDLHelperLabel") as? String)
    ?? ((Bundle.main.bundleIdentifier ?? "com.example.awdlctl") + ".awdl-helper")
// A test bed: it registers from wherever AWDLCtl.app is. Keep one copy of it, or macOS can lose track of
// which copy owns the helper (AWDLInstallLocation).
// Before registering, the client checks that the helper (signed with --identifier <label>) and the app
// carry awdlctl's own certificate. A real app leaves out allowAdHoc; awdlctl allows an ad-hoc build
// (scripts/make-test-app.sh -), which works on this Mac only.
let signature = AWDLHelperSignature.sameCertificate(
    executable: Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/awdl-helper"),
    identifier: label, bundle: Bundle.main.bundleURL, allowAdHoc: true)
let client = AWDLHelperClient(label: label, anywhere: true, signature: signature)

func stamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f.string(from: Date())
}

func say(_ s: String) { print("\(stamp()) \(s)") }

func seconds(at index: Int, default value: Double) -> Double {
    index < args.count ? Double(args[index]) ?? value : value
}

func onInterrupt(_ handler: @escaping () -> Void) -> DispatchSourceSignal {
    signal(SIGINT, SIG_IGN)
    let s = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    s.setEventHandler(handler: handler)
    s.resume()
    return s
}

func describe(_ phase: AWDLPolicy.Phase) -> String {
    switch phase {
    case .notManaging: "not managing"
    case .keptOff: "kept off"
    case .inUse: "on: in use"
    case .onIdle(let at): "on: idle, off in \(Int(at.timeIntervalSinceNow.rounded())) s"
    case .allowed(let until): "allowed for \(Int(until.timeIntervalSinceNow.rounded())) s"
    case .restoring(let at): "restoring in \(Int(at.timeIntervalSinceNow.rounded())) s"
    }
}

/// Runs the policy against the real interfaces and the helper.
final class Runner {
    var policy: AWDLPolicy
    let monitor = AWDLMonitor()
    var lastPhase: AWDLPolicy.Phase?
    var busy = false
    var signalSource: DispatchSourceSignal?

    init(mode: AWDLMode) { policy = AWDLPolicy(mode: mode) }

    func start(for duration: Double, allowAfter: Double?) {
        policy.active = true
        monitor.onUpdate = { [unowned self] snapshot, reason in
            if reason == .interfaceChanged {
                say("awdl0 \(snapshot.awdlUp == true ? "UP" : "DOWN")  llw0 \(snapshot.llwUp == true ? "UP" : "DOWN")")
            } else if snapshot.activity.activeSeconds > 0 {
                let a = snapshot.activity
                say("traffic: active \(a.activeSeconds)/10 s, awdl0 \(a.awdlBytes) B, llw0 \(a.llwBytes) B, in use \(snapshot.inUse), UC links \(snapshot.sessions) (\(snapshot.likelyFeature.rawValue))")
            }
            step(snapshot)
        }
        monitor.start()
        if let allowAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + allowAfter) { [unowned self] in
                say("allow for \(Int(policy.timing.allowFor)) s")
                policy.allow(now: Date())
                step(monitor.snapshot)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [unowned self] in
            say("no longer needed")
            policy.active = false
        }
        signalSource = onInterrupt { [unowned self] in
            say("interrupted: restoring now")
            policy.mode = .leaveOn
            step(monitor.snapshot)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { exit(0) }
        }
    }

    func step(_ snapshot: AWDLMonitor.Snapshot) {
        let action = policy.update(now: Date(), awdlUp: snapshot.awdlUp == true, inUse: snapshot.inUse, busy: snapshot.busy,
                                   linked: snapshot.sessions > 0)
        if policy.phase != lastPhase {
            say("phase: \(describe(policy.phase))")
            lastPhase = policy.phase
        }
        if policy.retrying(now: Date()) { say("something keeps asking for AWDL (\(policy.wakeAttempts(now: Date())) wakes)") }
        if let action { perform(action) }
        if !policy.isManaging && !policy.active && policy.phase == .notManaging {
            say("done")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
        }
    }

    func perform(_ action: AWDLAction) {
        let started = Date()
        Task {
            do {
                try await client.setAWDL(up: action == .up)
                say("AWDL \(action == .up ? "up" : "down") in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            } catch {
                say("AWDL \(action == .up ? "up" : "down") failed: \(error)")
            }
        }
    }
}

var runner: Runner?
var keep: [AnyObject] = []

switch args.first ?? "status" {
case "status":
    let r = AWDLInterfaces.read()
    for name in [AWDLInterfaces.awdl, AWDLInterfaces.llw] {
        print("\(name): \(r[name].map { $0.up ? "UP" : "DOWN" } ?? "none")")
    }
    print("helper \(label): \(AWDLHelperClient.describe(client.status))")
    if client.status == .enabled {
        do { print("helper version \(try await client.version())") } catch { print("helper: \(error)") }
    }
    exit(0)

case "register":
    do {
        let status = try client.register()
        print("status \(AWDLHelperClient.describe(status))")
        if status == .requiresApproval {
            print("Allow it in System Settings › General › Login Items & Extensions (opening it now).")
            AWDLHelperClient.openLoginItems()
        }
    } catch { print("register failed: \(error); status \(AWDLHelperClient.describe(client.status))") }
    exit(0)

case "unregister":
    do { try await client.unregister(); print("unregistered; status \(AWDLHelperClient.describe(client.status))") }
    catch { print("unregister failed: \(error)") }
    exit(0)

case "login-items":
    AWDLHelperClient.openLoginItems()
    exit(0)

case "up":
    do { try await client.setAWDL(up: true); print("AWDL up") } catch { print("\(error)") }
    client.disconnect()
    exit(0)

case "down":
    let hold = seconds(at: 1, default: .infinity)
    do { try await client.setAWDL(up: false); say("AWDL down") } catch { print("\(error)"); exit(1) }
    keep.append(onInterrupt { say("interrupted: closing (the helper turns AWDL back on)"); client.disconnect(); exit(0) })
    if hold.isFinite {
        DispatchQueue.main.asyncAfter(deadline: .now() + hold) {
            say("time's up: closing (the helper turns AWDL back on)")
            client.disconnect()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
        }
    }

case "monitor":
    let duration = seconds(at: 1, default: 3600)
    let m = AWDLMonitor()
    var wasInUse = false
    m.onUpdate = { s, reason in
        if reason == .interfaceChanged {
            say("EVENT awdl0 \(s.awdlUp == true ? "UP" : "DOWN") llw0 \(s.llwUp == true ? "UP" : "DOWN")")
        } else if s.activity.activeSeconds > 0 || s.inUse != wasInUse {
            say("active \(s.activity.activeSeconds)/10 s  awdl0 \(s.activity.awdlBytes) B  llw0 \(s.activity.llwBytes) B  in use \(s.inUse), UC links \(s.sessions) (\(s.likelyFeature.rawValue))")
        }
        wasInUse = s.inUse
    }
    m.start()
    keep.append(m)
    say("monitoring for \(Int(duration)) s (awdl0 \(m.snapshot.awdlUp == true ? "UP" : "DOWN"))")
    DispatchQueue.main.asyncAfter(deadline: .now() + duration) { exit(0) }

case "run":
    guard args.count >= 2, let mode = ["smart": AWDLMode.smart, "always-off": .alwaysOff][args[1]] else {
        print("usage: awdlctl run smart|always-off [seconds] [--allow-after N]")
        exit(64)
    }
    let duration = seconds(at: 2, default: 60)
    let allowAfter = args.firstIndex(of: "--allow-after").flatMap { $0 + 1 < args.count ? Double(args[$0 + 1]) : nil }
    let r = Runner(mode: mode)
    runner = r
    say("running \(args[1]) for \(Int(duration)) s")
    r.start(for: duration, allowAfter: allowAfter)

default:
    print("usage: awdlctl status | register | unregister | login-items | monitor [s] | down [s] | up | run smart|always-off [s] [--allow-after N]")
    exit(64)
}

dispatchMain()
