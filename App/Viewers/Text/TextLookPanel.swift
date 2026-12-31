import SwiftUI

/// Opens how texts look, over the text, which changes along.
struct TextLookButton: View {
    var desk: TextDesk?
    @State private var shown = false
    /// It was being typed in: the keyboard comes back afterwards.
    @State private var typing = false
    var body: some View {
        IconButton("Text Appearance", symbol: "textformat.size", action: show).accessibilityIdentifier("text.look")
            .popover(isPresented: $shown) { TextLookPanel() }
            .onChange(of: shown) { _, now in if !now, typing { typing = false; desk?.showKeyboard() } }
    }
    /// Over a keyboard only the first two rows had room, and hid the text they change.
    private func show() {
        guard let desk, desk.typing else { shown = true; return }
        typing = true
        desk.hideKeyboard()
        // It opens where the bar comes to rest.
        Task { try? await Task.sleep(for: .milliseconds(320)); shown = true }
    }
}

private struct TextLookPanel: View {
    @Bindable private var store = TextLookStore.shared
    var body: some View {
        PanelSheet("Text Appearance", size: .popover) {
            CardForm {
                Section { size; fonts }
                Section {
                    swatches("Page", TextLook.Page.allCases, $store.look.page, title: \.title) { page in Color(uiColor: page.color ?? Design.uiCanvas) }
                    swatches("Text Color", TextLook.Ink.allCases, $store.look.ink, title: \.title) { ink in Color(uiColor: ink.color) }
                }
                Section {
                    ValueSlider("Line Spacing", value: $store.look.spacing, in: 0...1.5, step: 0.05, usual: TextLook().spacing, id: "text.spacing") { "+" + $0.formatted(.percent.precision(.fractionLength(0))) }
                    Picker(selection: $store.look.direction) { ForEach(TextLook.Direction.allCases, id: \.self) { Text($0.title) } } label: { RowLabel("Direction", symbol: "arrow.left.arrow.right") }
                    Picker(selection: $store.look.alignment) { ForEach(TextLook.Alignment.allCases, id: \.self) { Label($0.title, systemImage: $0.symbol) } } label: { RowLabel("Alignment", symbol: "text.alignleft") }
                } footer: { Text("Automatic lets every paragraph follow its own language.") }
                Section {
                    SettingToggle("Wrap Lines", symbol: "arrow.turn.down.left", isOn: $store.look.wraps)
                    SettingToggle("Line Numbers", symbol: "list.number", isOn: $store.look.numbers)
                }
                Section {
                    SettingToggle("Check Spelling", detail: "And correct while typing", symbol: "textformat.abc.dottedunderline", isOn: $store.look.corrects)
                    SettingToggle("Smart Quotes and Dashes", detail: "Best off for code", symbol: "quote.opening", isOn: $store.look.smart)
                }
                if store.look != TextLook() {
                    Button("Reset Appearance", systemImage: "arrow.counterclockwise") { Design.Motion.run { store.look = TextLook() } }.accessibilityIdentifier("text.reset")
                }
            }
        }
    }
    private var size: some View {
        HStack(spacing: Design.Space.s) {
            Text("Text Size")
            Spacer(minLength: Design.Space.s)
            IconButton("Smaller", symbol: "textformat.size.smaller") { store.look.step(false) }.disabled(store.look.size <= TextLook.sizes.lowerBound).accessibilityIdentifier("text.smaller")
            RollingText("\(Int(store.look.size)) pt", value: store.look.size).font(.body.weight(.semibold)).frame(minWidth: 52)
            IconButton("Larger", symbol: "textformat.size.larger") { store.look.step(true) }.disabled(store.look.size >= TextLook.sizes.upperBound).accessibilityIdentifier("text.larger")
        }
        .buttonRepeatBehavior(.enabled)
    }
    private var fonts: some View {
        ScrollViewReader { reader in
            ScrollView(.horizontal) {
                HStack(spacing: Design.Space.s) {
                    ForEach(TextFont.general) { tile($0, sample: "Aa") }
                    ForEach(TextFont.forArabic) { tile($0, sample: "أبجد") }
                }
                .padding(.vertical, Design.Space.xs)
            }
            .scrollIndicators(.hidden).onAppear { reader.scrollTo(store.look.font.id, anchor: .center) }
        }
    }
    private func tile(_ font: TextFont, sample: String) -> some View {
        let chosen = store.look.font == font
        return Button { Haptics.select(); store.look.font = font } label: {
            VStack(spacing: Design.Space.xs) {
                Text(sample).font(Font(font.font(24))).lineLimit(1).frame(height: 44)
                Text(font.title).font(.caption2).foregroundStyle(chosen ? Design.accent : Design.detailInk).lineLimit(1)
            }
            .frame(width: 92).padding(.vertical, Design.Space.s)
            .cardSurface(radius: Design.Radius.control, tint: chosen ? Design.accent : nil)
            .overlay { RoundedRectangle.rounded(Design.Radius.control).strokeBorder(Design.accent, lineWidth: chosen ? 2 : 0) }
        }
        .buttonStyle(.pressCard).id(font.id).accessibilityLabel(font.title).accessibilityAddTraits(chosen ? .isSelected : [])
    }
    private func swatches<Value: Hashable>(_ name: String, _ values: [Value], _ choice: Binding<Value>, title: KeyPath<Value, String>, color: @escaping (Value) -> Color) -> some View {
        VStack(alignment: .leading, spacing: Design.Space.xs) {
            HStack { Text(name); Spacer(); Text(choice.wrappedValue[keyPath: title]).foregroundStyle(Design.detailInk) }.accessibilityHidden(true)
            ScrollView(.horizontal) {
                HStack(spacing: 0) {
                    ForEach(values, id: \.self) { value in
                        let chosen = choice.wrappedValue == value
                        Button { Haptics.select(); choice.wrappedValue = value } label: {
                            Circle().fill(color(value)).overlay { Circle().strokeBorder(Design.border, lineWidth: 1) }.frame(width: 30, height: 30)
                                .padding(4).overlay { Circle().strokeBorder(Design.accent, lineWidth: chosen ? 2.5 : 0) }
                                .frame(width: Design.Size.touch, height: Design.Size.touch)
                        }
                        .buttonStyle(.press).accessibilityLabel(name + ", " + value[keyPath: title]).accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                }
            }
            .scrollIndicators(.hidden).scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .motion(Design.Motion.quick, value: choice.wrappedValue)
    }
}
