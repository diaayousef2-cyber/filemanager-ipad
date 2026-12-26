import SwiftUI
import FileManagerCore

/// "Ask before downloading": one download that waits for Save, Save As… or Cancel.
struct SaveQuestion: Identifiable {
    /// What was changed; nil: as it would be saved anyway.
    struct Answer { var name: String?, destination: DownloadDestination? }
    let id = UUID()
    let name: String
    let host: String?
    let size: Int64?
    /// Called once; nil: do not download.
    let answer: @MainActor (Answer?) -> Void
}

extension BrowserModel {
    var saveQuestion: SaveQuestion? { stage.saveQuestions.first }

    /// Asks if the settings say so; otherwise the answer is Save.
    func askToSave(_ name: String, from url: URL?, size: Int64?, then answer: @escaping @MainActor (SaveQuestion.Answer?) -> Void) {
        guard downloads?.settings.askBefore == true else { answer(.init()); return }
        stage.saveQuestions.append(SaveQuestion(name: name, host: url?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }, size: size.flatMap { $0 > 0 ? $0 : nil }, answer: answer))
    }
    func answerSave(_ id: UUID, _ answer: SaveQuestion.Answer?) {
        guard let index = stage.saveQuestions.firstIndex(where: { $0.id == id }) else { return }
        stage.saveQuestions.remove(at: index).answer(answer)
    }
    /// The browser goes away: nothing that waits is downloaded.
    func dropSaveQuestions() {
        let waiting = stage.saveQuestions
        stage.saveQuestions = []
        for question in waiting { question.answer(nil) }
    }
}

/// Shows the question over the browser or over the panel that is open (`DownloadChoiceSheets`).
struct SaveQuestionPrompt: ViewModifier {
    @ObservedObject var browser: BrowserModel
    let center: DownloadCenter
    let enabled: Bool
    let finished: () -> Void
    let dismissed: () -> Void
    /// The one whose alert was answered; it stays in the queue until the alert has gone.
    @State private var answered: UUID?
    @State private var renaming: SaveQuestion?

    func body(content: Content) -> some View {
        let question = enabled ? browser.saveQuestion : nil
        content
            .alert(question.map { "Download “\($0.name)”?" } ?? "Download?",
                   isPresented: Binding(get: { question != nil && question?.id != answered }, set: { _ in }), presenting: question) { question in
                Button("Save") { after(question) { browser.answerSave(question.id, .init()); finished(); dismissed() } }
                Button("Save As…") { after(question) { renaming = question } }
                Button("Cancel", role: .cancel) { after(question) { browser.answerSave(question.id, nil); dismissed() } }
            } message: { question in Text(facts(question)) }
            // Put away by something else than its buttons: the question is asked again, or it would hold up every download after it.
            .sheet(item: $renaming, onDismiss: { answered = nil }) { question in
                SaveAsSheet(question: question, center: center, privately: browser.privateLibrary) { answer in
                    renaming = nil
                    browser.answerSave(question.id, answer)
                    if answer != nil { finished() }
                    dismissed()
                }
                .interactiveDismissDisabled()
            }
    }
    /// The alert leaves first: UIKit shows nothing new while it is on its way out.
    private func after(_ question: SaveQuestion, _ action: @escaping () -> Void) {
        answered = question.id
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            action()
        }
    }
    private func facts(_ question: SaveQuestion) -> String {
        var parts = [question.size.map(Format.bytes), question.host.map { "from " + $0 }].compactMap { $0 }
        parts = parts.isEmpty ? [] : [parts.joined(separator: " ")]
        return (parts + ["Save puts it into " + Self.folder(center, privately: browser.privateLibrary) + "."]).joined(separator: "\n")
    }
    static func folder(_ center: DownloadCenter, privately: Bool) -> String {
        privately ? center.vaultFolder?.name ?? "Downloads" : center.settings.publicFolder.isEmpty ? "Downloads" : (center.settings.publicFolder as NSString).lastPathComponent
    }
}

/// Another name, another folder.
private struct SaveAsSheet: View {
    let question: SaveQuestion
    let center: DownloadCenter
    let privately: Bool
    let done: (SaveQuestion.Answer?) -> Void
    @EnvironmentObject private var app: AppModel
    @State private var name = ""
    @State private var destination: DownloadDestination?
    @State private var folder: String?
    @State private var choosing = false

    var body: some View {
        PanelSheet("Save As", size: .large, close: .cancel, closeID: "saveAs.cancel",
                   confirm: PanelAction("Save", enabled: !trimmed.isEmpty, id: "saveAs.save") { done(.init(name: chosen, destination: destination)) }, onClose: { done(nil) }) {
            CardForm {
                Section("Name") { TextField("Name", text: $name).autocorrectionDisabled().accessibilityIdentifier("saveAs.name") }
                Section("Save To") {
                    Button { choosing = true } label: {
                        RowLabel(folder ?? SaveQuestionPrompt.folder(center, privately: privately), symbol: privately ? "lock.shield" : "folder", tint: Design.Topic.storage.color, value: "Change").contentShape(Rectangle())
                    }
                    .foregroundStyle(.primary).accessibilityIdentifier("saveAs.folder")
                }
                Section {
                    if let size = question.size { LabeledContent("Size", value: Format.bytes(size)) }
                    if let host = question.host { LabeledContent("From", value: host) }
                }
            }
        }
        .onAppear { name = question.name }
        .sheet(isPresented: $choosing) {
            DestinationPicker(request: DestinationRequest(items: [], mode: .choose) { target in
                switch target {
                case .publicFolder(let path): destination = .publicFolder(path); folder = path.isEmpty ? "My Files" : (path as NSString).lastPathComponent
                case .vaultFolder(let id): destination = .vaultFolder(id); Task { folder = await center.vaultFolderName(id) }
                }
            }, model: app)
        }
    }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// Nil while it is as it was. An ending that was taken away comes back: without it the file opens nowhere.
    private var chosen: String? {
        guard trimmed != question.name else { return nil }
        let ending = (question.name as NSString).pathExtension
        return ending.isEmpty || !(trimmed as NSString).pathExtension.isEmpty ? trimmed : trimmed + "." + ending
    }
}
