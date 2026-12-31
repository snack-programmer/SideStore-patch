//
//  DirectLockdownManager.swift
//  SideStore
//
//  Ported from SlopStore develop commit 920ed206 (AGPL-3.0); repository
//  LICENSE and copyright notices are retained.
//  Local modifications: pairing selection reads only the Classic Lockdown
//  slot, parseLockdownRecord strictly rejects Remote Pairing and combined
//  legacy files (preferred: nil), and comments/errors refer to the idevice
//  gateway's usbmuxd provider.
//
//  Owns the Direct Lockdown transport lifecycle: selecting a classic lockdown
//  pairing record, starting the local usbmuxd relay, and pointing the idevice
//  gateway at it.
//

import Darwin
import Foundation
import Minimuxer
import MinimuxerCommon

enum DirectLockdownManagerError: Error, LocalizedError, CustomStringConvertible {
    case invalidPairingRecord(String)
    case unsupportedPairingProtocol

    var description: String {
        switch self {
        case .invalidPairingRecord(let reason):
            return "Direct Lockdown could not read the lockdown pairing record: \(reason)"
        case .unsupportedPairingProtocol:
            return "Direct Lockdown requires a classic Lockdown pairing record. Remote Pairing-only files cannot open lockdownd without a VPN."
        }
    }

    var errorDescription: String? { description }
}

final class DirectLockdownManager: @unchecked Sendable {
    static let shared = DirectLockdownManager()

    private let lock = NSLock()
    private let proxy = DirectLockdownUsbmuxdProxy()
    private var activePreference: DirectLockdownSourcePreference = .automatic

    private init() {}

    // MARK: Lifecycle

    var isRunning: Bool { proxy.isRunning }

    var listeningPort: UInt16? { proxy.port }

    var lastConnectedSource: DirectLockdownSource? { proxy.lastConnectedSource }

    var sourcePreference: DirectLockdownSourcePreference {
        lock.withLock { activePreference }
    }

    /// Starts the local usbmuxd relay for `pairingFileContent`.
    ///
    /// The content must be a pure classic lockdown pairing record.
    /// `activate()` is called after minimuxer starts so its own environment
    /// setup cannot overwrite the relay address.
    func start(pairingFileContent: String, preference: DirectLockdownSourcePreference) throws {
        let record = try Self.parseLockdownRecord(from: pairingFileContent)
        let configuration = DirectLockdownProxyConfiguration(
            pairingData: record.rawData,
            udid: record.udid,
            systemBUID: record.systemBUID,
            sourceProvider: { DirectLockdownTransport.candidates(preference: preference) }
        )
        _ = try proxy.start(configuration: configuration)
        lock.withLock { activePreference = preference }
        activate()
    }

    /// Points the idevice gateway's usbmuxd provider at the local relay.
    func activate() {
        guard let port = proxy.port else { return }
        let address = "127.0.0.1:\(port)"
        setenv("USBMUXD_SOCKET_ADDRESS", address, 1)
        setenv("SIDESTORE_DIRECT_LOCKDOWN", "1", 1)
        debugLog("[DirectLockdown] USBMUXD_SOCKET_ADDRESS set to \(address)")
    }

    /// Stops the relay and restores the regular usbmuxd address.
    func stop() {
        let wasRunning = proxy.isRunning
        proxy.stop()
        // Restore the address minimuxer's own usbmuxd proxy uses so the regular
        // connection modes keep working.
        setenv("USBMUXD_SOCKET_ADDRESS", MinimuxerConstants.usbmuxdSocket, 1)
        unsetenv("SIDESTORE_DIRECT_LOCKDOWN")
        if wasRunning {
            debugLog("[DirectLockdown] restored USBMUXD_SOCKET_ADDRESS to \(MinimuxerConstants.usbmuxdSocket)")
        }
    }

    // MARK: Pairing record selection

    /// Returns classic lockdown pairing file content suitable for Direct
    /// Lockdown.
    ///
    /// Only the dedicated Classic Lockdown slot is read. `selected` is used
    /// only when it parses as a classic lockdown record; Remote Pairing files
    /// and legacy combined files are never chosen as the direct pairing
    /// source.
    static func resolvePairingFile(selected: String? = nil) -> String? {
        if let selected, let record = try? parseLockdownRecord(from: selected) {
            return record.rawContent
        }
        if let lockdown = PairingFileManager.shared.fetchPairingFile(for: .lockdown),
           let record = try? parseLockdownRecord(from: lockdown) {
            return record.rawContent
        }
        return nil
    }

    static func hasLockdownPairingFile() -> Bool {
        resolvePairingFile() != nil
    }

    private static func parseLockdownRecord(from content: String) throws -> LockdownPairingFile {
        do {
            guard let record = try PairingFileParser.parse(content: content, preferred: nil) as? LockdownPairingFile else {
                throw DirectLockdownManagerError.unsupportedPairingProtocol
            }
            guard !record.udid.isEmpty, !record.systemBUID.isEmpty else {
                throw DirectLockdownManagerError.invalidPairingRecord("The pairing file is missing UDID or SystemBUID.")
            }
            return record
        } catch let error as DirectLockdownManagerError {
            throw error
        } catch {
            throw DirectLockdownManagerError.unsupportedPairingProtocol
        }
    }

    // MARK: Readiness and diagnostics

    /// Whether there is at least one interface Direct Lockdown can source from
    /// with the active preference.
    var currentCandidates: [DirectLockdownSource] {
        DirectLockdownTransport.candidates(preference: sourcePreference)
    }

    /// Result for Health Check and `ensureMinimuxerReady()` in direct mode.
    ///
    /// Lockdown only answers when an allowed interface exists. The actual
    /// pairing check goes through the local usbmuxd relay and the idevice
    /// gateway's usbmuxd provider, so a successful result means lockdownd
    /// accepted both the direct socket and the lockdown pairing record.
    func readiness(withDDIMountCheck: Bool = false) async -> Result<Bool, MinimuxerError> {
        guard proxy.isRunning else {
            if !Self.hasLockdownPairingFile() {
                return .failure(.pairingNotLoaded(
                    "Direct Lockdown requires a classic Lockdown pairing record. Remote Pairing-only files cannot connect to lockdownd without a VPN."
                ))
            }
            return .failure(.notStarted("Direct Lockdown relay is not running."))
        }
        guard !currentCandidates.isEmpty else {
            return .failure(.noConnection(
                "Direct Lockdown needs Wi-Fi or Personal Hotspot. Join a Wi-Fi network or turn on Personal Hotspot, then try again."
            ))
        }

        do {
            _ = try await minimuxer.core.fetchUDID()
            if withDDIMountCheck {
                // Keep the same result semantics as minimuxer's
                // isReady(withDDIMountCheck:): DDI is an optional JIT check,
                // not part of the direct connection itself.
                _ = try? await minimuxer.core.isDDIMounted()
            }
            return .success(true)
        } catch {
            return .failure(Self.normalizedError(error))
        }
    }

    /// Maps low-level direct connection failures to errors that explain the
    /// Wi-Fi/Personal Hotspot requirement instead of suggesting LocalDevVPN.
    static func normalizedError(_ error: Error) -> MinimuxerError {
        if let minimuxerError = error as? MinimuxerError {
            switch minimuxerError {
            case .invalidPairing, .pairingNotLoaded, .notStarted, .connectionModeNotConfigured,
                 .installApp, .uninstallApp, .profileInstall, .profileRemove, .createMisagent,
                 .createAfc, .rwAfc, .createDebug, .createInstproxy, .createLockdown,
                 .createCoreDevice, .createSoftwareTunnel, .createRemoteServer,
                 .createProcessControl, .mount, .createFolder, .lookupApps, .findApp,
                 .bundlePath, .maxPacket, .workingDirectory, .argv, .launchSuccess,
                 .detach, .attach, .close:
                return minimuxerError
            default:
                let normalized = MinimuxerError.notReachable(
                    "Direct Lockdown could not reach this iPhone's lockdownd. Join Wi-Fi or turn on Personal Hotspot, then try again. (\(minimuxerError.description))"
                )
                return logNormalizedError(original: error, normalized: normalized)
            }
        }
        if let directError = error as? DirectLockdownManagerError {
            return logNormalizedError(original: error, normalized: .pairingNotLoaded(directError.description))
        }
        let normalized = MinimuxerError.notReachable(
            "Direct Lockdown could not reach this iPhone's lockdownd. Join Wi-Fi or turn on Personal Hotspot, then try again. (\(error.localizedDescription))"
        )
        return logNormalizedError(original: error, normalized: normalized)
    }

    private static func logNormalizedError(original: Error, normalized: MinimuxerError) -> MinimuxerError {
        debugLog("[DirectLockdownManager] normalized error: original=\(String(describing: original)), normalized=\(normalized.description)")
        return normalized
    }
}
