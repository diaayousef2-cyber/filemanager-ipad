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

/// Shows nothing: the one lock stands in the window's corner (DesignSystem/Corners.swift). Kept until its last uses are deleted.
struct VaultChromeButton: View {
    var id = ""
    var concealed = false
    var body: some View { EmptyView() }
}
