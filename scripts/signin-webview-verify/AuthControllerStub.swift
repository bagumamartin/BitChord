import Observation

/// Compile-only stand-in for the app shell's `AuthController`.
///
/// `YtMusicLoginView` reads four members of the real class
/// (`AppleApp/Sources/App/AuthController.swift`): `sharedSessionOffer`,
/// `sessionUnavailableReason`, `adoptSharedSessionOffer(onComplete:)` and
/// `dismissSharedSessionOffer()`. The real class cannot join this standalone
/// compile — it reaches the account store, Keychain and the party and playback
/// infrastructure, which is most of the app — so the harness compiles this
/// stand-in instead. The synthetic WebKit checks in `main.swift` never
/// instantiate `YtMusicLoginView` or touch auth state; they exercise
/// `LoginWebCoordinator`, `LoginFlow` and `SignInCapture`, all compiled from
/// the app's real sources, so no check runs against this stand-in.
///
/// The stand-in is pinned to the real declarations by the grep guards in
/// `scripts/check-signin-webview.sh`, the same way `check-auth.sh` pins the
/// shared credential's edges: a rename or re-type on either side fails the
/// harness until both are updated, so the two cannot drift silently.
@MainActor @Observable
final class AuthController {
    private(set) var sharedSessionOffer: SharedSessionCredential?
    var sessionUnavailableReason: String?

    func adoptSharedSessionOffer(onComplete: @escaping (Bool) -> Void) {
        onComplete(false)
    }

    func dismissSharedSessionOffer() {
        sharedSessionOffer = nil
    }
}
