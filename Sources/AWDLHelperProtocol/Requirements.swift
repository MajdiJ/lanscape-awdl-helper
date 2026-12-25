// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// The code-signing requirements both halves build, as plain text (the Security calls that use them
/// live in the helper and in `AWDLHelperSignature`). Kept here, with no Security calls, so the rules
/// can be checked (`awdlkit-selftest`) and the helper stays small.
public enum AWDLRequirement {
    /// What the helper accepts as a client: the app with this bundle id, signed by this team. With no
    /// team (an ad-hoc development build) the identifier alone, which anyone can copy. nil when either
    /// isn't a plain team id or bundle id (nothing that could change the requirement's meaning).
    public static func client(team: String?, bundleID: String) -> String? {
        guard isIdentifier(bundleID) else { return nil }
        guard let team else { return "identifier \"\(bundleID)\"" }
        guard isTeam(team) else { return nil }
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\" and identifier \"\(bundleID)\""
    }

    /// Any code signed by this team (what the helper wants of the app bundle it sits in, before it reads
    /// the app's identifier from its signature). nil for a team id that isn't plain.
    public static func team(_ team: String) -> String? {
        guard isTeam(team) else { return nil }
        return "anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
    }

    /// What the app wants of a file it registers or runs: this signing identifier, signed with the
    /// certificate whose DER bytes have this SHA-1 (how requirements name one certificate). nil for an
    /// identifier that isn't plain, or a hash that isn't 20 bytes.
    public static func sameCertificate(identifier: String, leafSHA1: [UInt8]) -> String? {
        guard isIdentifier(identifier), leafSHA1.count == 20 else { return nil }
        let hex = leafSHA1.map { String(format: "%02X", $0) }.joined()
        return "identifier \"\(identifier)\" and certificate leaf = H\"\(hex)\""
    }

    /// A team id: 10 capital letters and digits.
    public static func isTeam(_ s: String) -> Bool {
        s.count == 10 && s.unicodeScalars.allSatisfy { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
    }

    /// A bundle id or signing identifier: letters, digits, dots, hyphens and underscores, not empty.
    public static func isIdentifier(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 255 && s.unicodeScalars.allSatisfy {
            ("a"..."z").contains($0) || ("A"..."Z").contains($0) || ("0"..."9").contains($0) || ".-_".unicodeScalars.contains($0)
        }
    }

    /// The app bundle around a helper at `<app>.app/Contents/MacOS/<helper>`, or nil when it isn't in one.
    public static func appBundle(forHelperAt path: String) -> String? {
        let parts = (path as NSString).standardizingPath.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count >= 4, parts[parts.count - 2] == "MacOS", parts[parts.count - 3] == "Contents",
              parts[parts.count - 4].hasSuffix(".app") else { return nil }
        return "/" + parts.dropLast(3).joined(separator: "/")
    }

    /// What the helper does about its client requirement.
    public enum Decision: Equatable, Sendable {
        /// Use this one (built from the helper's own team and the app's bundle id).
        case use(String)
        /// The requirement it was given (`--requirement`, from the daemon's plist) isn't the one it built:
        /// refuse to run, as the plist has been changed.
        case mismatch(given: String, expected: String)
        /// The helper is signed without a team, and isn't built for development: refuse to run.
        case noTeam
        /// The bundle id or team isn't plain: refuse to run.
        case invalid
    }

    /// The helper builds its client requirement itself, from its own team (`team`, nil when signed ad hoc)
    /// and the bundle id of the app it's in. `given` (`--requirement`) is accepted only when it's the same.
    /// Without a team it runs only when `allowNoTeam` (a development build).
    public static func decide(given: String?, team: String?, bundleID: String, allowNoTeam: Bool) -> Decision {
        if team == nil && !allowNoTeam { return .noTeam }
        guard let expected = client(team: team, bundleID: bundleID) else { return .invalid }
        if let given, given != expected { return .mismatch(given: given, expected: expected) }
        return .use(expected)
    }
}
