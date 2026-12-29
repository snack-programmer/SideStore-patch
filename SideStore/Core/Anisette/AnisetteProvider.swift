//
//  AnisetteProvider.swift
//  SideStore
//
//  Created by Magesh K on 8/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import AnisetteKit
import SideSign

enum AnisetteProvider {
    final class SignInState {
        var serialRefusals = 0
    }

    struct SignInFetchResult {
        let data: ALTAnisetteData
        let server: String?
    }

    static func fetch(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        if UserDefaults.standard.useOnDeviceAnisette {
            debugLog("[AnisetteProvider] Fetching anisette via On-Device Anisette (ODA)...")
            let state = SignInState()
            return try await fetchWithSerialFallback(state: state) { serialOverride in
                try await OnDeviceAnisetteManager.shared.fetchAnisetteData(serialOverride: serialOverride)
            }
        } else {
            debugLog("[AnisetteProvider] Fetching anisette via remote server...")
            return try await fetchRemote(handler: handler)
        }
    }

    static func fetchForSignIn(server: String?,
                               state: SignInState,
                               handler: AnisetteServerHandler? = nil) async throws -> SignInFetchResult {
        if UserDefaults.standard.useOnDeviceAnisette {
            let data = try await fetchWithSerialFallback(state: state) { serialOverride in
                try await OnDeviceAnisetteManager.shared.fetchAnisetteData(serialOverride: serialOverride)
            }
            return SignInFetchResult(data: data, server: nil)
        }

        guard let server, let url = URL(string: server) else {
            throw SideSign.AnisetteError.noServersConfigured
        }
        let data = try await fetchRemote(server: server, url: url, handler: handler, state: state)
        return SignInFetchResult(data: data, server: server)
    }

    private static func fetchRemote(handler: AnisetteServerHandler? = nil) async throws -> ALTAnisetteData {
        let items = await AnisetteServersManager.shared.getActiveServerItems()
        guard !items.isEmpty else {
            throw SideSign.AnisetteError.noServersConfigured
        }

        let lastServer = UserDefaults.standard.menuAnisetteURL
        let selected = items.first {
            AnisetteServerPolicy.normalized($0.address) == AnisetteServerPolicy.normalized(lastServer)
        }?.address ?? items[0].address
        let autoRotationEnabled = !UserDefaults.standard.disableAnisetteRotation
        let failing = AnisetteServerPolicy.RecentFailures.addresses()
        let ordered: [String]
        if autoRotationEnabled {
            let candidates = AnisetteServerPolicy.candidates(pick: selected, servers: items, failing: failing)
            ordered = candidates.isEmpty ? items.map(\.address) : candidates
        } else {
            ordered = [selected]
        }

        let state = SignInState()
        var lastError: Error?
        for address in ordered {
            guard let url = URL(string: address) else { continue }
            do {
                return try await fetchRemote(server: address, url: url, handler: handler, state: state)
            } catch {
                lastError = error
                AnisetteServerPolicy.RecentFailures.record(address)
                debugLog("[AnisetteProvider] Server \(address) failed: \(error.localizedDescription)")
            }
        }
        throw lastError ?? SideSign.AnisetteError.allServersFailed
    }

    private static func fetchRemote(server address: String,
                                    url: URL,
                                    handler: AnisetteServerHandler?,
                                    state: SignInState) async throws -> ALTAnisetteData {
        let data = try await fetchWithSerialFallback(state: state) { serialOverride in
            let provider = SideSign.AnisetteDataManager.shared
            let existingBlob = AnisetteConfigManager.shared.existingAdiBlobData
            let identifier = await AnisetteConfigManager.shared.resolveDeviceIdentifier()
            let headers = await AnisetteConfigManager.shared.makeRequestHeaders(serialOverride: serialOverride)

            let (anisetteData, newAdiBlob) = try await provider.fetchAnisetteData(
                mode: .remote(server: url),
                identifier: identifier,
                existingAdiBlob: existingBlob,
                headers: headers,
                onError: { error in
                    if let anisetteError = error as? SideSign.AnisetteError,
                       case .outdatedV1Server(let serverURL, _) = anisetteError {
                        if UserDefaults.standard.defaultServerURL == serverURL.absoluteString {
                            return true
                        }
                        if let handler = handler {
                            let shouldContinue = try await handler.warnOutdatedAnisetteServer()
                            if shouldContinue {
                                UserDefaults.standard.defaultServerURL = serverURL.absoluteString
                            }
                            return shouldContinue
                        }
                    }
                    return false
                }
            )

            if let newAdiBlob, !newAdiBlob.isEmpty {
                await AnisetteConfigManager.shared.storeProvisionedIdentity(
                    blob: newAdiBlob,
                    effectiveSerial: headers.serialNumber
                )
            }
            return anisetteData
        }

        UserDefaults.standard.menuAnisetteURL = address
        AnisetteServerPolicy.RecentFailures.clear(address)
        debugLog("[AnisetteProvider] Successfully fetched Anisette data from \(address)")
        return data
    }

    private static func fetchWithSerialFallback(
        state: SignInState,
        attempt: (String?) async throws -> ALTAnisetteData
    ) async throws -> ALTAnisetteData {
        let hasIdentity = AnisetteConfigManager.shared.hasProvisionedIdentity
        let customSerial = (await AnisetteConfigManager.shared.loadConfig()).customSerialNumber?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let useProvisioningSerial = !hasIdentity
            && customSerial?.isEmpty != false
            && state.serialRefusals < AnisetteSignInPolicy.serialTries
        let serialOverride = useProvisioningSerial ? AppConstants.Anisette.provisioningSerialNumber : nil

        do {
            return try await attempt(serialOverride)
        } catch {
            guard serialOverride != nil, AnisetteSignInPolicy.isProvisioningRefusal(error) else {
                throw error
            }
            state.serialRefusals += 1
            debugLog("[AnisetteProvider] New identity with provisioning serial was refused; retrying without it")
            return try await attempt(nil)
        }
    }
}
