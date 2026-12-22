import SwiftUI

/// An old sheet must never lock a later unlock. Equality also lets SwiftUI skip
/// updating every toolbar when unrelated model properties change.
struct VaultLockCommand: Equatable {
    let model: AppModel
    let session: UUID
    @MainActor func callAsFunction() {
        guard model.inVault, !model.obscured, model.privateAlbumSession == session else { return }
        model.lock()
    }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.model === rhs.model && lhs.session == rhs.session }
}

extension AppModel {
    var vaultLockCommand: VaultLockCommand? {
        guard inVault, !obscured, let session = privateAlbumSession else { return nil }
        return VaultLockCommand(model: self, session: session)
    }
}

private struct VaultLockKey: EnvironmentKey {
    static let defaultValue: VaultLockCommand? = nil
}

extension EnvironmentValues {
    var vaultLock: VaultLockCommand? {
        get { self[VaultLockKey.self] }
        set { self[VaultLockKey.self] = newValue }
    }
}

/// For custom chrome (tab bar, fullscreen media, panel header). The 44 pt hit
/// target occupies an actual slot. When the movie controls fade only the glyph
/// fades; the intentional movie-only lock gesture stays available.
struct VaultChromeButton: View {
    @Environment(\.vaultLock) private var lock
    var id = "library.lock"
    var concealed = false

    var body: some View {
        if let lock {
            Button { lock() } label: {
                Image(systemName: "lock.fill")
                    .font(.body.weight(.semibold))
                    .opacity(concealed ? 0 : 1)
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Lock library").accessibilityIdentifier(id)
            .help("Lock private library")
        }
    }
}

private struct VaultNavigationChrome: ViewModifier {
    @Environment(\.vaultLock) private var lock
    func body(content: Content) -> some View {
        content.toolbar {
            if let lock {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Lock library", systemImage: "lock.fill") { lock() }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("library.lock")
                        .help("Lock private library")
                }
            }
        }
    }
}

/// All app-owned navigation screens and sheets share the same lock policy.
/// The native bar lays out the lock and the page's actions together. System
/// sheets (Files, Photos, Share) retain their own controls and window focus.
extension View {
    func appNavigationTitle(_ title: LocalizedStringKey) -> some View {
        navigationTitle(title).modifier(VaultNavigationChrome())
    }
    func appNavigationTitle<S: StringProtocol>(_ title: S) -> some View {
        navigationTitle(title).modifier(VaultNavigationChrome())
    }
}
