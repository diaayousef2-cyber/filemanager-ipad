import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// The screen behind the folder sequence: unlock, first-time setup, and restoring a
/// backup. The passcode is the only secret. Part of the window (RootView), over everything else.
struct VaultAccessView: View {
    @EnvironmentObject private var model: AppModel

    enum Step: Equatable {
        case unlock
        case create
        case confirm(String)
        /// The backup's own passcode opens it.
        case restore(URL)
        var id: Int { switch self { case .unlock: 0; case .create: 1; case .confirm: 2; case .restore: 3 } }
    }
    private enum Folder { case backup, copy }

    @State private var leaving = false
    @State private var step: Step?
    @State private var digits = ""
    @State private var failures = 0
    @State private var message: String?
    @State private var working = false
    @State private var lockout: LockoutStatus?
    @State private var triedBiometrics = false
    @State private var biometricReady = false
    /// Looked up once: each lookup creates an LAContext.
    @State private var biometricKind = BiometricKind.none
    @State private var forgotHelp = false
    @State private var choosing = false
    @State private var folder = Folder.backup
    @AppStorage("shufflePasscodeKeys") private var shuffled = false

    private var now: Step { step ?? (model.hasVault ? .unlock : .create) }
    /// The passcode was right and the library is being shown.
    private var opened: Bool { model.inVault }
    private var lockedOut: Bool { (lockout?.remaining ?? 0) > 0 }

    var body: some View {
        // Never scrolls: everything fits the height left to it (see `PasscodeLayout`).
        PasscodeLayout(reserved: (330, 170)) { key, compact in
            VStack(spacing: compact ? 14 : 26) {
                header(compact: compact).id(now.id).arrives(x: 30)
                pad(key: key)
                VStack(spacing: Design.Space.s) {
                    if let message {
                        Text(message).font(.callout).foregroundStyle(Design.danger).multilineTextAlignment(.center)
                            .frame(maxWidth: 420).accessibilityIdentifier("vault.message").arrives(y: -6)
                    }
                    below
                }
                .opacity(opened ? 0 : 1)
            }
            .padding(.horizontal, 24).padding(.vertical, compact ? 8 : 24)
        }
        .overlay(alignment: .topLeading) { leave }
        .background { PasscodeBackdrop(lit: opened) }
        .motion(value: now.id)
        .motion(Design.Motion.fade, value: message)
        .motion(value: lockedOut)
        .motion(value: opened)
        .accessibilityAddTraits(.isModal)
        .task { await start() }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            switch (folder, result) {
            case (.backup, .success(let url)): go(.restore(url))
            case (.copy, .success(let url)): copyLibrary(to: url)
            case (_, .failure(let error)): if (error as? CocoaError)?.code != .userCancelled { message = error.localizedDescription }
            }
        }
        .alert("Forgot your passcode?", isPresented: $forgotHelp) {
            Button("Copy Encrypted Library…") { folder = .copy; choosing = true }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Nobody can reset it, and nothing here is deleted. If it comes back to you later, the library opens as it was. A copy of the encrypted library can be opened with its passcode on another iPad or with the Windows tool. Keep its files together.")
        }
    }

    // MARK: Around the pad

    private var leave: some View {
        HStack(spacing: Design.Space.s) {
            IconButton("Cancel", symbol: "xmark", glass: .regular) {
                leaving = true; digits = ""; model.unlockPrompt = false
            }
            .accessibilityIdentifier("vault.cancel").keyboardShortcut(.cancelAction)
            if showsBack {
                IconButton("Back", symbol: "chevron.backward", glass: .regular) { go(model.hasVault ? .unlock : .create) }.arrives(x: -10, scale: 0.8)
            }
        }
        .padding(.horizontal, Design.Space.l).padding(.vertical, Design.Space.s)
        .disabled(working || opened).opacity(opened ? 0 : 1)
    }
    private var showsBack: Bool {
        switch now {
        case .confirm, .restore: true
        case .unlock, .create: false
        }
    }

    /// Compact (a short screen, or the keyboard is up): no large symbol, smaller type.
    private func header(compact: Bool) -> some View {
        VStack(spacing: compact ? 6 : 12) {
            if !compact {
                Image(systemName: opened ? "lock.open.fill" : headerSymbol)
                    .font(.largeTitle).imageScale(.large)
                    .symbolRenderingMode(.hierarchical)
                    .contentTransition(.symbolEffect(.replace))
                    .foregroundStyle(Design.accent)
                    .frame(width: 88, height: 88)
                    .background(Design.accent.opacity(opened ? 0.24 : 0.12), in: Circle())
                    .overlay { if working, !opened { ProgressRing(size: 88).transition(.opacity) } }
                    .scaleEffect(opened ? 1.08 : 1)
                    .accessibilityHidden(true)
            }
            Text(title).font(compact ? .title3.bold() : .title2.bold()).multilineTextAlignment(.center).accessibilityAddTraits(.isHeader)
            if let subtitle { Text(subtitle).font(compact ? .callout : .body).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 440) }
            if compact, working { ProgressView().controlSize(.small) }
        }
        .motion(Design.Motion.fade, value: working)
    }
    private var headerSymbol: String {
        switch now {
        case .unlock: "lock.fill"
        case .create, .confirm: "lock.badge.clock"
        case .restore: "externaldrive.badge.checkmark"
        }
    }
    private var title: String {
        switch now {
        case .unlock: "Private Library"
        case .create: "Create a Passcode"
        case .confirm: "Enter It Again"
        case .restore: "Restore a Backup"
        }
    }
    private var subtitle: String? {
        switch now {
        case .unlock: nil
        case .create: "Use 4 to 6 digits. The passcode is the only way in: nobody can reset it. Keep it somewhere safe, and keep a backup."
        case .confirm(let first): Passcode.isEasyToGuess(first) ? "This passcode is easy to guess. You can still use it, or go back and choose another." : nil
        case .restore: "Enter the passcode the backed-up library used."
        }
    }

    // MARK: Steps

    private func pad(key: CGFloat) -> some View {
        let existing: Bool, submit: String
        switch now {
        case .unlock: existing = true; submit = "Open"
        case .create: existing = false; submit = "Continue"
        case .confirm: existing = false; submit = "Create Library"
        case .restore: existing = true; submit = "Restore"
        }
        return PasscodePad(digits: $digits, submitTitle: submit, entry: existing ? .existing(refused: failures > 0) : .choosing, shuffled: shuffled,
                           biometric: now == .unlock && biometricReady ? biometricKind : .none,
                           disabled: working || opened || (now == .unlock && lockedOut), failures: failures, succeeded: opened, key: key,
                           onBiometric: unlockWithBiometrics, onSubmit: submitted)
    }
    @ViewBuilder private var below: some View {
        switch now {
        case .unlock:
            if let lockout, lockedOut {
                LockoutCountdown(seconds: lockout.remaining) { Task { await refreshLockout() } }.id(lockout.failures).arrives(y: -6)
                if biometricReady {
                    // The keypad waits out the lockout; Face ID does not have to.
                    Button("Use " + biometricKind.name, systemImage: biometricKind.symbol, action: unlockWithBiometrics)
                        .secondaryAction().disabled(working).accessibilityIdentifier("vault.biometricDuringLockout")
                }
            }
            Button("Forgot Passcode?") { forgotHelp = true }.font(.callout).disabled(working).accessibilityIdentifier("vault.forgot")
        case .create:
            Button("Restore from a Backup…") { folder = .backup; choosing = true }.font(.callout).disabled(working).accessibilityIdentifier("vault.restore")
        case .confirm, .restore: EmptyView()
        }
    }
    private func submitted() {
        switch now {
        case .unlock: unlock()
        case .create: let first = digits; go(.confirm(first))
        case .confirm(let first):
            guard digits == first else {
                go(.create); failures += 1
                message = "The passcodes did not match. Try again."
                return
            }
            create(first)
        case .restore(let source): restore(source)
        }
    }

    // MARK: Actions

    private func start() async {
        // SwiftUI cancels this task if the screen leaves during either actor lookup.
        // The epoch/prompt checks also cover an explicit cancel in the same turn.
        let epoch = model.epoch
        func visible() -> Bool { !leaving && model.unlockPrompt && !model.inVault && model.epoch == epoch }
        guard !Task.isCancelled, visible() else { return }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        // Settled once: `hasVault` can change under the screen while a library is being made.
        if step == nil { step = model.hasVault ? .unlock : .create }
        guard model.hasVault, now == .unlock else { return }
        biometricKind = model.biometricKind
        let status = await model.lockoutStatus()
        guard !Task.isCancelled, visible() else { return }
        lockout = status
        let ready = await VaultBiometricOffer.available(while: visible) { await model.vault.biometricUnlockAvailable() }
        guard !Task.isCancelled, visible() else { return }
        biometricReady = ready
        // Face ID must not steal focus after typing begins or other UI opens.
        if ready, !triedBiometrics, !working, digits.isEmpty, !forgotHelp, !choosing, now == .unlock { unlockWithBiometrics() }
    }
    private func go(_ next: Step) { digits = ""; message = nil; failures = 0; step = next }
    private func refreshLockout() async {
        guard model.hasVault else { lockout = nil; return }
        lockout = await model.lockoutStatus()
    }
    private func unlock() {
        let code = digits
        working = true; message = nil
        Task {
            do { try await model.unlock(code); PasscodeEntry.accepted(digits: code.count) }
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
                PasscodeEntry.accepted(digits: code.count)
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
    private func copyLibrary(to folder: URL) {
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
            HStack(spacing: Design.Space.s) {
                ProgressRing(value: seconds > 0 ? Double(left) / seconds : 0, size: 20)
                RollingText(left > 0 ? "Try again in " + Self.format(left) : "You can try again now", value: Double(left))
            }
            .font(.callout).foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
            .onChange(of: left == 0) { _, done in if done { ended() } }
        }
        .onAppear { end = Date().addingTimeInterval(seconds) }
        .accessibilityIdentifier("vault.lockout")
    }
    static func format(_ seconds: Int) -> String { String(format: "%d:%02d", seconds / 60, seconds % 60) }
}
