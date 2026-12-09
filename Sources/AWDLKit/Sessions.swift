// SPDX-FileCopyrightText: 2026 Majdi Jaigirdar
// SPDX-License-Identifier: MIT

import Darwin

/// Open connections over AWDL that mean a feature is in use even while it sends next to nothing.
///
/// Universal Control keeps TCP connections to the other device for as long as it's linked (measured:
/// four, from the UniversalControl process, over awdl0), and says almost nothing while the pointer
/// stays on this Mac, so the traffic rule alone would take a quiet link for "done" and cut it off.
/// rapportd also keeps a connection to nearby devices of the same account, all the time: that one
/// doesn't count, or AWDL would never go off.
///
/// Reads the sockets of the named processes with libproc, as `lsof` does: only processes of the
/// same user, no privileges. About 2 ms.
public enum AWDLSessions {
    /// Processes whose open connections over AWDL count.
    public static let processes: Set<String> = ["UniversalControl"]

    /// Established TCP connections over the interface `index`, held by processes named in `names`.
    public static func count(interfaceIndex index: Int, processes names: Set<String> = processes) -> Int {
        guard index > 0 else { return 0 }
        var count = 0
        for pid in pids(named: names) {
            count += established(pid: pid, interfaceIndex: index)
        }
        return count
    }

    private static func pids(named names: Set<String>) -> [pid_t] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 32)
        let got = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard got > 0 else { return [] }
        var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        return pids.prefix(Int(got)).filter { pid in
            pid > 0 && proc_name(pid, &name, UInt32(name.count)) > 0 && names.contains(String(cString: name))
        }
    }

    private static func established(pid: pid_t, interfaceIndex index: Int) -> Int {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return 0 }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard used > 0 else { return 0 }
        var count = 0
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == SOCKINFO_TCP else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard tcp.tcpsi_state == TSI_S_ESTABLISHED else { continue }
            if linkScope(tcp.tcpsi_ini.insi_laddr.ina_6) == index { count += 1 }
        }
        return count
    }

    /// The interface a link-local IPv6 address belongs to: the kernel keeps it in bytes 2–3 (KAME's
    /// embedded scope). 0 for any other address.
    public static func linkScope(_ address: in6_addr) -> Int {
        var a = address
        return withUnsafeBytes(of: &a) { b in
            b[0] == 0xfe && b[1] & 0xc0 == 0x80 ? Int(b[2]) << 8 | Int(b[3]) : 0
        }
    }
}
