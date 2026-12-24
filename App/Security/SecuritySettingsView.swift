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
    @State private var question: Confirmation?
    @State private var result: CheckResult?
    @State private var checking: Check?
    @AppStorage("shufflePasscodeKeys") private var shuffled = false

    private enum SecuritySheet: String, Identifiable {
        case changePasscode, enableBiometrics, secondPasscode
        var id: String { rawValue }
    }
    private enum Check { case integrity, lostFiles }
    private struct CheckResult: Equatable { let text: String; let good: Bool }

    var body: some View {
        @Bindable var model = model
        SettingsForm("Passcode & Security") {
            Section {
                Button { sheet = .changePasscode } label: { RowLabel("Change Passcode…", symbol: "lock.rotation") }
                    .accessibilityIdentifier("security.change").setting("security.change")
                if let security, security.biometricKind != .none {
                    Toggle(isOn: Binding(get: { security.biometrics }, set: { value in
                        if value { sheet = .enableBiometrics } else { run { try await model.vault.disableBiometrics(session: session) } }
                    })) { RowLabel(security.biometricKind.name, detail: "Opens this library after the folder sequence, instead of the passcode.", symbol: security.biometricKind.symbol, tint: .green) }
                        .accessibilityIdentifier("security.biometrics").setting("security.biometrics")
                }
                Toggle(isOn: $shuffled) { RowLabel("Shuffle Keypad", detail: "New places each time, so smudges give nothing away.", symbol: "shuffle", tint: .gray) }
            }
            Section {
                Picker(selection: $model.privacyTimeout) { ForEach(PrivacyTimeout.allCases, id: \.self) { Text($0.title).tag($0) } } label: { RowLabel("Lock After Leaving", symbol: "lock.badge.clock.fill") }.setting("security.lock")
                SettingToggle("Lock When Placed Face Down", symbol: "ipad.gen2", isOn: $model.lockFaceDown)
            } header: { Text("Locking") } footer: {
                Text("The lock in the corner, a swipe down with three fingers, or ⌘⇧L lock at once. Recording or mirroring the screen locks too. Control Center only covers the library.")
            }
            if let security, security.mainLibrary { secondLibrary(security) }
            Section {
                Button { check(.integrity) } label: { checkLabel("Check Library Integrity", symbol: "checkmark.shield", tint: .blue, .integrity) }
                Button { check(.lostFiles) } label: { checkLabel("Find Lost Files", symbol: "arrow.uturn.backward", tint: .orange, .lostFiles) }
                    .accessibilityIdentifier("security.findLost").setting("security.findLost")
                if let result {
                    Label(result.text, systemImage: result.good ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.subheadline).foregroundStyle(result.good ? Design.success : Design.warning).transition(.opacity)
                }
            } header: { Text("Care") } footer: {
                Text("Find Lost Files can recover items missing after an interrupted import. It never deletes files.")
            }
            .disabled(checking != nil)
        }
        .motion(value: security)
        .motion(value: result)
        .task { await reload() }
        .sheet(item: $sheet, onDismiss: { Task { await reload() } }) { route in sheetContent(route) }
        .confirmation($question)
        .message("Passcode & Security", $message)
    }

    private func secondLibrary(_ security: VaultSecurity) -> some View {
        Section {
            Button { sheet = .secondPasscode } label: {
                RowLabel(security.secondPasscode ? "Change Second Passcode…" : "Set Up Second Passcode…", symbol: "rectangle.on.rectangle", value: security.secondPasscode ? "On" : "Off")
            }
            .accessibilityIdentifier("security.second").setting("security.second")
            if security.secondPasscode {
                Button("Turn Off Second Passcode") { run { try await model.vault.removeSecondPasscode(erasingContents: false, session: session) } }
            }
            Button(role: .destructive) {
                question = Confirmation("Erase the second library?", message: "Every file in the second library is deleted and its passcode stops working. This cannot be undone.", action: "Erase Second Library") {
                    run { try await model.vault.removeSecondPasscode(erasingContents: true, session: session) }
                }
            } label: { RowLabel("Erase Second Library…", symbol: "trash", destructive: true) }
        } header: { Text("Second Library") } footer: {
            Text("A second passcode opens a separate library. Turning it off keeps its files; setting one up again opens them.")
        }
    }
    private func checkLabel(_ title: String, symbol: String, tint: Color, _ kind: Check) -> some View {
        HStack {
            RowLabel(title, symbol: symbol, tint: tint)
            Spacer()
            if checking == kind { ProgressRing(size: 20).transition(.opacity) }
        }
        .motion(Design.Motion.fade, value: checking)
    }

    @ViewBuilder private func sheetContent(_ route: SecuritySheet) -> some View {
        switch route {
        case .changePasscode:
            PasscodeSheet(mode: .change) { current, new in try await model.vault.changePasscode(current: current, new: new, session: session) }
        case .enableBiometrics:
            PasscodeSheet(mode: .verify(title: "Turn On " + (security?.biometricKind ?? .faceID).name)) { current, _ in
                try await model.vault.enableBiometrics(passcode: current, session: session)
            }
        case .secondPasscode:
            PasscodeSheet(mode: .new(title: "Second Passcode", note: "Choose 4 to 6 digits that differ from your main passcode. They open the second library.")) { _, new in
                try await model.vault.setSecondPasscode(new, session: session)
            }
        }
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
    private func check(_ kind: Check) {
        guard current, checking == nil else { return }
        checking = kind; result = nil
        Task {
            do {
                switch kind {
                case .integrity:
                    let damaged = try await model.vault.verifySample(files: 400, session: session)
                    guard current else { return }
                    result = damaged.isEmpty ? CheckResult(text: "Checked up to 400 files at random: no damage found.", good: true)
                        : CheckResult(text: "Damaged: " + damaged.joined(separator: ", ") + ". Restore them from a backup.", good: false)
                case .lostFiles:
                    let found = try await model.vault.recoverLostFiles(session: session)
                    guard current else { return }
                    result = CheckResult(text: found == 0 ? "No lost files: every file has its record." : Format.count(found, "file") + " put back in “Recovered Files” or in their folders.", good: true)
                    if found > 0 { await model.refresh() }
                }
            } catch { if current { result = CheckResult(text: error.localizedDescription, good: false) } }
            if current { checking = nil }
        }
    }
}
