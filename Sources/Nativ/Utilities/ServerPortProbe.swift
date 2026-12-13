import Darwin
import Foundation

enum ServerEndpointAvailability: Error, Equatable {
    case available
    case addressInUse
    case invalidAddress
}

struct ReservedServerPort {
    let port: Int
    let socket: FileHandle
}

enum ServerPortProbe {
    static func availability(host: String, port: Int) -> ServerEndpointAvailability {
        switch bindListener(host: host, port: port) {
        case .success(let listener):
            try? listener.close()
            return .available
        case .failure(let reason): return reason
        }
    }

    /// Keep the chosen socket until the child inherits it, so a competing process cannot win a probe-to-bind race.
    static func reserve(host: String, preferredPort: Int) throws -> ReservedServerPort {
        guard (1...65_535).contains(preferredPort) else { throw ServerEndpointAvailability.invalidAddress }
        let last = min(preferredPort + 10, 65_535)
        let first = last - 10
        let ports = Array(preferredPort...last) + (first..<preferredPort).reversed()
        for port in ports {
            switch bindListener(host: host, port: port) {
            case .success(let socket): return ReservedServerPort(port: port, socket: socket)
            case .failure(.addressInUse): continue
            case .failure(let reason): throw reason
            }
        }
        throw ServerEndpointAvailability.addressInUse
    }

    private static func bindListener(host: String, port: Int) -> Result<FileHandle, ServerEndpointAvailability> {
        guard (1...65_535).contains(port) else { return .failure(.invalidAddress) }
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICSERV
        hints.ai_family = host.contains(":") ? AF_INET6 : AF_INET
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var addresses: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &addresses) == 0, let firstAddress = addresses else {
            return .failure(.invalidAddress)
        }
        defer { freeaddrinfo(firstAddress) }
        var reason = ServerEndpointAvailability.invalidAddress
        var address: UnsafeMutablePointer<addrinfo>? = firstAddress
        while let candidate = address {
            let info = candidate.pointee
            address = info.ai_next
            let descriptor = socket(info.ai_family, info.ai_socktype, info.ai_protocol)
            guard descriptor >= 0 else { continue }
            var reuseAddress: Int32 = 1
            guard fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0,
                  setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuseAddress, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                close(descriptor)
                return .failure(.invalidAddress)
            }
            if Darwin.bind(descriptor, info.ai_addr, info.ai_addrlen) == 0, listen(descriptor, SOMAXCONN) == 0 {
                return .success(FileHandle(fileDescriptor: descriptor, closeOnDealloc: true))
            }
            if errno == EADDRINUSE { reason = .addressInUse }
            close(descriptor)
        }
        return .failure(reason)
    }
}
