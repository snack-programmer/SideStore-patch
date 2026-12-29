import Foundation
import AnisetteKit
import SideSign

enum AnisetteSignInError: LocalizedError {
    case environmentMismatch(autoRotationEnabled: Bool)

    var errorDescription: String? {
        switch self {
        case .environmentMismatch(let autoRotationEnabled):
            return AnisetteSignInPolicy.environmentMismatchMessage(autoRotationEnabled: autoRotationEnabled)
        }
    }
}

enum AnisetteSignInPolicy {
    /// The first two identities with the provisioning serial are tried even after a refusal.
    static let serialTries = 2
    /// How many anisette identities a sign-in offers Apple through one server before giving up on -29004.
    /// Apple took 27 of 326 new ones on 2026-12-25, so twenty on each of two servers fail about once in 30 sign-ins.
    static let maxIdentitiesPerServer = 20

    static func isAppleEnvironmentMismatch(_ error: Error) -> Bool {
        if let serverError = error as? ServerError,
           case .underlyingError(let code, _) = serverError, code == -29004 {
            return true
        }
        let raw = "\(error) \(error.localizedDescription)".lowercased()
        return raw.contains("-29004") || raw.contains("environment mismatch")
    }

    static func isProvisioningRefusal(_ error: Error) -> Bool {
        if let anisetteError = error as? AnisetteKit.AnisetteError {
            switch anisetteError {
            case .httpError, .invalidResponse, .adiError:
                return true
            default:
                return false
            }
        }
        let raw = "\(error) \(error.localizedDescription)".lowercased()
        return raw.contains("http") || raw.contains("-20101") || raw.contains("-29004") || raw.contains("invalid response")
    }

    static func environmentMismatchMessage(autoRotationEnabled: Bool) -> String {
        let message = "Apple refused the sign-in before checking your password (error -29004, “possible environment mismatch”). It isn't about your Apple ID or your password: Apple didn't accept the device details the anisette server sent. Try again later, pick another server in Settings › Anisette Servers, or check for a SideStore update."
        guard autoRotationEnabled else {
            return message + " Only the server picked in Settings › Anisette Servers was tried. Turn on Enable Auto Rotation there to let SideStore try the others when one fails."
        }
        return message
    }
}
