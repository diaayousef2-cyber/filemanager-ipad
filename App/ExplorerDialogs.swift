import SwiftUI
import FileManagerCore

/// Prompts, confirmations and sheets driven by `AppModel.prompt`, `.confirmation`, `.question`, `.textQuestion`
/// and `.sheet`.
struct ExplorerDialogs: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @State private var destinationAction: (@MainActor () -> Void)?
    func body(content: Content) -> some View {
        @Bindable var model = model
        let scope = ExplorerPresentationScope.current(model)
        return content
            .alert(Text(model.prompt?.title ?? ""), isPresented: .present($model.prompt), presenting: model.prompt) { prompt in
                TextField(prompt.placeholder, text: $model.promptText).autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button(prompt.confirmTitle) { if scope.permitsInteraction(in: model) { model.submitPrompt(prompt) } }
            } message: { prompt in
                Text(prompt.message)
            }
            .alert(Text(model.confirmation?.title ?? ""), isPresented: .present($model.confirmation), presenting: model.confirmation) { confirmation in
                ConfirmationButtons(model: model, confirmation: confirmation, scope: scope)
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
                case .share(let urls, _): ShareView(items: urls) { model.finishShare(presentation: sheet.id) }.givesCornersWay()
                case .folderCoverFrom(let source): FolderCoverDestination(source: source)
                case .destination(let request):
                    DestinationPicker(request: request, model: model) { action in
                        destinationAction = { if scope.permitsInteraction(in: model) { action() } }
                    }
                case .batchRename(let items): BatchRenameSheet(items: items)
                case .folderColor(let folders): FolderColorPanel(folders: folders)
                case .clipStudio(let items): ClipEditorView(model: model, clips: items).environmentObject(model)
                }
            }
            .modifier(ConflictAlert(model: model))
            .modifier(OperationsPresenter(model: model))
    }
}

private struct TextQuestionAlert: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @State private var text = ""
    func body(content: Content) -> some View {
        @Bindable var model = model
        let scope = ExplorerPresentationScope.current(model)
        return content
            .onChange(of: model.textQuestion?.id) { _, _ in if let question = model.textQuestion { text = question.initial } }
            .alert(Text(model.textQuestion?.title ?? ""), isPresented: .present($model.textQuestion), presenting: model.textQuestion) { question in
                TextField(question.placeholder, text: $text).autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button(question.action) { if scope.permitsInteraction(in: model) { question.run(text) } }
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
    let scope: ExplorerPresentationScope
    var body: some View {
        switch confirmation {
        case .trash(let items): Button("Move to Recently Deleted", role: .destructive) { if scope.permitsInteraction(in: model) { model.moveToTrash(items) } }
        case .deletePermanently(let items): Button("Delete Permanently", role: .destructive) { if scope.permitsInteraction(in: model) { model.deletePermanently(items) } }
        case .emptyTrash: Button("Empty Recently Deleted", role: .destructive) { if scope.permitsInteraction(in: model) { model.emptyTrash() } }
        case .exportDecrypted(let items): Button("Export Decrypted Copy") { if scope.permitsInteraction(in: model) { model.exportDecrypted(items) } }
        case .shareDecrypted(let items, let strip): Button("Share Decrypted Copy") { if scope.permitsInteraction(in: model) { model.prepareShare(items, stripMetadata: strip) } }
        case .saveToPhotos(let items): Button("Save to Photos") { if scope.permitsInteraction(in: model) { model.saveToPhotos(items, confirmed: true) } }
        case .exportToFiles(let items): Button("Export") { if scope.permitsInteraction(in: model) { model.exportToFiles(items, confirmed: true) } }
        }
    }
}

/// The operations sheet, shown from the capsule, a toast's Review button or ⌘K.
struct OperationsPresenter: ViewModifier {
    @Bindable var model: AppModel
    func body(content: Content) -> some View {
        content.sheet(isPresented: $model.operationsShown) { OperationCenterView(center: model.operations) }
    }
}
