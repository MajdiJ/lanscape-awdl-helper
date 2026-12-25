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
// A "down" that times out may still have turned AWDL off, so it's owed the switch all the same; a switch
// that fails is tried again a few times. Calls still on their way from a closed connection run nothing.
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

/// Everything below runs on this queue: XPC calls arrive on queues of their own.
let queue = DispatchQueue(label: "awdl-helper")

/// Called on `queue` when a run of ifconfig that was still going after its SIGKILL has ended.
var ifconfigEnded: ((_ up: Bool) -> Void)?

/// Runs `/sbin/ifconfig awdl0 up|down`. Fixed path and arguments: nothing from the caller goes in.
/// `limit` keeps one stuck run from holding up every later call, the safety switch and the idle exit
/// (they all wait on `queue`): `AWDLHelperState.limit(waited:)` picks it so the answer comes before the
/// app stops waiting (2 s). A normal run takes milliseconds.
func ifconfig(up: Bool, limit: TimeInterval) -> AWDLCommandResult {
    AWDLCommand.run(["/sbin/ifconfig", interfaceName, up ? "up" : "down"], limit: limit,
                    killAfter: AWDLHelperState.killAfter) { queue.async { ifconfigEnded?(up) } }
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

/// Who wants AWDL off, and the safety switch (`AWDLHelperState`). On `queue`.
let state = AWDLHelperState(run: ifconfig, isUp: awdlIsUp)
/// How long the helper waits before trying a safety switch that failed again.
let restoreRetryDelay: TimeInterval = 2
/// How long a quit waits for runs of ifconfig still going (launchd waits longer before its SIGKILL).
let quitWait: TimeInterval = 1

final class Session: NSObject, AWDLHelperProtocol {
    let connection: AWDLHelperState.Connection
    var pid: pid_t { connection.pid }
    /// Called on `queue` with the first call: only calls that passed the requirement get here.
    private var firstCall: ((Session) -> Void)?

    init(pid: pid_t, firstCall: @escaping (Session) -> Void) {
        connection = AWDLHelperState.Connection(pid: pid)
        self.firstCall = firstCall
    }

    /// On `queue`.
    private func arrived() {
        guard let f = firstCall, !connection.closed else { return }
        firstCall = nil
        f(self)
    }

    func setAWDL(up: Bool, reply: @escaping (String?) -> Void) {
        let arrival = DispatchTime.now()
        queue.async {
            self.arrived()
            let waited = Double(DispatchTime.now().uptimeNanoseconds - arrival.uptimeNanoseconds) / 1e9
            // Nothing runs once the connection has closed, and the time limit leaves room for the time
            // this call waited behind others.
            let problem = state.set(self.connection, up: up, waited: waited)
            log.info("pid \(self.pid): AWDL \(up ? "up" : "down", privacy: .public) \(problem ?? "ok", privacy: .public)")
            reply(problem)
        }
    }

    func awdlState(reply: @escaping (Bool) -> Void) { queue.async { self.arrived(); reply(awdlIsUp()) } }
    func version(reply: @escaping (String) -> Void) { queue.async { self.arrived(); reply(AWDLHelperInfo.version) } }
}

final class Listener: NSObject, NSXPCListenerDelegate {
    private var idleTimer: DispatchWorkItem?
    /// The one retry of a failed safety switch that's waiting, if any.
    private var retry: DispatchWorkItem?

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // The requirement set on the listener is checked on each message, not here: the session counts
        // (keeps the helper running, can be owed the safety switch) only once its first call arrives.
        let session = Session(pid: connection.processIdentifier) { [weak self] in self?.started($0) }
        connection.exportedInterface = AWDLHelperInfo.interface()
        connection.exportedObject = session
        let c = session.connection  // held here, so the end is seen even after the session itself is released
        connection.invalidationHandler = { [weak self] in queue.async { self?.ended(c) } }
        connection.interruptionHandler = { [weak self] in queue.async { self?.ended(c) } }
        connection.resume()
        return true
    }

    /// On `queue`: a connection's first call.
    private func started(_ session: Session) {
        guard state.start(session.connection) else { return }
        idleTimer?.cancel()
        idleTimer = nil
        log.info("accepted pid \(session.pid)")
    }

    /// On `queue`: the connection is gone, so a call still on its way doesn't count it or run anything.
    private func ended(_ c: AWDLHelperState.Connection) {
        guard state.counts(c) else { _ = state.close(c); return }
        log.info("pid \(c.pid) went away")
        report(state.close(c))
        if state.idle { scheduleIdleExit() }
    }

    /// On `queue`: a run of ifconfig that was stuck has ended.
    func commandEnded(up: Bool) {
        log.info("a stuck ifconfig \(up ? "up" : "down", privacy: .public) has ended")
        report(state.commandEnded(up: up))
        if state.idle { scheduleIdleExit() }
    }

    /// On `queue`: logs a safety switch, and tries a failed one again a little later (one retry at a
    /// time: a newer switch replaces it).
    private func report(_ restore: AWDLHelperState.Restore) {
        switch restore {
        case .notNeeded: return
        case .done: log.info("safety switch: AWDL back up ok")
        case .waiting: log.info("safety switch: waiting for a stuck ifconfig to end")
        case .failed(let problem, let generation):
            log.error("safety switch: AWDL back up failed: \(problem, privacy: .public)\(generation != nil ? "; trying again" : "; giving up", privacy: .public)")
            retry?.cancel()
            retry = nil
            guard let generation else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.retry = nil
                self.report(state.retryRestore(generation: generation))
                if state.idle { self.scheduleIdleExit() }
            }
            retry = item
            queue.asyncAfter(deadline: .now() + restoreRetryDelay, execute: item)
        }
    }

    /// On `queue`: launchd wants the helper gone (SIGTERM; it waits a while before SIGKILL). If a
    /// connection still wants AWDL off, a safety switch is still owed, or a down was still running, it
    /// goes back on first (after giving runs still going a moment to end, so their effect is seen).
    func quit() {
        if AWDLCommand.outstanding > 0 && !AWDLCommand.waitOutstanding(within: quitWait) {
            log.error("told to quit with \(AWDLCommand.outstanding) ifconfig runs still going")
        }
        switch state.quit() {
        case .notNeeded, .waiting: log.info("told to quit")
        case .done: log.info("told to quit: AWDL back up ok")
        case .failed(let problem, _): log.error("told to quit: AWDL back up failed: \(problem, privacy: .public)")
        }
        exit(0)
    }

    /// On `queue`.
    func scheduleIdleExit() {
        idleTimer?.cancel()
        let item = DispatchWorkItem {
            guard state.idle else { return }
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
ifconfigEnded = { delegate.commandEnded(up: $0) }
signal(SIGTERM, SIG_IGN)
let terminate = DispatchSource.makeSignalSource(signal: SIGTERM, queue: queue)
terminate.setEventHandler { delegate.quit() }
terminate.resume()
listener.resume()
queue.async { delegate.scheduleIdleExit() }
log.info("started as uid \(getuid()) for \(service, privacy: .public), version \(AWDLHelperInfo.version, privacy: .public), accepting \(requirement, privacy: .public)")
dispatchMain()
