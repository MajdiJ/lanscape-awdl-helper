// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

#if canImport(AWDLHelperProtocol)
import AWDLHelperProtocol  // a separate module in the package; the same file when compiled into an app's module
#endif
import Foundation
import Security
import ServiceManagement

public enum AWDLHelperError: Error, Equatable, CustomStringConvertible {
    case notInstalled             // this copy of the app isn't in /Applications (AWDLInstallLocation)
    case notEnabled(String)       // not registered, or waiting for approval in Login Items
    case timedOut                 // the helper didn't answer (e.g. launchd couldn't start it)
    case connection(String)
    case helper(String)           // the helper ran but changing AWDL failed
    case damaged(String)          // the helper or the app isn't signed as expected (AWDLHelperSignature): not registered
    case adHoc                    // the app is signed ad hoc, so there's no certificate to check the helper against

    public var description: String {
        switch self {
        case .notInstalled: "The app isn't in the Applications folder, so it doesn't use the AWDL helper."
        case .notEnabled(let status): "The AWDL helper isn't enabled (\(status))."
        case .timedOut: "The AWDL helper didn't answer."
        case .connection(let message): "Couldn't reach the AWDL helper: \(message)"
        case .helper(let message): "The AWDL helper couldn't change AWDL: \(message)"
        case .damaged(let why): "The app or its AWDL helper isn't signed as expected, so the helper isn't registered: \(why)"
        case .adHoc: "The app is signed ad hoc, so the AWDL helper isn't registered (there's no certificate to check it against)."
        }
    }
}

/// The app's side of the helper: registering the launchd daemon (SMAppService), and talking to it.
///
/// The app bundle must hold:
///   Contents/MacOS/<helper executable>
///   Contents/Library/LaunchDaemons/<label>.plist   (Label, BundleProgram, ProgramArguments with
///       --service <label> --requirement '<this app's requirement>', MachServices {<label>: true},
///       AssociatedBundleIdentifiers [<this app's bundle id>])
///
/// Pass a `signature` (`AWDLHelperSignature`): the helper runs as root, so before every registration the
/// client checks who signed it and the app around it, and refuses (unregistering it if registered) when
/// they've been changed.
///
/// Only a copy of the app in /Applications registers, queries or calls the helper (`AWDLInstallLocation`
/// says why): anywhere else `installed` is false, `status` is `.notRegistered` without asking macOS, and
/// the rest throw `.notInstalled` or do nothing.
///
/// The connection stays open while the app manages AWDL: the helper's safety switch turns AWDL back on
/// when it closes, so close it (`disconnect`) only after turning AWDL back on, or on purpose to restore.
public final class AWDLHelperClient: @unchecked Sendable {
    public let label: String
    /// This copy of the app may use the helper (see the type's notes).
    public let installed: Bool
    /// What the helper and the app must be signed like before registering (nil: not checked).
    public let signature: AWDLHelperSignature?
    private let service: SMAppService
    private let lock = NSLock()
    private var connection: NSXPCConnection?

    /// `label`: the daemon's launchd label and Mach service name (its plist is `<label>.plist`).
    /// `bundle`: the app (to check where it is). `anywhere`: skip that check (only for a test bed that
    /// never has a second copy). `signature`: checked before every registration; leave it out only for a
    /// client that never registers (e.g. one that only unregisters).
    public init(label: String, bundle: URL = Bundle.main.bundleURL, anywhere: Bool = false,
                signature: AWDLHelperSignature? = nil) {
        self.label = label
        self.installed = anywhere || AWDLInstallLocation.isInstalled(bundle)
        self.signature = signature
        self.service = SMAppService.daemon(plistName: label + ".plist")
    }

    // MARK: Registration

    public var status: SMAppService.Status { installed ? service.status : .notRegistered }

    public static func describe(_ status: SMAppService.Status) -> String {
        switch status {
        case .notRegistered: "notRegistered"
        case .enabled: "enabled"
        case .requiresApproval: "requiresApproval"
        case .notFound: "notFound"
        @unknown default: "unknown"
        }
    }

    /// Registers the daemon. The first time, macOS wants the user to allow it in System Settings ›
    /// Login Items: the status is then `.requiresApproval` (and macOS throws "Operation not permitted",
    /// which isn't an error here). Returns the status after.
    ///
    /// With a `signature`, checks it first: when the files don't pass, throws `.damaged` (or `.adHoc`) and
    /// unregisters the helper if it's registered (without waiting: see `dropRegistration`).
    @discardableResult
    public func register() throws -> SMAppService.Status {
        guard installed else { throw AWDLHelperError.notInstalled }
        try checkSignature()
        do {
            try service.register()
        } catch {
            if service.status != .requiresApproval { throw error }
        }
        return service.status
    }

    /// `register()`, tried again for a few seconds. Straight after unregistering, macOS can still hold the
    /// helper as disabled and refuse ("Operation not permitted", its log: "Job is not allowed to bootstrap"),
    /// measured 30 ms after. Files that don't pass `signature` aren't tried again. Throws the last error.
    @discardableResult
    public func registerWhenReady(retryAfter delays: [TimeInterval] = [0.25, 0.5, 1, 2, 4]) async throws -> SMAppService.Status {
        for delay in delays {
            do {
                let status = try register()
                if status == .enabled || status == .requiresApproval { return status }
            } catch let error as AWDLHelperError {
                throw error
            } catch {}
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
        return try register()
    }

    public func unregister() async throws {
        disconnect()
        guard installed else { return }
        try await service.unregister()
    }

    /// Opens System Settings › General › Login Items & Extensions.
    public static func openLoginItems() { SMAppService.openSystemSettingsLoginItems() }

    /// Checks `signature`, if there is one. On failure, drops a registration and throws.
    private func checkSignature() throws {
        guard let signature else { return }
        do {
            try signature.verify()
        } catch {
            dropRegistration()
            throw error
        }
    }

    /// Unregisters the helper if it's registered, without waiting (in a broken state unregistering may
    /// never finish), and closes the connection.
    private func dropRegistration() {
        disconnect()
        guard installed else { return }
        let status = service.status
        guard status == .enabled || status == .requiresApproval else { return }
        service.unregister { _ in }
    }

    /// launchd keeps the code signature it saw at registration, and won't start a helper whose signature
    /// has changed since (an update signed differently, a new certificate): "spawn failed", EX_CONFIG.
    /// Call at launch with the id stored after the last registration; when the helper's signature is
    /// different (and it's registered), this unregisters and registers again (`registerWhenReady`). Store the id
    /// it returns. Throws when macOS won't register it again: it's then not registered, so don't store an id.
    ///
    /// With a `signature`, a registered helper is checked every time, changed or not (the stored id is only
    /// the app's own record): when it doesn't pass, it's unregistered and this throws `.damaged` (or `.adHoc`).
    public func reregisterIfChanged(helperExecutable: URL, registeredID: String?) async throws -> String? {
        let current = Self.signatureID(of: helperExecutable)
        guard installed else { return current }
        let registered = service.status == .enabled || service.status == .requiresApproval
        if registered { try checkSignature() }
        guard let current, current != registeredID else { return current }
        if registered {
            try? await unregister()
            try await registerWhenReady()
        }
        return current
    }

    /// The code directory hash of a signed file, as hex: it changes with any change to the code or
    /// its signature.
    public static func signatureID(of url: URL) -> String? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess,
              let dict = info as? [String: Any],
              let unique = dict[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Calls

    /// Turns AWDL off (`up: false`) or on.
    public func setAWDL(up: Bool, timeout: TimeInterval = 2) async throws {
        let problem: String? = try await call(timeout) { proxy, done in proxy.setAWDL(up: up) { done($0) } }
        if let problem { throw AWDLHelperError.helper(problem) }
    }

    /// awdl0's state as the helper sees it.
    public func awdlState(timeout: TimeInterval = 2) async throws -> Bool {
        try await call(timeout) { proxy, done in proxy.awdlState { done($0) } }
    }

    /// The helper's version; also a quick "is it answering?".
    public func version(timeout: TimeInterval = 2) async throws -> String {
        try await call(timeout) { proxy, done in proxy.version { done($0) } }
    }

    /// Closes the connection. If AWDL was turned off through it, the helper turns it back on.
    public func disconnect() {
        lock.lock()
        let c = connection
        connection = nil
        lock.unlock()
        c?.invalidate()
    }

    private func connect() -> NSXPCConnection {
        lock.lock()
        defer { lock.unlock() }
        if let c = connection { return c }
        let c = NSXPCConnection(machServiceName: label, options: .privileged)
        c.remoteObjectInterface = AWDLHelperInfo.interface()
        c.invalidationHandler = { [weak self, weak c] in
            guard let self else { return }
            self.lock.lock()
            if self.connection === c { self.connection = nil }
            self.lock.unlock()
        }
        c.resume()
        connection = c
        return c
    }

    private func call<T>(_ timeout: TimeInterval,
                         _ body: @escaping (AWDLHelperProtocol, @escaping (T) -> Void) -> Void) async throws -> T {
        guard installed else { throw AWDLHelperError.notInstalled }
        let status = service.status
        guard status == .enabled else { throw AWDLHelperError.notEnabled(Self.describe(status)) }
        let c = connect()
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            let once = Once(continuation)
            let object = c.remoteObjectProxyWithErrorHandler { error in
                once.finish(.failure(AWDLHelperError.connection(error.localizedDescription)))
            }
            guard let proxy = object as? AWDLHelperProtocol else {
                once.finish(.failure(AWDLHelperError.connection("unexpected proxy")))
                return
            }
            body(proxy) { once.finish(.success($0)) }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                if once.finish(.failure(AWDLHelperError.timedOut)) {
                    self?.disconnect()  // start afresh next time
                }
            }
        }
    }
}

/// Resumes a continuation once, whichever of reply / error / timeout comes first.
private final class Once<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) { self.continuation = continuation }

    @discardableResult
    func finish(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        let c = continuation
        continuation = nil
        lock.unlock()
        guard let c else { return false }
        c.resume(with: result)
        return true
    }
}
