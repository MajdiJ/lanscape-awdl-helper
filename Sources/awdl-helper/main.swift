// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

// awdl-helper: the root half. A launchd daemon (registered by the app with SMAppService) that turns
// awdl0 down or up for one app only, and nothing else.
//
//   awdl-helper --service <mach service name> [--requirement '<code signing requirement>']
//
// Only one app may connect: the one the helper sits in (<app>.app/Contents/MacOS/<helper>), signed by
// the helper's own team. The helper builds that requirement itself, from its own signature's team and
// the app's bundle id, e.g.
//   anchor apple generic and certificate leaf[subject.OU] = "TEAMID" and identifier "com.example.app"
// It doesn't take it from the daemon's plist: the plist is sealed by the app's signature, which makes a
// change detectable, not impossible. A `--requirement` in the plist is only a cross-check: when it isn't
// the one the helper built, the helper refuses to run. So does a helper signed without a team (ad hoc),
// unless it's built for development (`DEBUG`, or `-D AWDL_HELPER_DEVELOPMENT`), when the identifier alone
// is used (anyone can copy that: never ship it).
//
// Which app: its signing identifier, read from the app bundle's own signature (checked whole, as the
// helper's team), never from its Info.plist, which anyone who can write to the bundle could change.
//
// Safety switch: a connection that turned AWDL off and goes away (the app quit, crashed, or closed it)
// gets AWDL turned back on, unless another live connection still wants it off. So does launchd telling
// the helper to quit (SIGTERM: unregistered, switched off in Login Items) while a connection wants it off.
// A connection counts once its first call arrives (the requirement is checked on its messages), so
// connections that never get through don't keep the helper running.
// With nobody connected for a while, it exits; launchd starts it again on the next connection.

#if canImport(AWDLHelperProtocol)
import AWDLHelperProtocol  // a separate module in the package; the same file when compiled into an app's module
#endif
import Foundation
import Security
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

// MARK: - Who may connect

#if DEBUG || AWDL_HELPER_DEVELOPMENT
let developmentBuild = true
#else
let developmentBuild = false
#endif

/// This helper's own signature: its team (nil when signed ad hoc) and its file. nil when it can't be
/// read, or the running code doesn't match the file on disk.
func ownSignature() -> (team: String?, path: String)? {
    var me: SecCode?
    guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { return nil }
    let validity = SecCodeCheckValidity(me, [], nil)
    guard validity == errSecSuccess || validity == errSecCSUnsigned else { return nil }
    var file: SecStaticCode?
    guard SecCodeCopyStaticCode(me, [], &file) == errSecSuccess, let file else { return nil }
    var url: CFURL?
    guard SecCodeCopyPath(file, [], &url) == errSecSuccess, let path = (url as URL?)?.path else { return nil }
    if validity == errSecCSUnsigned { return (nil, path) }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any] else { return nil }
    return (dict[kSecCodeInfoTeamIdentifier as String] as? String, path)
}

/// The signing identifier of the app bundle at `app`, from its signature: the whole bundle, nested code
/// included, checked strictly and required to be signed by `team`. With no team (a development build
/// only) its Info.plist's bundle id, as long as that isn't a link. nil when it doesn't pass.
func appIdentifier(app: String, team: String?) -> String? {
    guard let team else {
        let plist = app + "/Contents/Info.plist"
        var st = stat()
        guard lstat(plist, &st) == 0, st.st_mode & S_IFMT == S_IFREG,
              let info = NSDictionary(contentsOfFile: plist) else { return nil }
        return info["CFBundleIdentifier"] as? String
    }
    guard let text = AWDLRequirement.team(team) else { return nil }
    var requirement: SecRequirement?
    guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess, let requirement else { return nil }
    var code: SecStaticCode?
    guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: app) as CFURL, [], &code) == errSecSuccess, let code else { return nil }
    let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures | kSecCSCheckNestedCode)
    var error: Unmanaged<CFError>?
    let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error)
    guard status == errSecSuccess else {
        let why = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "status \(status)"
        log.error("the app around the helper isn't signed as expected: \(why, privacy: .public)")
        return nil
    }
    var info: CFDictionary?
    guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
          let dict = info as? [String: Any] else { return nil }
    return dict[kSecCodeInfoIdentifier as String] as? String
}

guard let signature = ownSignature() else {
    log.error("couldn't read this helper's own signature; refusing to run")
    exit(78)
}
guard let app = AWDLRequirement.appBundle(forHelperAt: signature.path) else {
    log.error("not inside an app bundle (\(signature.path, privacy: .public)), so no app to accept; refusing to run")
    exit(78)
}
guard let bundleID = appIdentifier(app: app, team: signature.team) else {
    log.error("couldn't read the identifier of the app around the helper (\(app, privacy: .public)); refusing to run")
    exit(78)
}
let requirement: String
switch AWDLRequirement.decide(given: argument("--requirement"), team: signature.team, bundleID: bundleID,
                              allowNoTeam: developmentBuild) {
case .use(let built):
    requirement = built
    if signature.team == nil {
        log.warning("signed without a team (development build): any code signed as \(bundleID, privacy: .public) could connect")
    }
case .mismatch(let given, let expected):
    log.error("--requirement isn't the one this helper expects (\(given, privacy: .public), not \(expected, privacy: .public)); refusing to run")
    exit(78)
case .noTeam:
    log.error("signed without a team, and not built for development; refusing to run")
    exit(78)
case .invalid:
    log.error("the app's bundle id or the team isn't plain (\(bundleID, privacy: .private)); refusing to run")
    exit(78)
}

// MARK: - awdl0

/// How long `ifconfig` may take before the helper gives up on it, so one stuck run can't hold up every
/// later call, the safety switch and the idle exit (they all wait on `queue`). With the kill below, under
/// the 2 s `AWDLHelperClient` gives each call, so the helper answers before the app stops waiting.
/// (A normal run takes milliseconds.)
let ifconfigLimit: TimeInterval = 1.5
let ifconfigKillAfter: TimeInterval = 0.3

/// Runs `/sbin/ifconfig awdl0 up|down`. Fixed path and arguments: nothing from the caller goes in.
func ifconfig(up: Bool) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/sbin/ifconfig")
    p.arguments = [interfaceName, up ? "up" : "down"]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    do { try p.run() } catch { return "couldn't run ifconfig: \(error.localizedDescription)" }
    if done.wait(timeout: .now() + ifconfigLimit) == .timedOut {
        p.terminate()
        if done.wait(timeout: .now() + ifconfigKillAfter) == .timedOut { kill(p.processIdentifier, SIGKILL) }
        return "ifconfig didn't finish within \(ifconfigLimit) s"
    }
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
    /// Called on `queue` with the first call: only calls that passed the requirement get here.
    private var firstCall: ((Session) -> Void)?

    init(pid: pid_t, firstCall: @escaping (Session) -> Void) {
        self.pid = pid
        self.firstCall = firstCall
    }

    /// On `queue`.
    private func arrived() {
        guard let f = firstCall else { return }
        firstCall = nil
        f(self)
    }

    /// On `queue`: the connection is gone, so a call still on its way doesn't count it.
    func closed() { firstCall = nil }

    func setAWDL(up: Bool, reply: @escaping (String?) -> Void) {
        queue.async {
            self.arrived()
            let problem = ifconfig(up: up)
            if problem == nil { self.wantsOff = !up }
            log.info("pid \(self.pid): AWDL \(up ? "up" : "down", privacy: .public) \(problem ?? "ok", privacy: .public)")
            reply(problem)
        }
    }

    func awdlState(reply: @escaping (Bool) -> Void) { queue.async { self.arrived(); reply(awdlIsUp()) } }
    func version(reply: @escaping (String) -> Void) { queue.async { self.arrived(); reply(AWDLHelperInfo.version) } }
}

final class Listener: NSObject, NSXPCListenerDelegate {
    private var sessions: [ObjectIdentifier: Session] = [:]
    private var idleTimer: DispatchWorkItem?

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The requirement set on the listener is checked on each message, not here: the session counts
        // (keeps the helper running, can be owed the safety switch) only once its first call arrives.
        let session = Session(pid: connection.processIdentifier) { [weak self] in self?.started($0) }
        let key = ObjectIdentifier(session)
        connection.exportedInterface = AWDLHelperInfo.interface()
        connection.exportedObject = session
        connection.invalidationHandler = { [weak self, weak session] in queue.async { session?.closed(); self?.ended(key) } }
        connection.interruptionHandler = { [weak self, weak session] in queue.async { session?.closed(); self?.ended(key) } }
        connection.resume()
        return true
    }

    /// On `queue`: a connection's first call.
    private func started(_ session: Session) {
        sessions[ObjectIdentifier(session)] = session
        idleTimer?.cancel()
        idleTimer = nil
        log.info("accepted pid \(session.pid)")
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

    /// On `queue`: launchd wants the helper gone (SIGTERM; it waits a while before SIGKILL). If a
    /// connection still wants AWDL off, it goes back on first, as when that connection closes.
    func quit() {
        if sessions.values.contains(where: \.wantsOff) && !awdlIsUp() {
            let problem = ifconfig(up: true)
            log.info("told to quit: AWDL back up \(problem ?? "ok", privacy: .public)")
        } else {
            log.info("told to quit")
        }
        exit(0)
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
signal(SIGTERM, SIG_IGN)
let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
terminate.setEventHandler { delegate.quit() }
terminate.resume()
listener.resume()
queue.async { delegate.scheduleIdleExit() }
log.info("started as uid \(getuid()) for \(service, privacy: .public), version \(AWDLHelperInfo.version, privacy: .public), accepting \(requirement, privacy: .public)")
dispatchMain()
