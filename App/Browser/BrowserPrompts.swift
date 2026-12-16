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
                guard let prompt else { return }
                user = ""; password = ""
                if case .text(_, let value) = prompt.kind { text = value } else { text = "" }
            }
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

/// A failed page: what happened, what to do, and the way forward.
struct BrowserErrorPage: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let failure: BrowserPageError
    @State private var details = false

    var body: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            ScrollView {
                VStack(spacing: 18) {
                    Image(systemName: failure.symbol).font(.system(size: 44, weight: .medium))
                        .foregroundStyle(isInsecure ? Color.red : Color.secondary)
                        .padding(.top, 60).accessibilityHidden(true)
                    Text(failure.title).font(.title2.weight(.bold)).multilineTextAlignment(.center)
                    if let host = failure.url?.host { Text(host).font(.headline).foregroundStyle(.secondary) }
                    Text(failure.advice).font(.body).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 460)
                    HStack(spacing: 12) {
                        if isInsecure || model.views[tab]?.canGoBack == true {
                            Button("Go Back", systemImage: "chevron.left") { model.pageErrors[tab] = nil; model.goBack(tab) }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                                .disabled(model.views[tab]?.canGoBack != true)
                        }
                        if !isInsecure {
                            Button("Try Again", systemImage: "arrow.clockwise") { model.reload(tab) }
                                .buttonStyle(.borderedProminent).controlSize(.large)
                                .accessibilityIdentifier("browser.error.retry")
                        }
                    }
                    if !failure.detail.isEmpty {
                        DisclosureGroup("Details", isExpanded: $details) {
                            Text(failure.detail + (failure.url.map { "\n" + $0.absoluteString } ?? "")).font(.footnote.monospaced())
                                .foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                        }.frame(maxWidth: 460)
                    }
                    if failure.canVisitAnyway {
                        Button("Visit This Website Anyway", role: .destructive) { model.visitAnyway(tab) }
                            .font(.footnote).padding(.top, 20)
                            .accessibilityIdentifier("browser.error.visitAnyway")
                        Text("The exception lasts until the app quits.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.errorPage")
    }

    private var isInsecure: Bool {
        if case .insecure = failure.kind { return true }
        return failure.kind == .clientCertificate
    }
}

/// A short notice over a page that stays shown.
struct BrowserBannerView: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    let banner: BrowserBanner

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: banner.symbol).foregroundStyle(Design.accent).accessibilityHidden(true)
            Text(banner.title).font(.subheadline.weight(.medium)).lineLimit(3)
            Spacer(minLength: 6)
            if let search = banner.search {
                Button("Search Instead") { model.searchInstead(search, tab: tab) }.buttonStyle(.bordered).controlSize(.small)
            }
            if banner.retry {
                Button("Retry") { model.reload(tab) }.buttonStyle(.bordered).controlSize(.small)
            }
            Button { model.dismissBanner(tab) } label: {
                Image(systemName: "xmark").font(.caption.weight(.bold)).frame(width: 30, height: 30).contentShape(Rectangle())
            }
            .buttonStyle(.pressCard).accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .frame(maxWidth: 640)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.banner")
    }
}
