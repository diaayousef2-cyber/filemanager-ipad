import SwiftUI

/// A question before something that cannot be undone. Everything that can be undone just happens, with
/// Undo in its toast.
struct Confirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String?
    /// The verb, never "OK": "Delete 3 Items".
    let action: String
    let destructive: Bool
    let run: () -> Void
    /// A second answer, when both are sensible: "Keep File".
    var other: (title: String, run: () -> Void)?
    /// For what must not simply be forgotten.
    var cancelled: (() -> Void)?

    init(_ title: String, message: String? = nil, action: String, destructive: Bool = true, run: @escaping () -> Void) {
        self.title = title; self.message = message; self.action = action; self.destructive = destructive; self.run = run
    }
}

extension View {
    /// Asks `item`'s question in the middle of the window, with Cancel.
    func confirmation(_ item: Binding<Confirmation?>) -> some View {
        alert(Text(item.wrappedValue?.title ?? ""), isPresented: .present(item), presenting: item.wrappedValue) { question in
            Button(question.action, role: question.destructive ? .destructive : nil, action: question.run)
            if let other = question.other { Button(other.title, action: other.run) }
            Button("Cancel", role: .cancel) { question.cancelled?() }
        } message: { question in
            if let message = question.message { Text(message) }
        }
    }
    /// Says one thing that needs reading, with OK. For something that merely happened use a toast.
    func message(_ title: String, _ text: Binding<String?>) -> some View {
        alert(Text(title), isPresented: .present(text)) { Button("OK", role: .cancel) { text.wrappedValue = nil } } message: { Text(text.wrappedValue ?? "") }
    }
}

extension Binding where Value == Bool {
    /// True while `item` holds something; setting false clears it.
    static func present<Item>(_ item: Binding<Item?>) -> Binding<Bool> {
        Binding(get: { item.wrappedValue != nil }, set: { if !$0 { item.wrappedValue = nil } })
    }
}
