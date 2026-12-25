// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// What the root helper offers over XPC. Deliberately tiny: it turns awdl0 down or up and says how
/// it is. Every decision about *when* lives in the unprivileged app (AWDLKit's `AWDLPolicy`).
///
/// Safety switch: if a connection that turned AWDL off goes away (the app quit, crashed or closed
/// the connection without turning it back on), the helper turns AWDL back on.
@objc public protocol AWDLHelperProtocol {
    /// Turns awdl0 up (true) or down (false). Replies nil, or what went wrong.
    func setAWDL(up: Bool, reply: @escaping (String?) -> Void)
    /// Whether awdl0 is up now, as root sees it.
    func awdlState(reply: @escaping (Bool) -> Void)
    /// The helper's version (`AWDLHelperInfo.version` it was built with).
    func version(reply: @escaping (String) -> Void)
}

public enum AWDLHelperInfo {
    public static let version = "1.0.1"

    /// The XPC interface for the protocol, set up the same way on both ends.
    public static func interface() -> NSXPCInterface {
        NSXPCInterface(with: AWDLHelperProtocol.self)
    }
}
