import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// The screen behind the folder sequence: unlock, first-time setup, and restoring a
/// backup. The passcode is the only secret.
struct VaultAccessView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss

    enum Step: Equatable {
        case unlock
        case create
        case confirm(String)
        /// The backup's own passcode opens it.
        case restore(URL)
    }

    @State private var leaving = false
    @State private var initialized = false
    @State private var step = Step.unlock
    @State private var digits = ""
    @State private var failures = 0
    @State private var message: String?
    @State private var working = false
    @State private var lockout: LockoutStatus?
    @State private var choosingBackup = false
    @State private var triedBiometrics = false
    @State private var biometricReady = false
    /// Looked up once: each lookup creates an LAContext.
    @State private var biometricKind = BiometricKind.none
    @State private var forgotHelp = false
    @State private var choosingRecoveryFolder = false
    @AppStorage("shufflePasscodeKeys") private var shuffled = false

    var body: some View {
        NavigationStack {
            // Never scrolls: everything fits the height left to it (see `PasscodeLayout`).
            PasscodeLayout(reserved: (330, 170)) { key, compact in
                VStack(spacing: compact ? 14 : 26) {
                    header(compact: compact)
                    content(key: key)
                    if let message {
                        Text(message).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center)
                            .frame(maxWidth: 420).accessibilityIdentifier("vault.message")
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, compact ? 8 : 24)
            }
            .overlay(alignment: .bottom) { if working { ProgressView().controlSize(.large).padding(.bottom, Design.Space.l) } }
            .background(Design.canvas.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { leaving = true; digits = ""; model.unlockPrompt = false; dismiss() }.disabled(working).accessibilityIdentifier("vault.cancel")
                }
                if showsBack {
                    ToolbarItem(placement: .navigation) { Button("Back") { go(model.hasVault ? .unlock : .create) }.disabled(working) }
                }
            }
        }
        .interactiveDismissDisabled(working)
        .task { await start() }
        .fileImporter(isPresented: $choosingBackup, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): go(.restore(url))
            case .failure(let error): message = error.localizedDescription
            }
        }
        .alert("Forgot your passcode?", isPresented: $forgotHelp) {
            Button("Copy Encrypted Library…") { choosingRecoveryFolder = true }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Lock the library before copying the entire Private folder from Files or a computer. Keep its files together. Editing or deleting them can cause permanent loss. Save your passcode separately. A copy can be opened with the passcode without this iPad.")
        }
        .background {
            // A second importer on its own view: one view presents one file importer.
            Color.clear.fileImporter(isPresented: $choosingRecoveryFolder, allowedContentTypes: [.folder]) { result in
                guard case .success(let folder) = result else { return }
                working = true; message = nil
                Task {
                    let scoped = folder.startAccessingSecurityScopedResource()
                    defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
                    do { let copied = try await model.vault.copyEncryptedIndex(into: folder); model.notice = "The encrypted library was copied to “" + copied.lastPathComponent + "”." }
                    catch { message = error.localizedDescription }
                    working = false
                }
            }
        }
    }

    private var showsBack: Bool {
        switch step {
        case .confirm: return true
        case .restore: return !model.hasVault
        default: return false
        }
    }

    // MARK: Header

    /// Compact (a short screen, or the keyboard is up): no large symbol, smaller type.
    private func header(compact: Bool) -> some View {
        VStack(spacing: compact ? 6 : 12) {
            if !compact {
                Image(systemName: headerSymbol)
                    .font(.system(size: 44, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Design.accent)
                    .frame(width: 84, height: 84)
                    .background(Circle().fill(Design.accent.opacity(0.12)))
                    .accessibilityHidden(true)
            }
            Text(title).font(compact ? .title3.bold() : .title2.bold()).multilineTextAlignment(.center)
            if let subtitle { Text(subtitle).font(compact ? .callout : .body).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440) }
        }
    }
    private var headerSymbol: String {
        switch step {
        case .unlock: return "lock.fill"
        case .create, .confirm: return "lock.badge.clock"
        case .restore: return "externaldrive.badge.checkmark"
        }
    }
    private var title: String {
        switch step {
        case .unlock: return "Private Library"
        case .create: return "Create a Passcode"
        case .confirm: return "Enter It Again"
        case .restore: return "Restore a Backup"
        }
    }
    private var subtitle: String? {
        switch step {
        case .unlock: return nil
        case .create: return "Use 4 to 16 digits. Choose at least 12 random digits. Anyone with a copy of Private can try passcodes offline. Keep a separate backup and save your passcode."
        case .confirm(let first): return Passcode.isEasyToGuess(first) ? "This passcode is easy to guess. You can still use it, or go back and choose another." : nil
        case .restore: return "Enter the passcode the backed-up library used."
        }
    }

    // MARK: Steps

    @ViewBuilder private func content(key: CGFloat) -> some View {
        switch step {
        case .unlock:
            PasscodePad(digits: $digits, shuffled: shuffled, biometric: biometricReady ? biometricKind : .none,
                        disabled: working || (lockout?.remaining ?? 0) > 0, failures: failures, key: key,
                        onBiometric: unlockWithBiometrics, onSubmit: unlock)
            if let lockout, lockout.remaining > 0 {
                LockoutCountdown(seconds: lockout.remaining) { Task { await refreshLockout() } }.id(lockout.failures)
                if biometricReady {
                    // The keypad waits out the lockout; Face ID does not have to.
                    Button(biometricKind == .touchID ? "Use Touch ID" : "Use Face ID", systemImage: biometricKind == .touchID ? "touchid" : "faceid", action: unlockWithBiometrics)
                        .buttonStyle(.bordered).controlSize(.large).disabled(working).accessibilityIdentifier("vault.biometricDuringLockout")
                }
            }
            Button("Forgot Passcode?") { forgotHelp = true }.font(.callout).disabled(working).accessibilityIdentifier("vault.forgot")
        case .create:
            PasscodePad(digits: $digits, submitTitle: "Continue", shuffled: shuffled, disabled: working, failures: failures, key: key) {
                let first = digits; digits = ""; go(.confirm(first))
            }
            Button("Restore from a Backup…") { choosingBackup = true }.font(.callout).disabled(working).accessibilityIdentifier("vault.restore")
        case .confirm(let first):
            PasscodePad(digits: $digits, submitTitle: "Create Library", shuffled: shuffled, disabled: working, failures: failures, key: key) {
                guard digits == first else {
                    digits = ""; failures += 1; step = .create
                    message = "The passcodes did not match. Try again."
                    return
                }
                create(first)
            }
        case .restore(let source):
            PasscodePad(digits: $digits, submitTitle: "Restore", shuffled: shuffled, disabled: working, failures: failures, key: key) { restore(source) }
        }
    }

    // MARK: Actions

    private func start() async {
        // SwiftUI cancels this task if the sheet leaves during either actor lookup.
        // The epoch/prompt checks also cover an explicit cancel in the same turn.
        let epoch = model.epoch
        func visible() -> Bool { !leaving && model.unlockPrompt && !model.inVault && model.epoch == epoch }
        guard !Task.isCancelled, visible() else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if !initialized { initialized = true; step = model.hasVault ? .unlock : .create }
        guard model.hasVault, step == .unlock else { return }
        biometricKind = model.biometricKind
        let status = await model.lockoutStatus()
        guard !Task.isCancelled, visible() else { return }
        lockout = status
        let ready = await VaultBiometricOffer.available(while: visible) { await model.vault.biometricUnlockAvailable() }
        guard !Task.isCancelled, visible() else { return }
        biometricReady = ready
        // Face ID must not steal focus after typing begins or other UI opens.
        if ready, !triedBiometrics, !working, digits.isEmpty, !forgotHelp,
           !choosingRecoveryFolder, !choosingBackup, step == .unlock { unlockWithBiometrics() }
    }
    private func go(_ next: Step) { digits = ""; message = nil; step = next }
    private func refreshLockout() async {
        guard model.hasVault else { lockout = nil; return }
        lockout = await model.lockoutStatus()
    }
    private func unlock() {
        let code = digits
        working = true; message = nil
        Task {
            do { try await model.unlock(code); digits = "" }
            catch {
                digits = ""
                if case .lockedOut? = error as? FMError {} else { failures += 1 }
                message = error.localizedDescription
                await refreshLockout()
            }
            working = false
        }
    }
    private func unlockWithBiometrics() {
        guard !working, !leaving, model.unlockPrompt, !model.inVault else { return }
        let epoch = model.epoch
        triedBiometrics = true
        working = true; message = nil
        Task {
            defer { working = false }
            guard !leaving, model.unlockPrompt, !model.inVault, model.epoch == epoch else { return }
            do { try await model.unlockWithBiometrics() }
            catch is CancellationError {}
            catch { if !leaving, model.epoch == epoch { message = error.localizedDescription; biometricReady = await model.vault.biometricUnlockAvailable() } }
        }
    }
    private func create(_ passcode: String) {
        working = true; message = nil
        Task {
            do { try await model.createVault(passcode: passcode) }
            catch { digits = ""; message = error.localizedDescription }
            working = false
        }
    }
    private func restore(_ source: URL) {
        let code = digits
        working = true; message = nil
        Task {
            do {
                let report = try await model.restoreVault(from: source, passcode: code)
                if !report.missing.isEmpty {
                    model.notice = "The backup was restored. " + AppModel.count(report.missing.count, "file") + " could not be read in the backup and were left out: " + report.missing.prefix(5).joined(separator: ", ") + (report.missing.count > 5 ? ", …" : "") + "."
                } else if report.incomplete {
                    model.notice = "The backup was restored, but some data could not be verified or had to be recovered. Keep the original backup and check Recovered Files."
                }
            } catch {
                digits = ""; failures += 1
                message = error.localizedDescription
            }
            working = false
        }
    }
}

/// Both the asynchronous capabilities lookup and its result must belong to the
/// same screen. No authentication is requested by this availability probe.
@MainActor enum VaultBiometricOffer {
    static func available(while visible: () -> Bool, probe: () async -> Bool) async -> Bool {
        guard !Task.isCancelled, visible() else { return false }
        let ready = await probe()
        return ready && !Task.isCancelled && visible()
    }
}

/// Counts down a lockout and reports when it ends.
private struct LockoutCountdown: View {
    let seconds: TimeInterval
    let ended: () -> Void
    @State private var end = Date()
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, Int(end.timeIntervalSince(context.date).rounded(.up)))
            Label(left > 0 ? "Try again in " + Self.format(left) : "You can try again now", systemImage: "hourglass")
                .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                .onChange(of: left == 0) { _, done in if done { ended() } }
        }
        .onAppear { end = Date().addingTimeInterval(seconds) }
        .accessibilityIdentifier("vault.lockout")
    }
    static func format(_ seconds: Int) -> String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
}
