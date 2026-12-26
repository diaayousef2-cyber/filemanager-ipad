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
    @State private var checkJob: FileJob?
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
                    })) { RowLabel(security.biometricKind.name, detail: "Opens this library after the folder sequence, instead of the passcode.", symbol: security.biometricKind.symbol, tint: Design.success) }
                        .accessibilityIdentifier("security.biometrics").setting("security.biometrics")
                }
                Toggle(isOn: $shuffled) { RowLabel("Shuffle Keypad", detail: "New places each time, so smudges give nothing away.", symbol: "shuffle", tint: Design.Topic.calm.color) }.setting("security.shuffle")
            }
            Section {
                Picker(selection: $model.privacyTimeout) { ForEach(PrivacyTimeout.allCases, id: \.self) { Text($0.title).tag($0) } } label: { RowLabel("Lock After Leaving", symbol: "lock.badge.clock.fill") }.setting("security.lock")
                SettingToggle("Lock When Placed Face Down", symbol: "ipad.gen2", isOn: $model.lockFaceDown).setting("security.faceDown")
            } header: { Text("Locking") } footer: {
                Text("The lock in the corner, a swipe down with three fingers, or ⌘⇧L lock at once. Recording or mirroring the screen locks too. Control Center only covers the library.")
            }
            screenshots
            if let security, security.mainLibrary { secondLibrary(security) }
            Section {
                Button { check(.integrity) } label: { checkLabel("Check Library Integrity", detail: "Reads every file once and names those that are damaged.", symbol: "checkmark.shield", tint: Design.Topic.text.color, .integrity) }
                    .accessibilityIdentifier("security.integrity").setting("security.integrity")
                Button { check(.lostFiles) } label: { checkLabel("Find Lost Files", symbol: "arrow.uturn.backward", tint: Design.Topic.tools.color, .lostFiles) }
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

    private var screenshots: some View {
        @Bindable var model = model
        let support = ScreenGuard.shared.support
        return Section {
            SettingToggle("Hide from Screenshots", symbol: "eye.slash.fill", isOn: support == .missing ? .constant(false) : $model.hideFromScreenshots)
                .disabled(support == .missing)
                .accessibilityIdentifier("security.screenshots").setting("security.screenshots")
        } footer: { Text(Self.screenshotNote(support)) }
    }
    /// What is covered and what is not, as far as this iPadOS lets the app know.
    static func screenshotNote(_ support: ScreenGuard.Support) -> String {
        let outside = "Dragged files, Picture in Picture, AirPlay video and the keyboard are drawn by iPadOS and can still be seen."
        return switch support {
        case .confirmed: "The app hides its window in screenshots while the library is open. " + outside
        case .unconfirmed: "Screenshot protection could not be confirmed. Before relying on it, take a screenshot of this page and check in Photos that the app’s window is black. " + outside
        case .missing: "This version of iPadOS does not let the app hide its screens. Screenshots show the library, and a message reminds you after each one."
        }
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
    private func checkLabel(_ title: String, detail: String? = nil, symbol: String, tint: Color, _ kind: Check) -> some View {
        HStack {
            RowLabel(title, detail: detail, symbol: symbol, tint: tint)
            Spacer()
            if checking == kind {
                if kind == .integrity, let checkJob { JobRing(job: checkJob).transition(.opacity) } else { ProgressRing(size: 20).transition(.opacity) }
            }
        }
        .motion(Design.Motion.fade, value: checking)
    }

    @ViewBuilder private func sheetContent(_ route: SecuritySheet) -> some View {
        switch route {
        case .changePasscode:
            PasscodeSheet(mode: .change, check: { try await model.vault.checkPasscode($0, session: session) }) { current, new in
                try await model.vault.changePasscode(current: current, new: new, session: session)
            }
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
                    let job = model.checkEveryFile()
                    checkJob = job
                    await job.finished()
                    checkJob = nil
                    guard current else { return }
                    let damaged = job.failures.map(\.name)
                    if !damaged.isEmpty {
                        let more = damaged.count > 5 ? " and \((damaged.count - 5).formatted()) more" : ""
                        result = CheckResult(text: Format.count(damaged.count, "file") + (damaged.count == 1 ? " is" : " are") + " damaged: " + damaged.prefix(5).joined(separator: ", ") + more + ". Restore from a backup.", good: false)
                    } else if job.state == .finished { result = CheckResult(text: "Every file is sound (" + Format.count(job.total, "file") + ").", good: true) }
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

/// How far a job is, in a row.
private struct JobRing: View {
    @ObservedObject var job: FileJob
    var body: some View {
        HStack(spacing: Design.Space.s) {
            if let fraction = job.fraction { RollingText(Format.percent(fraction), value: fraction).font(.caption).foregroundStyle(.secondary) }
            ProgressRing(value: job.fraction, size: 20)
        }
        .accessibilityElement(children: .combine)
    }
}
