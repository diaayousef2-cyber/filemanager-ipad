import SwiftUI
import FileManagerCore

/// Shows the visible pane's oldest question (dialog, sign-in, permission, open-in-app) as a centered
/// alert. Each button answers the prompt once; questions wait while a panel covers the browser.
struct BrowserPromptAlert: ViewModifier {
    @ObservedObject var model: BrowserModel
    let enabled: Bool
    @State private var text = ""
    @State private var user = ""
    @State private var password = ""

    func body(content: Content) -> some View {
        let prompt = enabled ? model.visiblePrompt : nil
        content
            .alert(prompt.map(title) ?? "", isPresented: Binding(get: { prompt != nil }, set: { _ in }), presenting: prompt) { prompt in
                buttons(prompt)
            } message: { prompt in
                Text(message(prompt))
            }
            .onChange(of: prompt?.id, initial: true) { _, _ in
                user = ""; password = ""; text = ""
                if let prompt, case .text(_, let value) = prompt.kind { text = value }
            }
            .onDisappear { user = ""; password = ""; text = "" }
    }

    private func title(_ prompt: BrowserPrompt) -> String {
        switch prompt.kind {
        case .alert, .confirm, .text: prompt.embedded ? "An embedded page on \(prompt.origin) says" : "\(prompt.origin) says"
        case .credentials(_, let failed, _): failed ? "Sign-in failed — try again" : "Sign in to \(prompt.origin)"
        case .permission(let kinds): "Allow \(prompt.origin) to use your \(ListFormatter.localizedString(byJoining: kinds.map { $0.title.lowercased() }))?"
        case .openApp(_, let app): "Open in \(app.name)?"
        }
    }

    private func message(_ prompt: BrowserPrompt) -> String {
        switch prompt.kind {
        case .alert(let text), .confirm(let text), .text(let text, _): return text
        case .credentials(let realm, _, let secure):
            var parts: [String] = []
            if let realm { parts.append("The site says: “\(realm)”.") }
            if !secure { parts.append("This connection isn’t private: your password will be sent unencrypted.") }
            parts.append("The browser remembers it until the app quits, never on disk.")
            return parts.joined(separator: " ")
        case .permission:
            return (prompt.embedded ? "The request comes from a frame embedded in this page. " : "") + "“Allow” and “Don’t Allow” are remembered for the website; you can change them in its site controls."
        case .openApp(let url, _):
            return "\(prompt.origin) wants to open “\(String(url.absoluteString.prefix(160)))”."
        }
    }

    @ViewBuilder private func buttons(_ prompt: BrowserPrompt) -> some View {
        switch prompt.kind {
        case .alert:
            Button("OK") { model.answer(prompt, BrowserPromptAnswer(accepted: true)) }
            blockButton(prompt)
        case .confirm:
            Button("OK") { model.answer(prompt, BrowserPromptAnswer(accepted: true)) }
            Button("Cancel", role: .cancel) { model.answer(prompt, .dismissed) }
            blockButton(prompt)
        case .text:
            TextField("Response", text: $text).accessibilityIdentifier("browser.prompt.text")
            Button("OK") { model.answer(prompt, BrowserPromptAnswer(accepted: true, text: String(text.prefix(10_000)))) }
            Button("Cancel", role: .cancel) { model.answer(prompt, .dismissed) }
            blockButton(prompt)
        case .credentials:
            TextField("User name", text: $user).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                .accessibilityIdentifier("browser.auth.user")
            SecureField("Password", text: $password).textContentType(.password).accessibilityIdentifier("browser.auth.password")
            Button("Sign In") { model.answer(prompt, BrowserPromptAnswer(accepted: true, user: user, password: password)) }
            Button("Cancel", role: .cancel) { model.answer(prompt, .dismissed) }
        case .permission:
            Button("Allow") { model.answer(prompt, BrowserPromptAnswer(accepted: true, permission: .allow)) }
            Button("Allow While Visiting") { model.answer(prompt, BrowserPromptAnswer(accepted: true, permission: .allowWhileVisiting)) }
            Button("Don’t Allow", role: .destructive) { model.answer(prompt, BrowserPromptAnswer(accepted: true, permission: .deny)) }
            Button("Not Now", role: .cancel) { model.answer(prompt, .dismissed) }
        case .openApp:
            Button("Open") { model.answer(prompt, BrowserPromptAnswer(accepted: true)) }
            Button("Cancel", role: .cancel) { model.answer(prompt, .dismissed) }
        }
    }

    @ViewBuilder private func blockButton(_ prompt: BrowserPrompt) -> some View {
        if prompt.offerBlock {
            Button("Block Dialogs from This Page", role: .destructive) { model.answer(prompt, BrowserPromptAnswer(blockDialogs: true)) }
        }
    }
}
