//
//  DirectLockdownUsbmuxdProxy.swift
//  SideStore
//
//  Ported from SlopStore develop commit 920ed206 (AGPL-3.0); repository
//  LICENSE and copyright notices are retained.
//  Local modifications: comments adapted from libimobiledevice to the idevice
//  gateway's usbmuxd provider; relay protocol and lifecycle behavior otherwise
//  match the SlopStore implementation.
//
//  A small usbmuxd-compatible relay used by the idevice gateway's
//  usbmuxd provider in Direct Lockdown mode.
//
//  The idevice gateway normally reaches classic lockdownd through a TCP
//  provider pointed at the VPN peer. Direct Lockdown instead swaps in the
//  gateway's usbmuxd provider: this proxy speaks the usbmuxd protocol locally
//  and bridges each `Connect` over DirectLockdownTransport.
//
//  Only the messages needed for a single local device are implemented:
//  ListDevices, ReadPairRecord, ReadBUID, Listen and Connect.
//

import Darwin
import Foundation

struct DirectLockdownProxyConfiguration: Sendable {
    let pairingData: Data
    let udid: String
    let systemBUID: String
    /// Resolves the candidate interfaces at the time a service is connected.
    let sourceProvider: @Sendable () -> [DirectLockdownSource]
}

final class DirectLockdownUsbmuxdProxy: @unchecked Sendable {
    private static let headerLength = 16
    private static let maximumFrameLength = 1_048_576
    private static let resultMessage: UInt32 = 1
    private static let plistMessage: UInt32 = 8
    private static let plistVersion: UInt32 = 1

    private let lock = NSLock()
    private let acceptQueue = DispatchQueue(label: "sidestore.direct-lockdown.accept", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "sidestore.direct-lockdown.io", qos: .userInitiated, attributes: .concurrent)
    private let acceptGroup = DispatchGroup()
    private let clientGroup = DispatchGroup()

    private var listenerFD: Int32 = -1
    private var listeningPort: UInt16 = 0
    private var stopped = true
    private var generation: UInt64 = 0
    private var configuration: DirectLockdownProxyConfiguration?
    private var clientFDs = Set<Int32>()
    private var latestSource: DirectLockdownSource?

    /// The port the local usbmuxd relay is listening on, or nil when stopped.
    var port: UInt16? {
        lock.withLock { stopped ? nil : listeningPort }
    }

    var isRunning: Bool { port != nil }

    /// The interface that most recently carried a successful upstream
    /// connection. Useful for diagnostics; candidates are still retried per
    /// connection, so this is only a hint.
    var lastConnectedSource: DirectLockdownSource? {
        lock.withLock { latestSource }
    }

    /// Starts the local relay. Any previous relay is stopped first.
    func start(configuration: DirectLockdownProxyConfiguration) throws -> UInt16 {
        stop()

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw DirectLockdownTransportError.socketCreationFailed(errno)
        }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &address.sin_addr)

        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 32) == 0 else {
            let code = errno
            close(fd)
            throw DirectLockdownTransportError.ioFailed(code)
        }

        var boundAddress = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &boundAddress) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0 else {
            let code = errno
            close(fd)
            throw DirectLockdownTransportError.ioFailed(code)
        }
        let port = UInt16(bigEndian: boundAddress.sin_port)

        let newGeneration: UInt64 = lock.withLock {
            self.generation &+= 1
            self.configuration = configuration
            self.listenerFD = fd
            self.listeningPort = port
            self.latestSource = nil
            self.stopped = false
            self.acceptGroup.enter()
            return self.generation
        }

        debugLog("[DirectLockdown] usbmuxd relay listening on 127.0.0.1:\(port)")
        acceptQueue.async { [weak self] in
            self?.acceptLoop(listeningFD: fd, generation: newGeneration)
        }
        return port
    }

    /// Stops the relay and all in-flight relayed connections.
    func stop() {
        let listeningFD: Int32
        let clients: [Int32]
        let wasRunning: Bool

        lock.lock()
        wasRunning = !stopped
        stopped = true
        listeningFD = listenerFD
        listenerFD = -1
        listeningPort = 0
        configuration = nil
        clients = Array(clientFDs)
        lock.unlock()

        guard wasRunning else { return }

        if listeningFD >= 0 {
            _ = shutdown(listeningFD, SHUT_RDWR)
        }
        for client in clients {
            _ = shutdown(client, SHUT_RDWR)
        }

        _ = acceptGroup.wait(timeout: .now() + 2)
        _ = clientGroup.wait(timeout: .now() + 2)
        debugLog("[DirectLockdown] usbmuxd relay stopped")
    }

    // MARK: Accepting usbmuxd clients

    private func isActive(_ generation: UInt64) -> Bool {
        lock.withLock { !stopped && self.generation == generation }
    }

    private func acceptLoop(listeningFD: Int32, generation: UInt64) {
        defer {
            close(listeningFD)
            acceptGroup.leave()
        }

        while isActive(generation) {
            var descriptor = pollfd(fd: listeningFD, events: Int16(POLLIN), revents: 0)
            let polled = poll(&descriptor, 1, 200)
            if polled < 0 {
                if errno == EINTR { continue }
                break
            }
            if polled == 0 { continue }
            if descriptor.revents & Int16(POLLNVAL | POLLERR) != 0 { break }
            if !isActive(generation) { break }

            let client = accept(listeningFD, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                if !isActive(generation) { break }
                continue
            }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            lock.lock()
            if stopped || self.generation != generation {
                lock.unlock()
                close(client)
                break
            }
            clientFDs.insert(client)
            clientGroup.enter()
            lock.unlock()

            ioQueue.async { [weak self] in
                guard let self else { return }
                defer {
                    self.lock.withLock { _ = self.clientFDs.remove(client) }
                    close(client)
                    self.clientGroup.leave()
                }
                self.serve(client, generation: generation)
            }
        }
    }

    // MARK: usbmuxd packets

    private func readFrame(from fd: Int32) -> (tag: UInt32, plist: [String: Any])? {
        guard let header = readExactly(from: fd, count: Self.headerLength) else { return nil }
        let length = header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).littleEndian }
        let tag = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian }
        guard length >= UInt32(Self.headerLength), length <= UInt32(Self.maximumFrameLength) else {
            debugLog("[DirectLockdown] rejecting usbmuxd frame with invalid length \(length)")
            return nil
        }
        let bodyLength = Int(length) - Self.headerLength
        let body = bodyLength > 0 ? readExactly(from: fd, count: bodyLength) : Data()
        guard let body,
              let plist = try? PropertyListSerialization.propertyList(
                from: body, options: [], format: nil
              ) as? [String: Any] else {
            return nil
        }
        return (tag, plist)
    }

    private func readExactly(from fd: Int32, count: Int) -> Data? {
        var data = Data(count: count)
        var offset = 0
        while offset < count {
            let received = data.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(fd, base.advanced(by: offset), count - offset, 0)
            }
            if received > 0 {
                offset += received
                continue
            }
            if received == 0 { return nil }
            if errno == EINTR { continue }
            return nil
        }
        return data
    }

    @discardableResult
    private func sendFrame(_ plist: [String: Any], tag: UInt32, to fd: Int32) -> Bool {
        guard let body = try? PropertyListSerialization.data(
            fromPropertyList: plist, format: .xml, options: 0
        ) else { return false }
        var length = UInt32(Self.headerLength + body.count).littleEndian
        var version = Self.plistVersion.littleEndian
        var message = Self.plistMessage.littleEndian
        var packetTag = tag.littleEndian
        var packet = Data()
        withUnsafeBytes(of: &length) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &version) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &message) { packet.append(contentsOf: $0) }
        withUnsafeBytes(of: &packetTag) { packet.append(contentsOf: $0) }
        packet.append(body)
        return DirectLockdownSocketIO.sendAll(fd, data: packet)
    }

    @discardableResult
    private func sendResult(_ number: UInt32, tag: UInt32, to fd: Int32) -> Bool {
        sendFrame(["MessageType": "Result", "Number": number], tag: tag, to: fd)
    }

    // MARK: Message handling

    private func serve(_ client: Int32, generation: UInt64) {
        while isActive(generation) {
            guard let (tag, plist) = readFrame(from: client) else { return }
            let messageType = plist["MessageType"] as? String ?? ""

            switch messageType {
            case "ListDevices":
                guard let configuration = currentConfiguration() else {
                    _ = sendResult(1, tag: tag, to: client)
                    continue
                }
                let device: [String: Any] = [
                    "DeviceID": 1,
                    "Properties": [
                        "ConnectionType": "USB",
                        "DeviceID": 1,
                        "ProductID": 4776,
                        "LocationID": 0,
                        "SerialNumber": configuration.udid
                    ]
                ]
                // A raw plist (not a Result) is how libusbmuxd expects the
                // device list answer. A Result here would make the library
                // discard the DeviceList dictionary.
                guard sendFrame(["DeviceList": [device]], tag: tag, to: client) else { return }

            case "ReadPairRecord":
                guard let configuration = currentConfiguration(),
                      sendFrame(["PairRecordData": configuration.pairingData], tag: tag, to: client) else {
                    return
                }

            case "ReadBUID":
                guard let configuration = currentConfiguration(),
                      sendFrame(["BUID": configuration.systemBUID], tag: tag, to: client) else {
                    return
                }

            case "Listen":
                guard sendResult(0, tag: tag, to: client) else { return }

            case "SavePairRecord", "DeletePairRecord":
                guard sendResult(0, tag: tag, to: client) else { return }

            case "Connect":
                let rawPort = (plist["PortNumber"] as? NSNumber)?.uint16Value ?? 0
                let port = UInt16(bigEndian: rawPort)
                debugLog("[DirectLockdown] usbmuxd Connect request for port \(port)")
                guard let target = openTarget(port: port) else {
                    _ = sendResult(1, tag: tag, to: client)
                    continue
                }
                guard sendResult(0, tag: tag, to: client) else {
                    close(target)
                    return
                }
                bridge(client: client, target: target, generation: generation)
                return

            default:
                debugLog("[DirectLockdown] unsupported usbmuxd message '\(messageType)'")
                guard sendResult(1, tag: tag, to: client) else { return }
            }
        }
    }

    private func currentConfiguration() -> DirectLockdownProxyConfiguration? {
        lock.withLock { configuration }
    }

    private func openTarget(port: UInt16) -> Int32? {
        let configuration = currentConfiguration()
        let sources = configuration?.sourceProvider() ?? []
        guard !sources.isEmpty else {
            debugLog("[DirectLockdown] no Wi-Fi or Personal Hotspot source for port \(port)")
            return nil
        }

        for source in sources {
            do {
                let fd = try DirectLockdownTransport.openSocket(
                    to: source, port: port, timeoutMs: DirectLockdownTransport.defaultConnectTimeoutMs
                )
                lock.withLock { latestSource = source }
                debugLog("[DirectLockdown] port \(port) reachable over \(source.interfaceDescription)")
                return fd
            } catch {
                debugLog("[DirectLockdown] port \(port) not reachable over \(source.interfaceDescription): \(error.localizedDescription)")
            }
        }
        return nil
    }

    // MARK: Byte relay

    private func bridge(client: Int32, target: Int32, generation: UInt64) {
        defer {
            _ = shutdown(client, SHUT_RDWR)
            _ = shutdown(target, SHUT_RDWR)
            close(target)
        }

        makeNonBlocking(client)
        makeNonBlocking(target)

        var clientOpen = true
        var targetOpen = true
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)

        while isActive(generation) && (clientOpen || targetOpen) {
            var descriptors = [
                pollfd(fd: client, events: clientOpen ? Int16(POLLIN) : 0, revents: 0),
                pollfd(fd: target, events: targetOpen ? Int16(POLLIN) : 0, revents: 0)
            ]
            let polled = poll(&descriptors, 2, 100)
            if polled < 0 {
                if errno == EINTR { continue }
                break
            }
            if polled == 0 { continue }

            if clientOpen, descriptors[0].revents != 0 {
                let received = recv(client, &buffer, buffer.count, 0)
                if received > 0 {
                    if !DirectLockdownSocketIO.sendAll(target, data: Data(buffer[0 ..< received]), timeoutMs: 10_000) {
                        break
                    }
                } else if received == 0 {
                    clientOpen = false
                    _ = shutdown(target, SHUT_WR)
                } else {
                    let error = errno
                    if error != EAGAIN && error != EWOULDBLOCK && error != EINTR { break }
                }
            }

            if targetOpen, descriptors[1].revents != 0 {
                let received = recv(target, &buffer, buffer.count, 0)
                if received > 0 {
                    if !DirectLockdownSocketIO.sendAll(client, data: Data(buffer[0 ..< received]), timeoutMs: 10_000) {
                        break
                    }
                } else if received == 0 {
                    targetOpen = false
                    _ = shutdown(client, SHUT_WR)
                } else {
                    let error = errno
                    if error != EAGAIN && error != EWOULDBLOCK && error != EINTR { break }
                }
            }
        }
    }

    private func makeNonBlocking(_ fd: Int32) {
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }
    }
}
