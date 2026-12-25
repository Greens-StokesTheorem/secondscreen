import Foundation
import Darwin

/// Lists usable IPv4 addresses on active interfaces and labels the common cases
/// (LAN vs Tailscale) so the startup banner can print the right URLs.
struct NetAddress {
    let interface: String
    let ip: String
    let label: String
}

enum NetInfo {
    static func ipv4Addresses() -> [NetAddress] {
        var results: [NetAddress] = []
        var seen = Set<String>()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }

        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let status = getnameinfo(addr, socklen_t(addr.pointee.sa_len),
                                     &host, socklen_t(host.count),
                                     nil, 0, NI_NUMERICHOST)
            guard status == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: current.pointee.ifa_name)
            guard !ip.hasPrefix("169.254."), ip != "0.0.0.0" else { continue }
            let key = "\(name)/\(ip)"
            guard seen.insert(key).inserted else { continue }

            let label: String
            if isTailscale(ip) {
                label = "Tailscale"
            } else if isPrivate(ip) {
                label = "LAN"
            } else {
                label = "Network"
            }
            results.append(NetAddress(interface: name, ip: ip, label: label))
        }

        // LAN first, Tailscale after, then other.
        func rank(_ a: NetAddress) -> Int {
            switch a.label {
            case "LAN": return 0
            case "Tailscale": return 1
            default: return 2
            }
        }
        results.sort { lhs, rhs in
            if rank(lhs) != rank(rhs) { return rank(lhs) < rank(rhs) }
            if lhs.interface != rhs.interface { return lhs.interface < rhs.interface }
            return lhs.ip < rhs.ip
        }
        return results
    }

    /// Probes all candidate addresses in parallel (80 ms timeout) so an unreachable
    /// stale alias cannot delay startup or the URL banner by 250 ms.
    static func reachableAddresses(port: UInt16, timeoutMS: Int32 = 80) -> [NetAddress] {
        let all = ipv4Addresses()
        guard !all.isEmpty else { return [] }
        let lock = NSLock()
        var reachable = Set<String>()
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        for address in all {
            group.enter()
            queue.async {
                if isReachable(ip: address.ip, port: port, timeoutMS: timeoutMS) {
                    lock.lock()
                    reachable.insert(address.ip)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.wait()
        return all.filter { reachable.contains($0.ip) }
    }

    static func isReachable(ip: String, port: UInt16, timeoutMS: Int32) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        guard inet_pton(AF_INET, ip, &address.sin_addr) == 1 else { return false }

        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result == 0 { return true }
        guard errno == EINPROGRESS else { return false }

        var pollDescriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollResult = poll(&pollDescriptor, 1, timeoutMS)
        guard pollResult > 0 else { return false }
        var socketError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else { return false }
        return socketError == 0
    }

    private static func octets(_ ip: String) -> [Int]? {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        return parts.count == 4 ? parts : nil
    }

    /// 100.64.0.0/10 — the shared address space Tailscale hands out.
    private static func isTailscale(_ ip: String) -> Bool {
        guard let o = octets(ip) else { return false }
        return o[0] == 100 && o[1] >= 64 && o[1] <= 127
    }

    private static func isPrivate(_ ip: String) -> Bool {
        guard let o = octets(ip) else { return false }
        if o[0] == 10 { return true }
        if o[0] == 192 && o[1] == 168 { return true }
        if o[0] == 172 && o[1] >= 16 && o[1] <= 31 { return true }
        return false
    }
}
