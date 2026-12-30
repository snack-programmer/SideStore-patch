import Foundation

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
    static func environmentMismatchMessage(autoRotationEnabled: Bool) -> String {
        let message = "Apple refused the sign-in before checking your password (error -29004, “possible environment mismatch”). It isn't about your Apple ID or your password: Apple didn't accept the device details the anisette server sent. Try again later, pick another server in Settings › Anisette Servers, or check for a SideStore update."
        guard autoRotationEnabled else {
            return message + " Only the server picked in Settings › Anisette Servers was tried. Turn on Enable Auto Rotation there to let SideStore try the others when one fails."
        }
        return message
    }
}
