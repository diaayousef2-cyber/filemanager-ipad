import SwiftUI
import FileManagerCore

/// "Identify as": the browser's name to websites, from a list of common browsers or typed in. A typed name
/// is used only when confirmed, so pages do not reload with every letter.
struct BrowserAgentField: View {
    /// The browser's own choice, offered as Default on a website; nil in the browser's settings.
    let defaultName: String?
    let choice: BrowserAgent?
    let custom: String
    var choose: (BrowserAgent?) -> Void
    var useCustom: (String) -> Void
    @State private var draft = ""
    @State private var writing = false

    var body: some View {
        Group {
            Picker(selection: Binding(get: { writing ? .custom : choice }, set: { value in
                if value == .custom { draft = custom; writing = true } else { writing = false; choose(value) }
            })) {
                if let defaultName { Text("Default (\(defaultName))").tag(BrowserAgent?.none) }
                ForEach(BrowserAgent.allCases) { Text($0.rawValue).tag(Optional($0)) }
            } label: { RowLabel("Identify as", symbol: "theatermasks.fill") }
            .accessibilityIdentifier(defaultName == nil ? "browser.agent" : "site.agent")
            if writing || choice == .custom {
                TextField("User agent", text: $draft)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .submitLabel(.done).onSubmit(confirm)
                    .frame(minHeight: Design.Size.touch)
                    .accessibilityIdentifier("browser.customAgent")
                Button("Use This Identity", action: confirm).rowAction(prominent: true)
                    .disabled(BrowserAgent.cleanCustom(draft) == nil || (choice == .custom && BrowserAgent.cleanCustom(draft) == custom))
            }
        }
        .onAppear { draft = custom }
        .onChange(of: custom) { _, now in if !writing { draft = now } }
    }

    private func confirm() {
        guard let name = BrowserAgent.cleanCustom(draft) else { return }
        writing = false
        draft = name
        useCustom(name)
    }
}
