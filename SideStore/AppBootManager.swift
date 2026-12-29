//
//  AppBootManager.swift
//  SideStore
//
//  Created by Magesh K on 9/7/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import UIKit
import Minimuxer
import MinimuxerCommon

public final class AppBootManager {
    public static let shared = AppBootManager()
    
    private let lock = NSLock()
    
    private var cachedNeedsPairingPrompt = false
    public var needsPairingPrompt: Bool {
        get { lock.withLock { cachedNeedsPairingPrompt } }
        set { lock.withLock { cachedNeedsPairingPrompt = newValue } }
    }
    
    private var cachedNeedsSideJITPrompt = false
    public var needsSideJITPrompt: Bool {
        get { lock.withLock { cachedNeedsSideJITPrompt } }
        set { lock.withLock { cachedNeedsSideJITPrompt = newValue } }
    }
    
    private init() {}
    

    public nonisolated func startMinimuxer(pairingFile: String) async throws {
        debugLog("[AppBootManager] startMinimuxer() entered")
        defer { debugLog("[AppBootManager] startMinimuxer() exited") }
        
        let directLockdown = ConnectionConfig.shared.useDirectLockdown
        let selectedPairingFile: String
        let preferred: PairingProtocol?
        if directLockdown {
            guard let lockdownPairingFile = DirectLockdownManager.resolvePairingFile(selected: pairingFile) else {
                throw MinimuxerError.invalidPairing(
                    protocol: .lockdown,
                    reason: "Direct (No VPN) requires a classic Lockdown pairing record. Import a pairing file made on a computer, or turn off Direct (No VPN) in Connection Config."
                )
            }
            selectedPairingFile = lockdownPairingFile
            preferred = .lockdown
        } else {
            selectedPairingFile = pairingFile
            preferred = PairingFileManager.shared.preferredProtocol
        }

        if UserDefaults.standard.enableEMPforWireguard && !directLockdown {
            debugLog("[AppBootManager] Starting EMProxy before minimuxer...")
            try await startEMProxy()
        }

        try await minimuxerStart(selectedPairingFile, preferred: preferred)
        if directLockdown {
            PairingFileManager.shared.persistedActiveProtocol = .lockdown
        }
        
        // Validate the pairing by trying to fetch the UDID
        do {
            debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection starting...")
            let deviceUDID = try await fetchUDID(forceLive: true)
            debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test SUCCEEDED. UDID: \(deviceUDID)")
            self.needsPairingPrompt = false
        } catch {
            if case MinimuxerError.invalidPairing = error {
                debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test FAILED. \(error)")
                self.needsPairingPrompt = true
                throw error
            } else {
                debugLog("[AppBootManager] startMinimuxer(): Minimuxer fetchUDID() based connection test FAILED but PAIRING FILE IS VALID. \(error)")
            }
        }
    }
    
    @MainActor
    public func promptForPairing(on vc: UIViewController) async {
        var isRetry = false
        while true {
            guard let selectedURL = await withCheckedContinuation({ (continuation: CheckedContinuation<URL?, Never>) in
                PairingViewController.shared.presentPairingFileAlert(on: vc, isRetry: isRetry) { selectedURL in
                    debugLog("[AppBootManager] promptForPairing: alert completed with selectedURL: \(selectedURL?.path ?? "nil")")
                    continuation.resume(returning: selectedURL)
                }
            }) else {
                debugLog("[AppBootManager] promptForPairing: user skipped or cancelled pairing prompt")
                break
            }
            
            debugLog("[AppBootManager] promptForPairing: fetching pairing file at selectedURL: \(selectedURL.path)")
            let pairingString: String?
            if ConnectionConfig.shared.useDirectLockdown {
                pairingString = DirectLockdownManager.resolvePairingFile()
            } else {
                pairingString = PairingFileManager.shared.fetchPairingFile()
            }
            guard let pairingString else {
                debugLog("[AppBootManager] promptForPairing: failed to read saved pairing file from disk")
                if ConnectionConfig.shared.useDirectLockdown {
                    await PairingViewController.shared.presentDirectLockdownPairingRequiredAlert(on: vc)
                }
                isRetry = true
                continue
            }
            
            do {
                try await self.startMinimuxer(pairingFile: pairingString)
                self.needsPairingPrompt = false
                break
            } catch {
                debugLog("[AppBootManager] startMinimuxer failed with pairing file: \(error)")
                if ConnectionConfig.shared.useDirectLockdown {
                    debugLog("[AppBootManager] promptForPairing: Direct Lockdown mode does not switch pairing protocol automatically")
                    if case MinimuxerError.invalidPairing = error {
                        await PairingViewController.shared.presentDirectLockdownPairingRequiredAlert(on: vc)
                    }
                    isRetry = true
                    continue
                }
                let didSwitch = await PairingViewController.shared.handlePotentialProtocolMismatch(
                    on: vc,
                    pairingContent: pairingString
                )
                if didSwitch {
                    do {
                        try await self.startMinimuxer(pairingFile: pairingString)
                        self.needsPairingPrompt = false
                        break
                    } catch {
                        debugLog("[AppBootManager] startMinimuxer retry after protocol switch failed: \(error)")
                    }
                }
                isRetry = true
            }
        }
    }
    
    public nonisolated func performBootSequence() async {
        debugLog("[AppBootManager] performBootSequence() entered")
        defer { debugLog("[AppBootManager] performBootSequence() exited") }
        
        async let jitCheck: Void = {
            debugLog("[AppBootManager] performBootSequence(): JIT check starting")
            defer { debugLog("[AppBootManager] performBootSequence(): JIT check completed") }
            if #available(iOS 17, *), !UserDefaults.standard.isSideJITServerEnabled {
                do {
                    try await SideJITManager.shared.isSideJITServerDetected()
                    self.needsSideJITPrompt = true
                } catch {
                    debugLog("[AppBootManager] Cannot find sideJITServer")
                }
            }
            
            if #available(iOS 17, *), UserDefaults.standard.isSideJITServerEnabled {
                await SideJITManager.shared.askForNetwork()
                debugLog("[AppBootManager] SideJITServer Enabled")
            }
        }()
        
        async let minimuxerCheck: Void = {
            debugLog("[AppBootManager] performBootSequence(): Minimuxer check starting")
            defer { debugLog("[AppBootManager] performBootSequence(): Minimuxer check completed") }
            
            debugLog("[AppBootManager] Migrating pairing files if needed...")
            PairingFileManager.shared.migratePairingFilesIfNeeded()
            
            let pairingFile: String?
            if ConnectionConfig.shared.useDirectLockdown {
                pairingFile = DirectLockdownManager.resolvePairingFile()
            } else {
                pairingFile = PairingFileManager.shared.fetchPairingFile()
            }
            guard let pf = pairingFile else {
                #if !targetEnvironment(simulator)
                self.needsPairingPrompt = true
                #endif
                return
            }

            do {
                try await self.startMinimuxer(pairingFile: pf)
            } catch {
                debugLog("[AppBootManager] Failed to start minimuxer: \(error)")
            }
        }()
        
        _ = await (jitCheck, minimuxerCheck)
    }
}
