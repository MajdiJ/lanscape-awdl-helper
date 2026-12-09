// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// Where an app may register its helper from: a copy directly in `/Applications`, on a writable disk, not
/// App-Translocated.
///
/// Why it matters: macOS's background-items database (BTM, `sfltool dumpbtm`) keeps one record per helper,
/// tied to the app by **bundle id**, not by path. When copies of the same app at different paths (a DMG, a
/// Downloads folder, a translocated copy, development builds) register or even query the helper, BTM can
/// lose track of which copy owns it (it logs `effectiveDisposition: FATAL ERROR - fullPath is nil`). launchd
/// then can't resolve the helper's relative `BundleProgram` ("The specified path is not a bundle"), and the
/// helper never starts, though `SMAppService.status` still says `.enabled`. Unregistering doesn't clear it;
/// only `sfltool resetbtm` (every app's background items) does. One fixed place means one record.
public enum AWDLInstallLocation {
    /// The one folder a helper is registered from.
    public static let folder = "/Applications"

    /// Whether the app at `bundle` (usually `Bundle.main.bundleURL`) is installed there.
    public static func isInstalled(_ bundle: URL) -> Bool {
        let readOnly = (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly ?? false
        return isInstalled(path: realPath(bundle.path), readOnly: readOnly)
    }

    /// The rule itself, for a path with symbolic links resolved: directly in `folder`, not a translocated
    /// copy, not on a read-only volume (a mounted DMG).
    public static func isInstalled(path: String, readOnly: Bool) -> Bool {
        let parent = (path as NSString).deletingLastPathComponent
        return parent == folder && !path.contains("/AppTranslocation/") && !readOnly
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
