// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

#if canImport(AWDLHelperProtocol)
import AWDLHelperProtocol  // a separate module in the package; the same file when compiled into an app's module
#endif
import CryptoKit
import Foundation
import Security

/// Who must have signed the helper, and the app around it, before `AWDLHelperClient` registers it.
///
/// Why: registering the daemon makes launchd run its file **as root**, and an app bundle is usually the
/// user's to write to. Without a check, any process running as the user could put its own program where
/// the helper is, and the app would register it (after an update it registers again by design). So
/// before each registration the client checks, with the Security framework (strict, every architecture):
/// - the helper file meets `requirement` (normally: its identifier, signed with the app's own certificate);
/// - the whole app bundle, nested code included, is intact and meets `bundleRequirement`. The bundle's seal
///   covers the daemon's plist, so a changed plist fails here too.
///
/// A check that fails throws `AWDLHelperError.damaged`, and the client unregisters a registered helper.
/// It narrows the gap rather than closing it (a file could still be swapped between the check and launchd
/// starting it), so the helper also checks every caller (`AWDLRequirement.client`).
public struct AWDLHelperSignature: Sendable {
    /// The helper file in the app bundle.
    public let executable: URL
    /// The app bundle, checked as a whole. nil: not checked.
    public let bundle: URL?
    private let rule: Rule

    private enum Rule: Sendable {
        case fixed(helper: String, bundle: String?)
        case sameCertificate(identifier: String, allowAdHoc: Bool)
    }

    /// Fixed requirements (code-signing requirement language). `bundleRequirement` nil: the bundle only
    /// has to be validly signed and intact.
    public init(executable: URL, requirement: String, bundle: URL? = nil, bundleRequirement: String? = nil) {
        self.executable = executable
        self.bundle = bundle
        self.rule = .fixed(helper: requirement, bundle: bundleRequirement)
    }

    /// The usual case: the helper is signed with **the same certificate as the running app**, with signing
    /// identifier `identifier`, and `bundle` is the running app (same certificate, same identifier). The
    /// requirement is read from the app's own signature each time, so a development and a release build,
    /// or a renewed certificate, all pass without a hash written into the code.
    ///
    /// When the running app is signed ad hoc there's no certificate to compare: the check fails
    /// (`AWDLHelperError.adHoc`), unless `allowAdHoc` (a test bed on one Mac; never ship it), when the files
    /// only have to be validly signed and intact.
    public static func sameCertificate(executable: URL, identifier: String, bundle: URL? = Bundle.main.bundleURL,
                                       allowAdHoc: Bool = false) -> AWDLHelperSignature {
        AWDLHelperSignature(executable: executable, bundle: bundle,
                            rule: .sameCertificate(identifier: identifier, allowAdHoc: allowAdHoc))
    }

    private init(executable: URL, bundle: URL?, rule: Rule) {
        self.executable = executable
        self.bundle = bundle
        self.rule = rule
    }

    /// Checks the helper file and the bundle now. Throws `AWDLHelperError.damaged` (or `.adHoc`) when they
    /// don't pass. It reads the files (the bundle's every resource): tens of milliseconds for a typical app.
    public func verify() throws {
        let helperRequirement: String?
        let bundleRequirement: String?
        switch rule {
        case .fixed(let helper, let bundle):
            helperRequirement = helper
            bundleRequirement = bundle
        case .sameCertificate(let identifier, let allowAdHoc):
            switch Self.ownCertificate() {
            case .failure(let error): throw error
            case .success(nil):
                guard allowAdHoc else { throw AWDLHelperError.adHoc }
                helperRequirement = nil
                bundleRequirement = nil
            case .success(let own?):
                guard let helper = AWDLRequirement.sameCertificate(identifier: identifier, leafSHA1: own.leafSHA1) else {
                    throw AWDLHelperError.damaged("the helper's identifier isn't plain: \(identifier)")
                }
                helperRequirement = helper
                bundleRequirement = AWDLRequirement.sameCertificate(identifier: own.identifier, leafSHA1: own.leafSHA1)
                if bundleRequirement == nil {
                    throw AWDLHelperError.damaged("this app's identifier isn't plain: \(own.identifier)")
                }
            }
        }
        try Self.check(executable, helperRequirement, nested: false, what: "the helper")
        if let bundle { try Self.check(bundle, bundleRequirement, nested: true, what: "the app") }
    }

    /// The running app's signing identifier and leaf certificate (its SHA-1), or nil when it's signed ad
    /// hoc or not at all. Fails when it can't be read, or when the running code doesn't match its file
    /// (a file changed under it could otherwise pass for ad hoc).
    static func ownCertificate() -> Result<(identifier: String, leafSHA1: [UInt8])?, AWDLHelperError> {
        var me: SecCode?
        var status = SecCodeCopySelf([], &me)
        guard status == errSecSuccess, let me else { return .failure(.damaged("couldn't read this app's signature (\(status))")) }
        status = SecCodeCheckValidity(me, [], nil)
        if status == errSecCSUnsigned { return .success(nil) }
        guard status == errSecSuccess else { return .failure(.damaged("this app's signature isn't valid (\(status))")) }
        var file: SecStaticCode?
        status = SecCodeCopyStaticCode(me, [], &file)
        guard status == errSecSuccess, let file else { return .failure(.damaged("couldn't read this app's signature (\(status))")) }
        var info: CFDictionary?
        status = SecCodeCopySigningInformation(file, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        guard status == errSecSuccess, let dict = info as? [String: Any] else {
            return .failure(.damaged("couldn't read this app's signature (\(status))"))
        }
        guard let certificates = dict[kSecCodeInfoCertificates as String] as? [SecCertificate],
              let leaf = certificates.first else { return .success(nil) }  // ad hoc
        guard let identifier = dict[kSecCodeInfoIdentifier as String] as? String else {
            return .failure(.damaged("this app's signature has no identifier"))
        }
        let der = SecCertificateCopyData(leaf) as Data
        return .success((identifier, Array(Insecure.SHA1.hash(data: der))))
    }

    /// One file or bundle: strict, every architecture, nested code too for a bundle; and the requirement,
    /// if any.
    private static func check(_ url: URL, _ requirementText: String?, nested: Bool, what: String) throws {
        var requirement: SecRequirement?
        if let requirementText {
            let status = SecRequirementCreateWithString(requirementText as CFString, [], &requirement)
            guard status == errSecSuccess else { throw AWDLHelperError.damaged("bad requirement for \(what) (\(status))") }
        }
        var code: SecStaticCode?
        var status = SecStaticCodeCreateWithPath(url as CFURL, [], &code)
        guard status == errSecSuccess, let code else {
            throw AWDLHelperError.damaged("\(what) isn't there or isn't code (\(status)): \(url.path)")
        }
        var flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        if nested { flags.insert(SecCSFlags(rawValue: kSecCSCheckNestedCode)) }
        var error: Unmanaged<CFError>?
        status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error)
        guard status == errSecSuccess else {
            let why = error.map { CFErrorCopyDescription($0.takeRetainedValue()) as String } ?? "status \(status)"
            throw AWDLHelperError.damaged("\(what) isn't signed as expected: \(why)")
        }
    }
}
