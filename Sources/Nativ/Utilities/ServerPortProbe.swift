import Darwin
import Foundation

enum ServerEndpointAvailability: Error, Equatable {
    case available
    case addressInUse
    case invalidAddress
}

struct ReservedServerPort {
    let port: Int
    // Keep host descriptors alive while the embedded process runs. Darwin can abort connections if
    // the sender closes the last installed descriptor while sockets are still in SCM_RIGHTS transit.
    fileprivate let sockets: [FileHandle]
    let handoff: FileHandle

    func close() {
        try? handoff.close()
        for socket in sockets { try? socket.close() }
    }
}

enum ServerPortProbe {
    static func availability(host: String, port: Int) -> ServerEndpointAvailability {
        do {
            let sockets = try listeners(host: host, port: port)
            for socket in sockets { try? socket.close() }
            return .available
        } catch ServerEndpointAvailability.addressInUse { return .addressInUse }
        catch { return .invalidAddress }
    }

    static func reserve(host: String, preferredPort: Int) throws -> ReservedServerPort {
        guard (1...65_535).contains(preferredPort) else { throw ServerEndpointAvailability.invalidAddress }
        let last = min(preferredPort + 10, 65_535)
        let first = last - 10
        let ports = Array(preferredPort...last) + (first..<preferredPort).reversed()
        for port in ports {
            do {
                let sockets = try listeners(host: host, port: port)
                return try ReservedServerPort(port: port, sockets: sockets, handoff: transfer(sockets))
            } catch ServerEndpointAvailability.addressInUse { continue }
        }
        throw ServerEndpointAvailability.addressInUse
    }

    private static func listeners(host: String, port: Int) throws -> [FileHandle] {
        guard (1...65_535).contains(port) else { throw ServerEndpointAvailability.invalidAddress }
        let requested = try address(host, port: port)
        let ipv6 = requested.ss_family == AF_INET6
        let wildcard = try address(ipv6 ? "::" : "0.0.0.0", port: port)
        var lhs = requested, rhs = wildcard
        let isWildcard = memcmp(&lhs, &rhs, Int(requested.ss_len)) == 0
        var result: [FileHandle] = []
        do {
            // An exclusive bind catches a listener on an overlapping wildcard or concrete address.
            result.append(try bind(requested, reuse: false))
        } catch ServerEndpointAvailability.addressInUse {
            // TIME_WAIT can also reject that bind. With reuse, an exact bind still rejects a live listener
            // on its exact address. Test both sides of the overlap before allowing immediate reuse.
            let wildListener = try bind(wildcard, reuse: true)
            if isWildcard {
                result.append(wildListener)
            } else {
                return try withExtendedLifetime(wildListener) { [try bind(requested, reuse: true)] }
            }
        }
        if isWildcard {
            // Darwin permits a new specific SO_REUSEADDR listener to shadow even an exclusive wildcard.
            // Serve the app's precise loopback address ourselves for the entire lifetime of this session.
            result.append(try bind(address(ipv6 ? "::1" : "127.0.0.1", port: port), reuse: true))
            if ipv6 {
                var v6Only: Int32 = 0
                var length = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(result[0].fileDescriptor, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only, &length) == 0 else {
                    throw ServerEndpointAvailability.invalidAddress
                }
                if v6Only == 0 {
                    result.append(try bind(address("127.0.0.1", port: port), reuse: true))
                }
            }
        }
        return result
    }

    private static func address(_ host: String, port: Int) throws -> sockaddr_storage {
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICSERV
        hints.ai_family = host.contains(":") ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var addresses: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &addresses) == 0, let addresses else {
            throw ServerEndpointAvailability.invalidAddress
        }
        defer { freeaddrinfo(addresses) }
        var result = sockaddr_storage()
        let info = addresses.pointee
        guard let addr = info.ai_addr, info.ai_addrlen <= MemoryLayout<sockaddr_storage>.size else {
            throw ServerEndpointAvailability.invalidAddress
        }
        memcpy(&result, addr, Int(info.ai_addrlen))
        return result
    }

    private static func bind(_ address: sockaddr_storage, reuse: Bool) throws -> FileHandle {
        var address = address
        let length = socklen_t(address.ss_len)
        let fd = Darwin.socket(Int32(address.ss_family), SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { throw ServerEndpointAvailability.invalidAddress }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var reuseAddress: Int32 = reuse ? 1 : 0
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0,
              setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuseAddress, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw ServerEndpointAvailability.invalidAddress
        }
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
        }
        guard status == 0, listen(fd, SOMAXCONN) == 0 else {
            throw errno == EADDRINUSE ? ServerEndpointAvailability.addressInUse : .invalidAddress
        }
        return handle
    }

    /// Foundation.Process can pass stdin to the child. Use that single descriptor as a socket-activation channel.
    private static func transfer(_ listeners: [FileHandle]) throws -> FileHandle {
        var pair: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &pair) == 0 else { throw ServerEndpointAvailability.invalidAddress }
        let receiver = FileHandle(fileDescriptor: pair[0], closeOnDealloc: true)
        defer { close(pair[1]) }
        guard fcntl(pair[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(pair[1], F_SETFD, FD_CLOEXEC) == 0 else {
            throw ServerEndpointAvailability.invalidAddress
        }
        // Darwin uses 32-bit alignment for cmsghdr and SCM_RIGHTS data, including on arm64.
        let headerSize = MemoryLayout<cmsghdr>.size
        let bytes = headerSize + listeners.count * MemoryLayout<Int32>.size
        let control = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: MemoryLayout<cmsghdr>.alignment)
        defer { control.deallocate() }
        control.storeBytes(of: cmsghdr(cmsg_len: socklen_t(bytes), cmsg_level: SOL_SOCKET, cmsg_type: SCM_RIGHTS), as: cmsghdr.self)
        for (index, listener) in listeners.enumerated() {
            control.storeBytes(of: listener.fileDescriptor, toByteOffset: headerSize + index * MemoryLayout<Int32>.size, as: Int32.self)
        }
        var count = UInt8(listeners.count)
        let sent = withExtendedLifetime(listeners) {
            withUnsafeMutablePointer(to: &count) { byte in
                var vector = iovec(iov_base: byte, iov_len: 1)
                return withUnsafeMutablePointer(to: &vector) { buffer in
                    var message = msghdr()
                    message.msg_iov = buffer
                    message.msg_iovlen = 1
                    message.msg_control = control
                    message.msg_controllen = socklen_t(bytes)
                    return sendmsg(pair[1], &message, 0)
                }
            }
        }
        guard sent == 1 else { throw ServerEndpointAvailability.invalidAddress }
        return receiver
    }
}
