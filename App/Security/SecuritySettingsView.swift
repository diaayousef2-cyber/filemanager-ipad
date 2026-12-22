import SwiftUI
import FileManagerCore

/// Settings → Passcode & Security, shown while the private library is open.
struct SecuritySettingsView: View {
    @EnvironmentObject private var model: AppModel
    let session: UUID
    private var current: Bool { model.inVault && model.privateAlbumSession == session }
    @State private var security: VaultSecurity?
    @State private var sheet: SecuritySheet?
    @State private var message: String?
    @State private var confirmEraseSecond = false
    @State private var integrity: String?
    @State private var checking = false
    @AppStorage("shufflePasscodeKeys") private var shuffled = false

    enum SecuritySheet: String, Identifiable {
        case changePasscode, enableBiometrics, secondPasscode
        var id: String { rawValue }
    }

    var body: some View {
        Form {
            Section {
                Button("Change Passcode…", systemImage: "lock.rotation") { sheet = .changePasscode }.accessibilityIdentifier("security.change")
                Toggle("Shuffle Keypad", isOn: $shuffled)
            } header: { Text("Passcode") } footer: {
                Text("Digits move to new places each time, so smudges on the screen do not give the passcode away.")
            }
            if let security, security.biometricKind != .none {
                Section {
                    Toggle(isOn: Binding(get: { security.biometrics }, set: { value in
                        if value { sheet = .enableBiometrics } else { run { try await model.vault.disableBiometrics(session: session) } }
                    })) { Label(biometricTitle(security.biometricKind), systemImage: security.biometricKind == .touchID ? "touchid" : "faceid") }
                    .accessibilityIdentifier("security.biometrics")
                } footer: {
                    Text("After the folder sequence, \(biometricTitle(security.biometricKind)) opens the library instead of the passcode. It opens the library it was turned on in.")
                }
            }
            Section {
                Picker("Lock After Leaving", selection: $model.privacyTimeout) { ForEach(PrivacyTimeout.allCases, id: \.self) { Text($0.title).tag($0) } }
                Toggle("Lock When Placed Face Down", isOn: $model.lockFaceDown)
            } header: { Text("Locking") } footer: {
                Text("Swipe down with three fingers anywhere, or press ⌘⇧L, to lock at once. After five wrong passcodes, each further try waits longer, up to an hour. Glancing at Control Center never locks or pauses anything; the library is only covered.")
            }
            if let security, security.mainLibrary {
                Section {
                    LabeledContent("Second Passcode", value: security.secondPasscode ? "On" : "Off")
                    Button(security.secondPasscode ? "Change Second Passcode…" : "Set Up Second Passcode…", systemImage: "rectangle.on.rectangle") { sheet = .secondPasscode }
                        .accessibilityIdentifier("security.second")
                    if security.secondPasscode {
                        Button("Turn Off Second Passcode", systemImage: "lock.slash") { run { try await model.vault.removeSecondPasscode(erasingContents: false, session: session) } }
                    }
                    Button("Erase Second Library…", systemImage: "trash", role: .destructive) { confirmEraseSecond = true }
                } header: { Text("Second Library") } footer: {
                    Text("A second passcode opens a separate library that looks exactly like this one, for when you have to open the app in front of someone. Its files are encrypted with their own key. Only this library can change or erase it.")
                }
            }
            Section {
                Button(checking ? "Checking…" : "Check Library Integrity", systemImage: "checkmark.shield") { checkIntegrity() }.disabled(checking)
                Button("Find Lost Files", systemImage: "arrow.uturn.backward.circle") { findLostFiles() }.disabled(checking)
                    .accessibilityIdentifier("security.findLost")
                if let integrity { Text(integrity).font(.footnote).foregroundStyle(.secondary) }
            } header: { Text("Protection") } footer: {
                Text("Files are encrypted with AES-256-GCM in authenticated 1 MB chunks. Find Lost Files puts back any file whose record was lost, for example to a crash during an import; nothing is ever deleted.")
            }
        }
        .appNavigationTitle("Passcode & Security")
        .task { await reload() }
        .sheet(item: $sheet, onDismiss: { Task { await reload() } }) { route in sheetContent(route) }
        .alert("Erase the second library?", isPresented: $confirmEraseSecond) {
            Button("Erase", role: .destructive) { run { try await model.vault.removeSecondPasscode(erasingContents: true, session: session) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Every file in the second library is deleted and its passcode stops working. This cannot be undone.") }
        .alert("Passcode & Security", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) { message = nil }
        } message: { Text(message ?? "") }
    }

    @ViewBuilder private func sheetContent(_ route: SecuritySheet) -> some View {
        switch route {
        case .changePasscode:
            PasscodeSheet(mode: .change) { current, new in try await model.vault.changePasscode(current: current, new: new, session: session) }
        case .enableBiometrics:
            PasscodeSheet(mode: .verify(title: "Turn On " + biometricTitle(security?.biometricKind ?? .faceID))) { current, _ in
                try await model.vault.enableBiometrics(passcode: current, session: session)
            }
        case .secondPasscode:
            PasscodeSheet(mode: .new(title: "Second Passcode", note: "Choose a passcode that differs from your main one. It opens the second library.")) { _, new in
                try await model.vault.setSecondPasscode(new, session: session)
            }
        }
    }

    private func biometricTitle(_ kind: BiometricKind) -> String {
        switch kind { case .touchID: return "Touch ID"; case .opticID: return "Optic ID"; default: return "Face ID" }
    }
    private func reload() async {
        guard current else { return }
        let info = try? await model.vault.security()
        if current { security = info }
    }
    private func run(_ action: @escaping () async throws -> Void) {
        guard current else { return }
        Task {
            guard current else { return }
            do { try await action() } catch { if current { message = error.localizedDescription } }
            await reload()
        }
    }
    private func findLostFiles() {
        guard current, !checking else { return }
        checking = true; integrity = nil
        Task {
            do {
                let found = try await model.vault.recoverLostFiles(session: session)
                guard current else { return }
                integrity = found == 0 ? "No lost files: every file has its record." : AppModel.count(found, "file") + " put back in “Recovered Files” or in their folders."
                if found > 0 { await model.refresh() }
            } catch { if current { integrity = error.localizedDescription } }
            if current { checking = false }
        }
    }
    private func checkIntegrity() {
        guard current, !checking else { return }
        checking = true; integrity = nil
        Task {
            do {
                let damaged = try await model.vault.verifySample(files: 400, session: session)
                guard current else { return }
                integrity = damaged.isEmpty ? "Checked up to 400 files at random: no damage found." : "Damaged: " + damaged.joined(separator: ", ")
            } catch { if current { integrity = error.localizedDescription } }
            if current { checking = false }
        }
    }
}

/// A keypad sheet that verifies the current passcode, chooses a new one, or both.
struct PasscodeSheet: View {
    enum Mode { case verify(title: String), new(title: String, note: String), change }
    let mode: Mode
    var restoreProgress: Progress? = nil
    private var restoring: Bool { restoreProgress != nil }
    /// Receives the current passcode (verify, change) and the new one (new, change).
    let action: (_ current: String, _ new: String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("shufflePasscodeKeys") private var shuffled = false
    @State private var stage = 0
    @State private var current = ""
    @State private var first = ""
    @State private var digits = ""
    @State private var failures = 0
    @State private var message: String?
    @State private var working = false
    @State private var running: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            PasscodeLayout(reserved: (170, 130)) { key, compact in
                VStack(spacing: compact ? 14 : 24) {
                    Text(prompt).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
                    if let note, stage == firstNewStage { Text(note).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420) }
                    if stage == firstNewStage + 1, Passcode.isEasyToGuess(first) {
                        Text("This passcode is easy to guess.").font(.callout).foregroundStyle(.orange)
                    }
                    if let restoreProgress, working {
                        Text("Checking and copying the backup…").font(.callout)
                        ProgressView(restoreProgress).frame(maxWidth: 360)
                    } else {
                        PasscodePad(digits: $digits, submitTitle: restoring ? "Reset and Restore" : "Continue", shuffled: shuffled, disabled: working, failures: failures, key: key, onSubmit: advance)
                    }
                    if let message { Text(message).font(.callout).foregroundStyle(.red).multilineTextAlignment(.center).frame(maxWidth: 420) }
                }
                .padding(.vertical, compact ? 8 : 24).padding(.horizontal, 20)
            }
            .background(Design.canvas.ignoresSafeArea())
            .appNavigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { running?.cancel(); dismiss() }.disabled(working && !restoring) } }
        }
        .interactiveDismissDisabled(working)
    }

    private var title: String {
        switch mode { case .verify(let title), .new(let title, _): return title; case .change: return "Change Passcode" }
    }
    private var note: String? { if case .new(_, let note) = mode { return note }; return nil }
    /// Stage index of the first new-passcode entry.
    private var firstNewStage: Int { if case .new = mode { return 0 }; return 1 }
    private var prompt: String {
        if restoring { return "Enter the backup passcode to replace both private libraries" }
        if case .verify = mode { return "Enter your passcode" }
        if stage < firstNewStage { return "Enter your current passcode" }
        return stage == firstNewStage ? "Enter a new passcode" : "Enter the new passcode again"
    }
    private func advance() {
        let entered = digits; digits = ""; message = nil
        switch mode {
        case .verify: perform(current: entered, new: "")
        case .new, .change:
            if stage < firstNewStage { current = entered; stage += 1 }
            else if stage == firstNewStage { first = entered; stage += 1 }
            else if entered != first { failures += 1; message = "The passcodes did not match. Try again."; stage = firstNewStage }
            else { perform(current: current, new: entered) }
        }
    }
    private func perform(current: String, new: String) {
        working = true
        running = Task {
            do { try await action(current, new); dismiss() }
            catch {
                failures += 1; message = error.localizedDescription
                // A wrong current passcode starts over; a refused new one asks again.
                if case .wrongPasscode? = error as? FMError { stage = 0 } else { stage = firstNewStage }
            }
            working = false
        }
    }
}
