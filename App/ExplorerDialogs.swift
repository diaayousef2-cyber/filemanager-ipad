import SwiftUI
import FileManagerCore

/// Prompts, confirmations and sheets driven by `AppModel.prompt`, `.confirmation` and `.sheet`.
struct ExplorerDialogs: ViewModifier {
    @EnvironmentObject private var model: AppModel
    @State private var destinationAction: (@MainActor () -> Void)?
    func body(content: Content) -> some View {
        content
            .alert(Text(model.prompt?.title ?? ""), isPresented: promptShown, presenting: model.prompt) { prompt in
                TextField(prompt.placeholder, text: $model.promptText)
                    .autocorrectionDisabled()
                Button("Cancel", role: .cancel) {}
                Button(prompt.confirmTitle) { model.submitPrompt(prompt) }
            } message: { prompt in
                Text(prompt.message)
            }
            .alert(Text(model.confirmation?.title ?? ""), isPresented: confirmationShown, presenting: model.confirmation) { confirmation in
                ConfirmationButtons(model: model, confirmation: confirmation)
                Button("Cancel", role: .cancel) {}
            } message: { confirmation in
                Text(confirmation.message)
            }
            .sheet(item: $model.sheet, onDismiss: {
                let action = destinationAction; destinationAction = nil; action?()
            }) { sheet in
                switch sheet {
                case .info(let items): ItemInfoView(items: items)
                case .share(let urls, _): ShareView(items: urls) { model.finishShare(presentation: sheet.id) }
                case .shareEncrypted(let url, _): ShareView(items: [url]) { model.finishShare(presentation: sheet.id) }
                case .destination(let request): DestinationPicker(request: request, model: model) { destinationAction = $0 }
                case .batchRename(let items): BatchRenameSheet(items: items)
                case .clipStudio(let items): ClipEditorView(model: model, clips: items).environmentObject(model)
                }
            }
            .modifier(ConflictAlert(model: model))
            .modifier(OperationsPresenter(center: model.operations))
    }
    private var promptShown: Binding<Bool> { Binding(get: { model.prompt != nil }, set: { if !$0 { model.prompt = nil } }) }
    private var confirmationShown: Binding<Bool> { Binding(get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }) }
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

// MARK: Feedback

/// Toasts (with Undo where possible) and the newest running operation, above the content.
struct FeedbackOverlay: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        VStack(spacing: 10) {
            OperationCapsule(center: model.operations)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            if let toast = model.toast {
                ToastCapsule(toast: toast) { model.toast = nil }
                    .id(toast.id)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, model.selecting ? 72 : 20)
        .animation(reduceMotion ? Design.Motion.fade : Design.Motion.move, value: model.toast?.id)
        .sensoryFeedback(trigger: model.toast?.id) { _, new in new == nil ? nil : .success }
        .onChange(of: model.toast?.id) { _, _ in
            if let text = model.toast?.text { UIAccessibility.post(notification: .announcement, argument: text) }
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

private struct ToastCapsule: View {
    let toast: Toast
    let dismiss: () -> Void
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: toast.symbol).font(.body.weight(.semibold)).foregroundStyle(Design.accent).accessibilityHidden(true)
            Text(toast.text).font(.subheadline.weight(.medium)).lineLimit(2).multilineTextAlignment(.leading)
            if let title = toast.actionTitle, let action = toast.action {
                Button(title) { dismiss(); action() }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .accessibilityIdentifier("toast.action")
            }
        }
        .padding(.leading, 18).padding(.trailing, toast.actionTitle == nil ? 18 : 10).padding(.vertical, 12)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.12), radius: 14, y: 4)
        .gesture(DragGesture(minimumDistance: 10).onEnded { value in if value.translation.height > 16 { dismiss() } })
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Dismiss", dismiss)
    }
}
