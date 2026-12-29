import Foundation

enum AnisetteServerPolicy {
    enum ADILibrary: Equatable {
        case mac
        case newerMac
        case windows
        case android
        case pool

        var client: Client {
            switch self {
            case .mac, .newerMac, .pool: return .mac
            case .windows, .android: return .windows
            }
        }

        var isMacOS: Bool { self == .mac || self == .newerMac }

        enum Client: Hashable { case mac, windows }
    }

    static let fallbackAddress = "https://ani.iloader.app"
    static let lillqAddress = "https://anisette.lillq.me"

    static let extras: [AnisetteServerItem] = [
        AnisetteServerItem(name: "iLoader (Mac ADI)", address: "https://ani.iloader.app"),
        AnisetteServerItem(name: "iLoader 2 (Mac ADI)", address: "https://ani2.iloader.app"),
        AnisetteServerItem(name: "StikStore (Mac ADI)", address: "https://ani3.stikstore.app"),
        AnisetteServerItem(name: "StikStore 2 (Mac ADI)", address: "https://ani2.stikstore.app"),
        AnisetteServerItem(name: "lillq", address: "https://anisette.lillq.me"),
    ]

    static let macADIOrder = ["ani.iloader.app", "new.ani.sidestore.io", "ani3.stikstore.app",
                              "ani2.stikstore.app", "ani2.iloader.app"]
    static let newerMacADIOrder = ["mac-ani.jkcoxson.com", "ani.jkcoxson.com"]
    static let macADIHosts = Set(macADIOrder)
    static let newerMacADIHosts = Set(newerMacADIOrder)
    static let windowsADIHosts: Set<String> = ["win.ani.sidestore.io"]
    static let poolHosts: Set<String> = ["anisette.lillq.me"]

    static func normalized(_ address: String) -> String {
        var value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value.lowercased()
    }

    static func library(of address: String, in servers: [AnisetteServerItem]) -> ADILibrary {
        let key = normalized(address)
        if let host = URL(string: key)?.host?.lowercased() {
            if poolHosts.contains(host) { return .pool }
            if macADIHosts.contains(host) { return .mac }
            if newerMacADIHosts.contains(host) { return .newerMac }
            if windowsADIHosts.contains(host) { return .windows }
        }
        let name = servers.first { normalized($0.address) == key }?.name.lowercased() ?? ""
        if name.contains("mac adi") { return .mac }
        if name.contains("windows") { return .windows }
        return .android
    }

    static func candidates(pick: String, servers: [AnisetteServerItem], failing: Set<String> = []) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ group: [String]) {
            var failed: [String] = []
            for address in group {
                let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty, seen.insert(normalized(value)).inserted else { continue }
                if failing.contains(normalized(value)) { failed.append(value) } else { out.append(value) }
            }
            out += failed
        }
        let addresses = servers.map(\.address)
        func onLibrary(_ kind: ADILibrary, order: [String]) -> [String] {
            let all = addresses.filter { library(of: $0, in: servers) == kind }
            return order.compactMap { host in
                all.first { URL(string: normalized($0))?.host?.lowercased() == host }
            } + all
        }
        let mac = onLibrary(.mac, order: macADIOrder)
        let newerMac = onLibrary(.newerMac, order: newerMacADIOrder)
        let windows = addresses.filter { library(of: $0, in: servers) == .windows }
        let pool = addresses.filter { library(of: $0, in: servers) == .pool }
        switch library(of: pick, in: servers) {
        case .mac:            add([pick] + mac)
        case .newerMac:       add([pick] + newerMac)
        case .windows:        add([pick] + windows)
        case .android:        add([pick])
        case .pool:           if !failing.contains(normalized(pick)) { add([pick]) }
        }
        add(mac)
        add(newerMac)
        add(pool)
        add(windows)
        return out
    }

    static func sameLibrary(asFirstOf addresses: [String], in servers: [AnisetteServerItem]) -> [String] {
        guard let first = addresses.first else { return [] }
        let kind = library(of: first, in: servers)
        return addresses.filter { library(of: $0, in: servers) == kind }
    }

    static func relabeled(name: String, address: String) -> String {
        guard library(of: address, in: []).isMacOS, name.contains("Windows ADI") else { return name }
        return name.replacingOccurrences(of: "Windows ADI", with: "Mac ADI")
    }

    enum RecentFailures {
        private static let key = "anisetteServerFailures"
        static let window: TimeInterval = 12 * 60 * 60

        static func addresses(now: Date = Date()) -> Set<String> {
            Set(stored().filter { now.timeIntervalSince1970 - $0.value < window }.keys)
        }

        static func record(_ address: String, now: Date = Date()) {
            var failures = stored().filter { now.timeIntervalSince1970 - $0.value < window }
            failures[normalized(address)] = now.timeIntervalSince1970
            UserDefaults.standard.set(failures, forKey: key)
        }

        static func clear(_ address: String) {
            var failures = stored()
            guard failures.removeValue(forKey: normalized(address)) != nil else { return }
            UserDefaults.standard.set(failures, forKey: key)
        }

        private static func stored() -> [String: Double] {
            UserDefaults.standard.dictionary(forKey: key) as? [String: Double] ?? [:]
        }
    }

    struct AppleRefusals {
        private let servers: [AnisetteServerItem]
        private let oneDevice: Bool
        private var mismatches: [ADILibrary.Client: Int] = [:]

        init(servers: [AnisetteServerItem], oneDevice: Bool) {
            self.servers = servers
            self.oneDevice = oneDevice
        }

        mutating func recordMismatch(_ address: String) {
            mismatches[client(of: address), default: 0] += 1
        }

        func rulesOut(_ address: String) -> Bool {
            mismatches[client(of: address), default: 0] >= 2
        }

        func rulesOutAll(_ remaining: ArraySlice<String>) -> Bool {
            remaining.allSatisfy(rulesOut)
        }

        private func client(of address: String) -> ADILibrary.Client {
            oneDevice ? .mac : library(of: address, in: servers).client
        }
    }
}
