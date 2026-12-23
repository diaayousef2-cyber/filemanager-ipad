import SwiftUI
import FileManagerCore

/// Prompts, confirmations and sheets driven by `AppModel.prompt`, `.confirmation`, `.question`, `.textQuestion`
/// and `.sheet`.
struct ExplorerDialogs: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @State private var destinationAction: (@MainActor () -> Void)?
    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .alert(Text(model.prompt?.title ?? ""), isPresented: .present($model.prompt), presenting: model.prompt) { prompt in
                TextField(prompt.placeholder, text: $model.promptText).autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button(prompt.confirmTitle) { model.submitPrompt(prompt) }
            } message: { prompt in
                Text(prompt.message)
            }
            .alert(Text(model.confirmation?.title ?? ""), isPresented: .present($model.confirmation), presenting: model.confirmation) { confirmation in
                ConfirmationButtons(model: model, confirmation: confirmation)
                Button("Cancel", role: .cancel) {}
            } message: { confirmation in
                Text(confirmation.message)
            }
            .confirmation($model.question)
            .modifier(TextQuestionAlert())
            .sheet(item: $model.sheet, onDismiss: {
                let action = destinationAction; destinationAction = nil; action?()
            }) { sheet in
                switch sheet {
                case .info(let items): ItemInfoView(items: items)
                case .share(let urls, _): ShareView(items: urls) { model.finishShare(presentation: sheet.id) }
                case .folderCoverFrom(let source): FolderCoverDestination(source: source)
                case .destination(let request): DestinationPicker(request: request, model: model) { destinationAction = $0 }
                case .batchRename(let items): BatchRenameSheet(items: items)
                case .clipStudio(let items): ClipEditorView(model: model, clips: items).environmentObject(model)
                }
            }
            .modifier(ConflictAlert(model: model))
            .modifier(OperationsPresenter(center: model.operations))
    }
}

private struct TextQuestionAlert: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @State private var text = ""
    func body(content: Content) -> some View {
        @Bindable var model = model
        content
            .onChange(of: model.textQuestion?.id) { _, _ in if let question = model.textQuestion { text = question.initial } }
            .alert(Text(model.textQuestion?.title ?? ""), isPresented: .present($model.textQuestion), presenting: model.textQuestion) { question in
                TextField(question.placeholder, text: $text).autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button(question.action) { question.run(text) }
            } message: { question in
                Text(question.message)
            }
    }
}

extension AppModel {
    /// Old UIKit activity completions can arrive after a new sheet has opened,
    /// including a second share of the same file. Never dismiss its replacement.
    func finishShare(presentation: String) {
        guard sheet?.id == presentation else { return }
        sheet = nil
    }
}

private struct ConfirmationButtons: View {
    let model: AppModel
    let confirmation: ExplorerConfirmation
    var body: some View {
        switch confirmation {
        case .trash(let items): Button("Move to Recently Deleted", role: .destructive) { model.moveToTrash(items) }
        case .deletePermanently(let items): Button("Delete Permanently", role: .destructive) { model.deletePermanently(items) }
        case .emptyTrash: Button("Empty Recently Deleted", role: .destructive) { model.emptyTrash() }
        case .exportDecrypted(let items): Button("Export Decrypted Copy") { model.exportDecrypted(items) }
        case .shareDecrypted(let items, let strip): Button("Share Decrypted Copy") { model.prepareShare(items, stripMetadata: strip) }
        case .saveToPhotos(let items): Button("Save to Photos") { model.saveToPhotos(items, confirmed: true) }
        case .exportToFiles(let items): Button("Export") { model.exportToFiles(items, confirmed: true) }
        }
    }
}

/// The operations sheet, shown from the capsule, a toast's Review button or ⌘K.
struct OperationsPresenter: ViewModifier {
    @ObservedObject var center: OperationCenter
    func body(content: Content) -> some View {
        content.sheet(isPresented: $center.shown) { OperationCenterView(center: center) }
    }
}

/// Toasts and running operations over a cover, which hides the window's own.
struct FeedbackOverlay: View {
    @EnvironmentObject private var model: AppModel
    var body: some View { ToastHost(model.toasts) { OperationCapsule(center: model.operations) } }
}
