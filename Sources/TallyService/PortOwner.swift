import Darwin
import Foundation

/// The process that listens on a local TCP port.
struct PortOwner: Equatable {
    /// Nil when the process belongs to another user.
    var pid: pid_t?
    var program: URL?

    static func of(port: UInt16) -> PortOwner? {
        for pid in processes() where listens(pid, on: port) {
            return PortOwner(pid: pid, program: program(of: pid))
        }
        // macOS shows only this user's sockets, so another user's server is noticed by its answer.
        return accepts(port) ? PortOwner() : nil
    }

    private static func processes() -> [pid_t] {
        // Some processes may start between the two calls.
        var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return Array(pids.prefix(Int(max(0, count))))
    }

    private static func program(of pid: pid_t) -> URL? {
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        return length > 0 ? URL(filePath: String(decoding: path.prefix(Int(length)), as: UTF8.self)) : nil
    }

    private static func listens(_ pid: pid_t, on port: UInt16) -> Bool {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return false }
        var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / MemoryLayout<proc_fdinfo>.stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, size)
        return files.prefix(Int(max(0, used)) / MemoryLayout<proc_fdinfo>.stride).contains { file in
            guard file.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) else { return false }
            var info = socket_fdinfo()
            let size = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_kind == Int32(SOCKINFO_TCP) else { return false }
            let tcp = info.psi.soi_proto.pri_tcp
            return tcp.tcpsi_state == Int32(TSI_S_LISTEN) && UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport).byteSwapped == port
        }
    }

    private static func accepts(_ port: UInt16) -> Bool {
        let socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard socket >= 0 else { return false }
        defer { close(socket) }
        // A program that holds the port without answering must not hold up the app too.
        guard fcntl(socket, F_SETFL, O_NONBLOCK) == 0 else { return false }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
        guard !connected else { return true }
        guard errno == EINPROGRESS else { return false }
        var waiting = pollfd(fd: socket, events: Int16(POLLOUT), revents: 0)
        guard poll(&waiting, 1, 250) == 1 else { return false }
        var error: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(socket, SOL_SOCKET, SO_ERROR, &error, &length) == 0 && error == 0
    }
}
