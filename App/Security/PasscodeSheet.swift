import SwiftUI
import FileManagerCore

/// A keypad panel that verifies the current passcode, chooses a new one, or both.
struct PasscodeSheet: View {
    enum Mode { case verify(title: String), new(title: String, note: String), change }
    let mode: Mode
    /// Set while a backup replaces the library: the panel shows how far it is.
    var restoreProgress: Progress? = nil
    /// Tells at once whether the current passcode is right, before a new one is asked for (change).
    var check: ((_ current: String) async throws -> Void)? = nil
    /// Receives the current passcode (verify, change) and the new one (new, change).
    let action: (_ current: String, _ new: String) async throws -> Void

    private enum Stage: Int { case current, first, again }
    @Environment(\.dismiss) private var dismiss
    @AppStorage("shufflePasscodeKeys") private var shuffled = false
    @State private var stage: Stage?
    @State private var current = ""
    @State private var first = ""
    @State private var digits = ""
    @State private var failures = 0
    /// The current passcode was refused here: a longer one waits for the button.
    @State private var refused = false
    @State private var message: String?
    @State private var working = false
    @State private var succeeded = false
    @State private var running: Task<Void, Never>?

    private var restoring: Bool { restoreProgress != nil }
    private var start: Stage { if case .new = mode { return .first }; return .current }
    private var now: Stage { stage ?? start }

    var body: some View {
        PanelSheet(title, size: .large, close: .cancel, onClose: { running?.cancel(); dismiss() }) {
            PasscodeLayout(reserved: (180, 130)) { key, compact in
                VStack(spacing: compact ? 14 : 24) {
                    words
                        .id(now).arrives(x: 30)
                    if let restoreProgress, working { copying(restoreProgress).arrives(scale: 0.96) }
                    else {
                        PasscodePad(digits: $digits, submitTitle: restoring ? "Reset and Restore" : "Continue", entry: entry, shuffled: shuffled,
                                    disabled: working || succeeded, failures: failures, succeeded: succeeded, key: key, onSubmit: advance)
                    }
                    Text(message ?? " ").font(.callout).foregroundStyle(Design.danger).multilineTextAlignment(.center)
                        .frame(maxWidth: 420).contentTransition(.opacity)
                }
                .padding(.vertical, compact ? 8 : 24).padding(.horizontal, 20)
                .motion(value: now)
                .motion(value: working)
                .motion(Design.Motion.fade, value: message)
            }
            .background { PasscodeBackdrop(lit: succeeded) }
        }
        .interactiveDismissDisabled(working)
    }

    private var words: some View {
        VStack(spacing: Design.Space.s) {
            Text(prompt).font(.title3.weight(.semibold)).multilineTextAlignment(.center)
            if let note { Text(note).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 420) }
        }
    }
    private func copying(_ progress: Progress) -> some View {
        VStack(spacing: Design.Space.m) {
            ProgressRing(size: 54, symbol: "externaldrive")
            Text("Checking and copying the backup…").font(.callout)
            ProgressView(progress).frame(maxWidth: 360)
        }
        .padding(.vertical, Design.Space.xl)
    }

    private var title: String {
        switch mode { case .verify(let title), .new(let title, _): title; case .change: "Change Passcode" }
    }
    private var note: String? {
        if now == .again, Passcode.isEasyToGuess(first) { return "This passcode is easy to guess." }
        if case .new(_, let note) = mode, now == .first { return note }
        return now == .first ? "Use 4 to 6 digits." : nil
    }
    private var prompt: String {
        if restoring { return "Enter the backup’s passcode to replace both private libraries" }
        switch now {
        case .current: if case .verify = mode { return "Enter your passcode" }; return "Enter your current passcode"
        case .first: return "Enter a new passcode"
        case .again: return "Enter the new passcode again"
        }
    }
    private var entry: PasscodeEntry { now == .current ? .existing(refused: refused) : .choosing }

    private func advance() {
        let entered = digits
        message = nil
        switch now {
        case .current:
            if case .change = mode { verify(entered) } else { perform(current: entered, new: "") }
        case .first: digits = ""; first = entered; stage = .again
        case .again:
            guard entered == first else {
                digits = ""; failures += 1; first = ""; stage = .first
                message = "The passcodes did not match. Try again."
                return
            }
            perform(current: current, new: entered)
        }
    }
    private func verify(_ entered: String) {
        guard let check else { digits = ""; current = entered; stage = .first; return }
        working = true
        running = Task {
            do {
                try await check(entered)
                guard !Task.isCancelled else { return }
                working = false; digits = ""; current = entered; stage = .first
            } catch {
                working = false; digits = ""
                failures += 1; refused = true; message = error.localizedDescription
            }
        }
    }
    private func perform(current: String, new: String) {
        working = true
        if restoring { ScreenAwake.set(.restore, true) }
        running = Task {
            defer { if restoring { ScreenAwake.set(.restore, false) } }
            do {
                try await action(current, new)
                working = false; succeeded = true
                try? await Task.sleep(for: .milliseconds(350))
                dismiss()
            } catch {
                working = false; digits = ""
                failures += 1; message = error.localizedDescription
                // A wrong current passcode starts over; a refused new one asks again.
                if case .wrongPasscode? = error as? FMError { refused = true; self.current = ""; stage = start == .first ? .first : .current }
                else if case .verify = mode { stage = .current }
                else { first = ""; stage = .first }
            }
        }
    }
}
