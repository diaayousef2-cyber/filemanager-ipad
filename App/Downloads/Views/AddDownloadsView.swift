import SwiftUI
import UniformTypeIdentifiers
import FileManagerCore

/// Adding downloads: one address or many, a numbered pattern, a list in a file, or the links of a page. Shows what
/// is behind each before anything is downloaded.
struct AddDownloadsView: View {
    let center: DownloadCenter
    let browser: BrowserModel
    /// Runs something once this sheet is gone (the quality picker opens over the same screen).
    let afterwards: (@escaping () -> Void) -> Void
    @State private var model: AddDownloadsModel
    @State private var originalProfile: UUID
    @State private var originalVault: UUID?
    @State private var choosing = false
    @State private var choosingStart = false
    @State private var importing = false
    @State private var advanced = false
    @EnvironmentObject private var app: AppModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool

    init(center: DownloadCenter, browser: BrowserModel, afterwards: @escaping (@escaping () -> Void) -> Void) {
        self.center = center; self.browser = browser; self.afterwards = afterwards
        _model = State(initialValue: AddDownloadsModel(center: center))
        _originalProfile = State(initialValue: browser.selectedSession)
        _originalVault = State(initialValue: center.activeVaultSession)
    }
    private var session: UUID { originalProfile }
    private var originalContextOpen: Bool {
        browser.browsingAvailable && browser.selectedSession == session && (!browser.privateLibrary || (center.vaultOpen && originalVault != nil && center.activeVaultSession == originalVault))
    }
    private var userAgent: String? { browser.userAgents[browser.selectedTab] }

    var body: some View {
        PanelSheet("Add Downloads", size: .large, close: .cancel,
                   confirm: PanelAction(model.selected.count > 1 ? "Add \(model.selected.count)" : "Download", enabled: !model.selected.isEmpty && !model.checksumWrong, id: "downloads.add.confirm") { start() }) {
            CardForm {
                source
                if !model.links.isEmpty {
                    found
                    if let url = model.single { single(url) }
                    options
                    more
                }
            }
            .motion(value: model.links)
            .motion(value: model.begin)
            .scrollDismissesKeyboard(.interactively)
        }
        .onAppear {
            if let pasted = browser.stage.downloadLinkDraft { browser.stage.downloadLinkDraft = nil; model.text = pasted } else { typing = true }
        }
        .task(id: model.previewRevision) { if originalContextOpen { await model.look(session: session, userAgent: userAgent) } }
        .givesCornersWay(while: importing)
        .fileImporter(isPresented: $importing, allowedContentTypes: [.plainText, .html, .commaSeparatedText, .data]) { result in load(result) }
        .sheet(isPresented: $choosing) {
            DestinationPicker(request: DestinationRequest(items: [], mode: .choose) { target in
                switch target {
                case .publicFolder(let path): model.destination = .publicFolder(path); model.destinationName = path.isEmpty ? "My Files" : (path as NSString).lastPathComponent
                case .vaultFolder(let id): model.destination = .vaultFolder(id); Task { model.destinationName = await center.vaultFolderName(id) }
                }
            }, model: app)
        }
        .message("Links", $model.problem)
    }

    private func load(_ result: Result<URL, Error>) {
        guard case .success(let url) = result else { return }
        Task {
            let text: String? = await BackgroundWork.runOrEmpty {
                let open = url.startAccessingSecurityScopedResource()
                defer { if open { url.stopAccessingSecurityScopedResource() } }
                return (try? BoundedIO.read(url, limit: 4 * 1_048_576)).map { String(decoding: $0, as: UTF8.self) }
            }
            if let text { model.text = text } else { model.problem = "This file could not be read." }
        }
    }

    private func start() {
        guard originalContextOpen else { browser.error = "The original library or browser session is no longer open."; dismiss(); return }
        let others = model.start(privately: browser.privateLibrary, session: session, userAgent: userAgent, page: browser.currentPageURL)
        if let first = others.first {
            let choice = StreamChoiceRequest(url: first.url, page: first.page, title: first.title, session: first.session,
                                             userAgent: first.userAgent, record: first.record, prepared: first, vaultSession: originalVault)
            let browser = browser
            afterwards { if browser.canUseStreamChoice(choice) { browser.streamRequest = choice } }
        } else if let notice = center.notice(privately: browser.privateLibrary) {
            browser.error = notice
        } else { Haptics.success() }
        dismiss()
    }

    // MARK: Sections

    private var source: some View {
        Section {
            TextField("https://example.com/file[01-20].jpg", text: $model.text, axis: .vertical)
                .lineLimit(2...8).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                .focused($typing).accessibilityIdentifier("downloads.add.text")
                // The iPad keyboard's Hide key can leave this field focused. Once it has
                // scrolled out, release its keyboard space before another row is touched.
                .onScrollVisibilityChange(threshold: 0.01) { visible in
                    if !visible, typing { typing = false }
                }
            HStack(spacing: Design.Space.s) {
                PasteButton(payloadType: String.self) { texts in
                    let pasted = texts.joined(separator: "\n")
                    Task { @MainActor in model.text = model.text.isEmpty ? pasted : model.text + "\n" + pasted }
                }
                .buttonBorderShape(.capsule).tint(Design.accent).fixedSize()
                Button("From a File…", systemImage: "doc.text") { importing = true }.rowAction()
                if let page = model.single ?? browser.currentPageURL {
                    Button(model.single == nil ? "Links of This Page" : "Links on It", systemImage: "link") { model.grab(page, session: session, userAgent: userAgent) }.rowAction()
                }
                if model.loading { ProgressRing(size: 22) }
            }
        } header: { Text("Addresses") } footer: {
            Text("One or many, each on its own line or inside other text. [01-20] stands for a row of numbers, [a-f] for letters.")
        }
    }

    private var found: some View {
        Section {
            ForEach(model.links, id: \.self) { url in
                Button { if model.chosen.contains(url) { model.chosen.remove(url) } else { model.chosen.insert(url) } } label: { LinkRow(url: url, title: model.titles[url], look: model.looks[url], chosen: model.chosen.contains(url), known: known(url)) }
                    .buttonStyle(.pressCard).accessibilityAddTraits(model.chosen.contains(url) ? .isSelected : [])
            }
        } header: {
            HStack {
                let size = model.size
                Text(Format.count(model.links.count, "link") + (size > 0 ? " · " + Format.bytes(size) : ""))
                Spacer()
                if model.links.count > 1 {
                    Button {
                        model.chosen = model.chosen.count == model.links.count ? [] : Set(model.links)
                    } label: {
                        Text(model.chosen.count == model.links.count ? "Select None" : "Select All")
                            .font(.subheadline)
                            .frame(minWidth: Design.Size.touch, minHeight: Design.Size.touch)
                            .contentShape(Rectangle())
                    }
                    .textCase(nil)
                    .accessibilityIdentifier("downloads.add.selectAll")
                }
            }
        } footer: { if model.truncated { Text("Only the first \(LinkBatch.limit.formatted()) are shown.") } }
    }
    private func known(_ url: URL) -> String? {
        switch center.known(DownloadRequest(url: url, session: session, privately: browser.privateLibrary)) {
        case .unfinished(let item): item.state == .paused || item.state.needsAttention ? "Goes on with the one that stopped" : "Already in the list"
        case .finished: "Downloaded before"
        case nil: nil
        }
    }

    @ViewBuilder private func single(_ url: URL) -> some View {
        if case .file(let file)? = model.looks[url] {
            Section {
                TextField("Name", text: $model.name).accessibilityIdentifier("downloads.add.name")
                LabeledContent("Size", value: file.size.map(Format.bytes) ?? "Not said")
                LabeledContent("After a Pause", value: file.resumable ? "Continues from saved bytes" : "Rechecks saved bytes")
                if let sum = file.checksum { LabeledContent("Checked With", value: sum.algorithm.rawValue + " from the server") }
            } header: { Text("File") }
        }
    }

    private var options: some View {
        Section("Download") {
            Button { choosing = true } label: {
                LabeledContent("Save To") { Text(model.destinationName ?? folder).foregroundStyle(.secondary) }.contentShape(Rectangle())
            }.foregroundStyle(.primary).accessibilityIdentifier("downloads.add.folder")
            startChoice
            if model.begin == .later { DatePicker("At", selection: $model.startAt, in: Date()..., displayedComponents: [.date, .hourAndMinute]) }
            Picker("Priority", selection: $model.priority) { ForEach(DownloadPriority.allCases.reversed()) { Text($0.title).tag($0) } }
            if model.selected.count == 1 { AfterwardsPicker(value: model.afterwards) { model.afterwards = $0 } }
        }
    }
    /// A transient Picker menu can disappear as the iPad sheet moves out of its
    /// keyboard position. Keep this choice presented until selection or cancellation.
    private var startChoice: some View {
        Button {
            typing = false
            choosingStart = true
        } label: {
            LabeledContent("Start") {
                HStack(spacing: Design.Space.xs) {
                    Text(model.begin.rawValue)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(Design.accent)
            }
            .frame(maxWidth: .infinity, minHeight: Design.Size.touch)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Start")
        .accessibilityValue(model.begin.rawValue)
        .confirmationDialog("Start", isPresented: $choosingStart, titleVisibility: .visible) {
            ForEach(AddDownloadsModel.Begin.allCases) { choice in
                Button(choice.rawValue) { model.begin = choice }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var folder: String {
        if app.inVault { return center.vaultFolder?.name ?? "Downloads" }
        return (center.settings.publicFolder as NSString).lastPathComponent + (center.settings.organizeByKind ? ", by kind" : "")
    }

    private var more: some View {
        Section {
            DisclosureGroup("More Options", isExpanded: $advanced) {
                Picker("Speed Limit", selection: $model.speedLimit) {
                    Text("None").tag(Int64(0))
                    ForEach(DownloadSettings.limits, id: \.self) { Text(Format.rate(Double($0))).tag($0) }
                }
                ConnectionsStepper(value: model.connections ?? center.settings.connections) { model.connections = $0 }
                field("User Name", $model.user).textContentType(.username)
                SecureField("Password", text: $model.password).textContentType(.password).onSubmit(model.lookAgain)
                field("Address of the Page It Is On", $model.referrer).keyboardType(.URL)
                field("Browser Name (User-Agent)", $model.agent)
                TextField("Headers, one on each line: Name: value", text: $model.headers, axis: .vertical).lineLimit(1...5)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced())
                if model.selected.count == 1 {
                    field("Checksum (MD5, SHA-1, SHA-256 or SHA-512)", $model.checksum)
                    if model.checksumWrong { Text("This is not a checksum.").font(.footnote).foregroundStyle(Design.warning) }
                    TextField("Other addresses of the same file", text: $model.mirrors, axis: .vertical).lineLimit(1...4).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            }
            .accessibilityIdentifier("downloads.add.more")
        } footer: { if advanced { Text("Sign-in and custom headers apply only to the first address’s site. Other addresses are used if a download stops.") } }
    }
    private func field(_ title: String, _ text: Binding<String>) -> some View {
        TextField(title, text: text).textInputAutocapitalization(.never).autocorrectionDisabled()
    }
}

private struct LinkRow: View {
    let url: URL
    let title: String?
    let look: AddDownloadsModel.Look?
    let chosen: Bool
    let known: String?
    var body: some View {
        HStack(spacing: Design.Space.m) {
            SelectionMark(selected: chosen)
            VStack(alignment: .leading, spacing: Design.Space.xxs) {
                Text(name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(2).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(problem ? Design.warning : Color.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            if look == .asking { ProgressRing(size: 20) }
        }
        .frame(minHeight: Design.Size.touch).contentShape(Rectangle())
    }
    private var name: String {
        if case .file(let file)? = look { return file.name }
        if let title, !title.isEmpty { return title }
        let last = url.lastPathComponent
        return last.isEmpty || last == "/" ? url.host ?? url.absoluteString : last
    }
    private var problem: Bool { if case .problem? = look { return true }; return false }
    private var detail: String {
        var parts: [String] = []
        if let known { parts.append(known) }
        switch look {
        case .file(let file)?: parts.append([file.size.map(Format.bytes) ?? "Size unknown", file.resumable ? nil : "rechecks saved bytes after a pause"].compactMap { $0 }.joined(separator: ", "))
        case .stream?: parts.append("Video stream: its quality is chosen next")
        case .page?: parts.append("Web page: looks for a video on it")
        case .problem(let text)?: parts.append(text)
        case .asking?, nil: break
        }
        parts.append(url.host ?? "")
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}
