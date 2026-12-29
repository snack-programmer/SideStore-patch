//
//  DirectLockdownTransport.swift
//  SideStore
//
//  Ported from SlopStore develop commit 920ed206 (AGPL-3.0); repository
//  LICENSE and copyright notices are retained.
//  Local modifications: explicit source address bind(::ffff:<source IPv4>:0)
//  before connecting to the IPv4-mapped destination; comments adapted to
//  SideStore-patch.
//
//  Reaches this iPhone's own lockdownd without a loopback VPN, using the
//  transport described by zhosix/ldprobe.
//
//  The sandbox refuses ordinary connections to port 62078 and, from iOS 26.4,
//  lockdownd refuses connections whose source is a loopback VPN peer. A
//  dual-stack socket pinned to lo0 reaches the device locally, while the
//  IPv4-mapped destination is one of this device's own on-link addresses so
//  lockdownd accepts the source.
//
//  This needs Wi-Fi (en*) or Personal Hotspot (bridge*). Cellular interfaces
//  are point-to-point and do not loop back locally; Airplane Mode has no
//  usable interface either.
//

import Darwin
import Foundation

/// Which on-link interface Direct Lockdown should source its connections from.
enum DirectLockdownSourcePreference: String, CaseIterable, Identifiable, Hashable, Sendable {
    case automatic
    case wifi
    case personalHotspot

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: return "Automatic"
        case .wifi: return "Wi-Fi"
        case .personalHotspot: return "Personal Hotspot"
        }
    }
}

/// One of this device's own on-link IPv4 interfaces that lockdownd accepts as
/// the source of a direct connection.
struct DirectLockdownSource: Sendable, Hashable, Identifiable {
    enum Role: String, Hashable, Sendable {
        case wifi
        case personalHotspot

        var title: String {
            switch self {
            case .wifi: return "Wi-Fi"
            case .personalHotspot: return "Personal Hotspot"
            }
        }
    }

    let name: String
    let ipv4: String
    let role: Role

    var id: String { "\(name)|\(ipv4)" }

    /// e.g. `en0 (192.168.1.20)`.
    var interfaceDescription: String { "\(name) (\(ipv4))" }

    /// e.g. `Wi-Fi (en0)`.
    var displayName: String { "\(role.title) (\(name))" }
}

/// A raw IPv4 interface as reported by `getifaddrs`.
struct DirectLockdownInterface: Sendable, Equatable {
    let name: String
    let ipv4: String
    let flags: UInt32

    var isUp: Bool { flags & UInt32(IFF_UP) != 0 }
    var isRunning: Bool { flags & UInt32(IFF_RUNNING) != 0 }
    var isLoopback: Bool { flags & UInt32(IFF_LOOPBACK) != 0 }
    var isPointToPoint: Bool { flags & UInt32(IFF_POINTOPOINT) != 0 }
}

struct DirectLockdownProbeResult: Sendable, Equatable {
    let isReachable: Bool
    let errorDescription: String?

    static let reachable = DirectLockdownProbeResult(isReachable: true, errorDescription: nil)
    static func unreachable(_ reason: String) -> DirectLockdownProbeResult {
        DirectLockdownProbeResult(isReachable: false, errorDescription: reason)
    }
}

enum DirectLockdownTransportError: Error, LocalizedError, CustomStringConvertible {
    case socketCreationFailed(Int32)
    case optionFailed(String, Int32)
    case loopbackInterfaceUnavailable
    case invalidAddress(String)
    case connectFailed(Int32)
    case timedOut
    case ioFailed(Int32)

    var description: String {
        switch self {
        case .socketCreationFailed(let code):
            return "Could not create a socket (\(Self.posixDescription(code)))."
        case .optionFailed(let option, let code):
            return "Could not configure \(option) (\(Self.posixDescription(code)))."
        case .loopbackInterfaceUnavailable:
            return "The loopback interface (lo0) is unavailable."
        case .invalidAddress(let address):
            return "Invalid IPv4 source address: \(address)."
        case .connectFailed(let code):
            return "Could not connect to lockdownd (\(Self.posixDescription(code)))."
        case .timedOut:
            return "Timed out connecting to lockdownd."
        case .ioFailed(let code):
            return "Socket I/O failed (\(Self.posixDescription(code)))."
        }
    }

    var errorDescription: String? { description }

    private static func posixDescription(_ code: Int32) -> String {
        String(cString: strerror(code))
    }
}

/// Small helpers for the blocking sockets used by the direct transport and its
/// local usbmuxd relay. Timeouts are applied with `poll`, so descriptors stay
/// usable by callers that expect blocking I/O.
enum DirectLockdownSocketIO {
    static func sendAll(_ fd: Int32, data: Data, timeoutMs: Int32 = 5_000) -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(1, timeoutMs)) / 1_000
        return data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let written = Darwin.send(fd, base.advanced(by: offset), data.count - offset, 0)
                if written > 0 {
                    offset += written
                    continue
                }
                let error = errno
                if error == EINTR { continue }
                if error == EAGAIN || error == EWOULDBLOCK {
                    let remaining = Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1_000)
                    guard remaining > 0 else { return false }
                    var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    let polled = poll(&descriptor, 1, remaining)
                    if polled > 0 { continue }
                    return false
                }
                return false
            }
            return true
        }
    }

    static func receiveExactly(_ fd: Int32, count: Int, timeoutMs: Int32 = 5_000) -> Data? {
        guard count >= 0 else { return nil }
        if count == 0 { return Data() }
        let deadline = ProcessInfo.processInfo.systemUptime + Double(max(1, timeoutMs)) / 1_000
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let remaining = Int32((deadline - ProcessInfo.processInfo.systemUptime) * 1_000)
            guard remaining > 0 else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let polled = poll(&descriptor, 1, remaining)
            if polled == 0 { return nil }
            if polled < 0 {
                if errno == EINTR { continue }
                return nil
            }
            let received = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
            }
            if received > 0 {
                offset += received
                continue
            }
            if received == 0 { return nil }
            let error = errno
            if error == EINTR || error == EAGAIN || error == EWOULDBLOCK { continue }
            return nil
        }
        return data
    }
}

enum DirectLockdownTransport {
    static let lockdowndPort: UInt16 = 62078
    static let defaultConnectTimeoutMs: Int32 = 2_500
    static let defaultProbeTimeoutMs: Int32 = 1_000

    /// Whether an interface can source a direct connection to lockdownd.
    /// Only Wi-Fi (`en*`) and the Personal Hotspot bridge (`bridge*`) qualify.
    /// Loopback, cellular (`pdp*`), tunnels (`utun*`/`ipsec*`), link-local and
    /// Apple's internal interfaces are not usable.
    static func isCandidateInterfaceName(_ name: String) -> Bool {
        guard !name.hasPrefix("ap") else { return false }
        return name.hasPrefix("en") || name.hasPrefix("bridge")
    }

    /// All candidate interfaces currently present, ordered Wi-Fi first (`en0`
    /// before other Wi-Fi interfaces), then the Personal Hotspot bridge.
    static func candidates(
        preference: DirectLockdownSourcePreference = .automatic,
        interfaces: [DirectLockdownInterface]? = nil
    ) -> [DirectLockdownSource] {
        let all = interfaces ?? currentInterfaces()
        let usable = all.filter { interface in
            guard interface.isUp, interface.isRunning,
                  !interface.isLoopback, !interface.isPointToPoint,
                  isCandidateInterfaceName(interface.name) else { return false }
            return !interface.ipv4.hasPrefix("127.")
                && !interface.ipv4.hasPrefix("169.254.")
                && interface.ipv4 != "0.0.0.0"
                && interface.ipv4 != "255.255.255.255"
        }

        let wifi = usable.filter { $0.name.hasPrefix("en") }
        let hotspot = usable.filter { $0.name.hasPrefix("bridge") }
        let ordered: [DirectLockdownInterface]
        switch preference {
        case .automatic:
            ordered = wifi.filter { $0.name == "en0" }
                + wifi.filter { $0.name != "en0" }
                + hotspot
        case .wifi:
            ordered = wifi.filter { $0.name == "en0" } + wifi.filter { $0.name != "en0" }
        case .personalHotspot:
            ordered = hotspot
        }

        return ordered.map {
            DirectLockdownSource(
                name: $0.name,
                ipv4: $0.ipv4,
                role: $0.name.hasPrefix("bridge") ? .personalHotspot : .wifi
            )
        }
    }

    /// Reads the current IPv4 interface list from the kernel.
    static func currentInterfaces() -> [DirectLockdownInterface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }

        var interfaces: [DirectLockdownInterface] = []
        var cursor = first
        while let pointer = cursor {
            defer { cursor = pointer.pointee.ifa_next }
            let entry = pointer.pointee
            guard let address = entry.ifa_addr,
                  Int32(address.pointee.sa_family) == AF_INET,
                  Int(address.pointee.sa_len) >= MemoryLayout<sockaddr_in>.size else { continue }

            var sin = sockaddr_in()
            withUnsafeBytes(of: address.pointee) { raw in
                withUnsafeMutableBytes(of: &sin) { destination in
                    destination.copyMemory(from: UnsafeRawBufferPointer(start: raw.baseAddress, count: MemoryLayout<sockaddr_in>.size))
                }
            }
            var rawAddress = sin.sin_addr
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &rawAddress, &text, socklen_t(text.count)) != nil else { continue }

            interfaces.append(DirectLockdownInterface(
                name: String(cString: entry.ifa_name),
                ipv4: String(cString: text),
                flags: entry.ifa_flags
            ))
        }
        return interfaces
    }

    /// Opens a blocking, connected socket to `port` on this device's lockdownd
    /// or one of its services, sourced from `source`.
    ///
    /// The caller owns the returned descriptor.
    static func openSocket(
        to source: DirectLockdownSource,
        port: UInt16,
        timeoutMs: Int32 = defaultConnectTimeoutMs
    ) throws -> Int32 {
        let fd = socket(AF_INET6, SOCK_STREAM, 0)
        guard fd >= 0 else { throw DirectLockdownTransportError.socketCreationFailed(errno) }
        var connected = false
        defer { if !connected { close(fd) } }

        var noSigPipe: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw DirectLockdownTransportError.optionFailed("SO_NOSIGPIPE", errno)
        }

        // Dual-stack, so an IPv4-mapped destination is carried as IPv4.
        var v6Only: Int32 = 0
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6Only,
                         socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw DirectLockdownTransportError.optionFailed("IPV6_V6ONLY", errno)
        }

        // Deliver the connection locally, which is what gets past the sandbox's
        // port-62078 rule.
        var loopbackIndex = if_nametoindex("lo0")
        guard loopbackIndex != 0 else { throw DirectLockdownTransportError.loopbackInterfaceUnavailable }
        guard setsockopt(fd, IPPROTO_IPV6, IPV6_BOUND_IF, &loopbackIndex,
                         socklen_t(MemoryLayout<UInt32>.size)) == 0 else {
            throw DirectLockdownTransportError.optionFailed("IPV6_BOUND_IF", errno)
        }

        var sourceAddress = sockaddr_in6()
        sourceAddress.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sourceAddress.sin6_family = sa_family_t(AF_INET6)
        sourceAddress.sin6_port = 0
        let mapped = "::ffff:\(source.ipv4)"
        guard mapped.withCString({ inet_pton(AF_INET6, $0, &sourceAddress.sin6_addr) }) == 1 else {
            throw DirectLockdownTransportError.invalidAddress(source.ipv4)
        }
        let bound = withUnsafePointer(to: &sourceAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bound == 0 else {
            throw DirectLockdownTransportError.optionFailed("bind", errno)
        }

        var destination = sockaddr_in6()
        destination.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        destination.sin6_family = sa_family_t(AF_INET6)
        destination.sin6_port = port.bigEndian
        guard mapped.withCString({ inet_pton(AF_INET6, $0, &destination.sin6_addr) }) == 1 else {
            throw DirectLockdownTransportError.invalidAddress(source.ipv4)
        }

        let flags = fcntl(fd, F_GETFL, 0)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw DirectLockdownTransportError.optionFailed("O_NONBLOCK", errno)
        }

        let result = withUnsafePointer(to: &destination) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        if result != 0 {
            let error = errno
            if error != EINPROGRESS && error != EWOULDBLOCK {
                throw DirectLockdownTransportError.connectFailed(error)
            }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let polled = poll(&descriptor, 1, timeoutMs)
            if polled == 0 { throw DirectLockdownTransportError.timedOut }
            if polled < 0 { throw DirectLockdownTransportError.connectFailed(errno) }

            var socketError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length) == 0 else {
                throw DirectLockdownTransportError.connectFailed(errno)
            }
            guard socketError == 0 else {
                throw DirectLockdownTransportError.connectFailed(socketError)
            }
        }

        guard fcntl(fd, F_SETFL, flags) == 0 else {
            throw DirectLockdownTransportError.optionFailed("restore flags", errno)
        }
        connected = true
        return fd
    }

    /// Sends an unauthenticated `QueryType` request to lockdownd through
    /// `source`. This proves that lockdownd accepts direct connections from the
    /// interface without needing a pairing record.
    static func probe(
        _ source: DirectLockdownSource,
        port: UInt16 = lockdowndPort,
        timeoutMs: Int32 = defaultProbeTimeoutMs
    ) -> DirectLockdownProbeResult {
        let fd: Int32
        do {
            fd = try openSocket(to: source, port: port, timeoutMs: timeoutMs)
        } catch {
            return .unreachable(error.localizedDescription)
        }
        defer { close(fd) }

        guard let body = try? PropertyListSerialization.data(
            fromPropertyList: ["Label": "SideStore", "Request": "QueryType"],
            format: .xml,
            options: 0
        ) else {
            return .unreachable("Could not encode a lockdown QueryType request.")
        }
        var length = UInt32(body.count).bigEndian
        var frame = Data(bytes: &length, count: 4)
        frame.append(body)

        guard DirectLockdownSocketIO.sendAll(fd, data: frame, timeoutMs: timeoutMs) else {
            return .unreachable("Could not send a QueryType request to lockdownd.")
        }
        guard let header = DirectLockdownSocketIO.receiveExactly(fd, count: 4, timeoutMs: timeoutMs) else {
            return .unreachable("lockdownd did not answer the QueryType request.")
        }
        let responseLength = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
        guard responseLength > 0, responseLength <= 65_536,
              let responseData = DirectLockdownSocketIO.receiveExactly(
                fd, count: Int(responseLength), timeoutMs: timeoutMs
              ),
              let response = try? PropertyListSerialization.propertyList(
                from: responseData, format: nil
              ) as? [String: Any] else {
            return .unreachable("lockdownd returned an unreadable QueryType response.")
        }

        guard response["Type"] as? String == "com.apple.mobile.lockdown" else {
            return .unreachable("The direct connection did not reach lockdownd.")
        }
        return .reachable
    }
}
