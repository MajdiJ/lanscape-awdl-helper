// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

// awdl-helper: the root half. A launchd daemon (registered by the app with SMAppService) that turns
// awdl0 down or up for one app only, and nothing else.
//
//   awdl-helper --service <mach service name> --requirement '<code signing requirement>'
//
// Both come from the daemon's plist, which sits inside the app bundle and is sealed by the app's
// signature. The requirement names the app's team and bundle id, e.g.
//   anchor apple generic and certificate leaf[subject.OU] = "TEAMID" and identifier "com.example.app"
// so only that app, signed by that team, can connect. Without a requirement the helper refuses to run.
//
// Safety switch: a connection that turned AWDL off and goes away (the app quit, crashed, or closed it)
// gets AWDL turned back on, unless another live connection still wants it off.
// With nobody connected for a while, it exits; launchd starts it again on the next connection.

#if canImport(AWDLHelperProtocol)
import AWDLHelperProtocol  // a separate module in the package; the same file when compiled into an app's module
#endif
import Foundation
import os

let log = Logger(subsystem: "awdl-helper", category: "helper")
let interfaceName = "awdl0"
let idleExit: TimeInterval = 300

// MARK: - Arguments

func argument(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

guard let service = argument("--service") ?? ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"],
      !service.isEmpty else {
    log.error("no --service given; exiting")
    exit(78)  // EX_CONFIG
}
guard let requirement = argument("--requirement"), !requirement.isEmpty else {
    log.error("no --requirement given; refusing to run without one")
    exit(78)
}
if !requirement.contains("certificate leaf[subject.OU]") {
    // An identifier alone can be copied by anyone who signs their own code (ad hoc). Fine for a
    // development build on one Mac, never for a release.
    log.warning("the requirement names no team: any code signed with that identifier could connect")
}

// MARK: - awdl0

/// Runs `/sbin/ifconfig awdl0 up|down`. Fixed path and arguments: nothing from the caller goes in.
func ifconfig(up: Bool) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
    p.arguments = [interfaceName, up ? "up" : "down"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return "couldn't run ifconfig: \(error.localizedDescription)" }
    p.waitUntilExit()
    return p.terminationStatus == 0 ? nil : "ifconfig exited with \(p.terminationStatus)"
}

func awdlIsUp() -> Bool {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return false }
    defer { freeifaddrs(list) }
    for p in sequence(first: first, next: { $0.pointee.ifa_next })
    where String(cString: p.pointee.ifa_name) == interfaceName && Int32(p.pointee.ifa_flags) & IFF_UP != 0 {
        return true
    }
    return false
}

// MARK: - Connections

/// Everything below runs on this queue: XPC calls arrive on queues of their own.
let queue = DispatchQueue(label: "awdl-helper")

final class Session: NSObject, AWDLHelperProtocol {
    let pid: pid_t
    /// This connection's last request was "down" and it worked.
    var wantsOff = false

    init(pid: pid_t) { self.pid = pid }

    func setAWDL(up: Bool, reply: @escaping (String?) -> Void) {
        queue.async {
            let problem = ifconfig(up: up)
            if problem == nil { self.wantsOff = !up }
            log.info("pid \(self.pid): AWDL \(up ? "up" : "down", privacy: .public) \(problem ?? "ok", privacy: .public)")
            reply(problem)
        }
    }

    func awdlState(reply: @escaping (Bool) -> Void) { queue.async { reply(awdlIsUp()) } }
    func version(reply: @escaping (String) -> Void) { reply(AWDLHelperInfo.version) }
}

final class Listener: NSObject, NSXPCListenerDelegate {
    private var sessions: [ObjectIdentifier: Session] = [:]
    private var idleTimer: DispatchWorkItem?

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The requirement was set on the listener, so a connection that got this far passed it.
        let session = Session(pid: connection.processIdentifier)
        let key = ObjectIdentifier(session)
        connection.exportedInterface = AWDLHelperInfo.interface()
        connection.exportedObject = session
        connection.invalidationHandler = { [weak self] in queue.async { self?.ended(key) } }
        connection.interruptionHandler = { [weak self] in queue.async { self?.ended(key) } }
        queue.sync {
            sessions[key] = session
            idleTimer?.cancel()
            idleTimer = nil
        }
        log.info("accepted pid \(session.pid)")
        connection.resume()
        return true
    }

    /// On `queue`.
    private func ended(_ key: ObjectIdentifier) {
        guard let session = sessions.removeValue(forKey: key) else { return }
        log.info("pid \(session.pid) went away")
        if session.wantsOff && !sessions.values.contains(where: \.wantsOff) && !awdlIsUp() {
            let problem = ifconfig(up: true)
            log.info("safety switch: AWDL back up \(problem ?? "ok", privacy: .public)")
        }
        if sessions.isEmpty { scheduleIdleExit() }
    }

    /// On `queue`.
    func scheduleIdleExit() {
        idleTimer?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.sessions.isEmpty else { return }
            log.info("idle; exiting")
            exit(0)
        }
        idleTimer = item
        queue.asyncAfter(deadline: .now() + idleExit, execute: item)
    }
}

let listener = NSXPCListener(machServiceName: service)
listener.setConnectionCodeSigningRequirement(requirement)
let delegate = Listener()
listener.delegate = delegate
listener.resume()
queue.async { delegate.scheduleIdleExit() }
log.info("started as uid \(getuid()) for \(service, privacy: .public), version \(AWDLHelperInfo.version, privacy: .public)")
dispatchMain()
