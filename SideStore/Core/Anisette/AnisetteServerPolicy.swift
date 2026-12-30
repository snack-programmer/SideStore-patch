import Foundation

enum AnisetteServerPolicy {
    enum ADILibrary: Equatable {
        case mac
        case newerMac
        case windows
        case android
        case pool

        var isMacOS: Bool { self == .mac || self == .newerMac }
    }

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

    static func relabeled(name: String, address: String) -> String {
        guard library(of: address, in: []).isMacOS, name.contains("Windows ADI") else { return name }
        return name.replacingOccurrences(of: "Windows ADI", with: "Mac ADI")
    }
}
