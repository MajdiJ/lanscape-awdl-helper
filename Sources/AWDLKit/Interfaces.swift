// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Foundation

/// The two interfaces of Apple's peer-to-peer Wi-Fi:
/// - `awdl0`: AWDL itself. While it's up, the radio leaves the network's channel for ~90 ms a few times
///   a second to meet nearby Apple devices, whether or not anything uses it. AirDrop and Universal
///   Control traffic goes over it.
/// - `llw0`: "low-latency WLAN", which Sidecar's video uses. Up alone it causes no pauses.
///
/// Reading them needs no privileges.
public enum AWDLInterfaces {
    public static let awdl = "awdl0"
    public static let llw = "llw0"

    public struct Reading: Equatable, Sendable {
        public var up: Bool
        /// Byte counters (32-bit in the kernel's `if_data`: they wrap, so take differences with `&-`).
        public var bytesIn: UInt32
        public var bytesOut: UInt32

        public init(up: Bool, bytesIn: UInt32, bytesOut: UInt32) {
            self.up = up
            self.bytesIn = bytesIn
            self.bytesOut = bytesOut
        }

        /// Bytes moved since an earlier reading of the same interface.
        public func bytes(since earlier: Reading) -> UInt64 {
            UInt64(bytesIn &- earlier.bytesIn) + UInt64(bytesOut &- earlier.bytesOut)
        }
    }

    /// Up flags and counters for the named interfaces; ones the Mac doesn't have are left out.
    public static func read(_ names: Set<String> = [awdl, llw]) -> [String: Reading] {
        var result: [String: Reading] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return result }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let name = String(cString: p.pointee.ifa_name)
            guard names.contains(name) else { continue }
            var reading = result[name] ?? Reading(up: false, bytesIn: 0, bytesOut: 0)
            if Int32(p.pointee.ifa_flags) & IFF_UP != 0 { reading.up = true }
            if let addr = p.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK), let data = p.pointee.ifa_data {
                let d = data.assumingMemoryBound(to: if_data.self).pointee
                reading.bytesIn = d.ifi_ibytes
                reading.bytesOut = d.ifi_obytes
            }
            result[name] = reading
        }
        return result
    }

    /// Whether awdl0 is up; nil on a Mac without it.
    public static func awdlIsUp() -> Bool? { read([awdl])[awdl]?.up }
}
