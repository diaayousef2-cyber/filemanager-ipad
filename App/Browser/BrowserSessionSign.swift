import SwiftUI
import UIKit
import FileManagerCore

extension BrowserModel {
    /// The sign of every session but Incognito, by its identifier.
    var sessionMarks: [UUID: BrowserSessionMark] {
        let saved = sessions.filter { $0.incognito != true }
        return Dictionary(zip(saved.map(\.id), BrowserSessionMark.marks(saved.map { ($0.name, $0.icon) })), uniquingKeysWith: { first, _ in first })
    }
    func mark(of session: BrowserSession) -> BrowserSessionMark { session.incognito == true ? .symbol("eye.slash.fill") : sessionMarks[session.id] ?? .symbol("person.fill") }
    var sessionMark: BrowserSessionMark { mark(of: sessions[sessionIndex]) }

    /// The same in every window.
    func setSessionIcon(_ id: UUID, _ icon: String?) {
        for browser in family {
            if let index = browser.sessions.firstIndex(where: { $0.id == id && $0.incognito != true }), browser.sessions[index].icon != icon { browser.sessions[index].icon = icon }
        }
        save()
    }
}

/// A session's sign: its letter (with a small number where another has the same), a symbol or an emoji.
struct SessionSign: View {
    let mark: BrowserSessionMark
    var size: CGFloat = 18
    var tint = Color.primary
    var body: some View {
        ZStack {
            switch mark {
            case .letter(let letter, let number):
                Text(letter).font(.system(size: size, weight: .bold, design: .rounded)).foregroundStyle(tint)
                    .overlay(alignment: .bottomTrailing) {
                        if let number {
                            Text(number, format: .number.grouping(.never)).font(.system(size: size * 0.55, weight: .bold, design: .rounded)).foregroundStyle(tint)
                                .fixedSize().offset(x: size * 0.42, y: size * 0.16)
                        }
                    }
                    .offset(x: number == nil ? 0 : -size * 0.14)
            case .symbol(let name): Image(systemName: name).font(.system(size: size * 0.94, weight: .semibold)).foregroundStyle(tint)
            case .emoji(let text): Text(text).font(.system(size: size * 1.1))
            }
        }
        .fixedSize()
        .id(mark.stored ?? "\(mark)").transition(.opacity)
        .motion(Design.Motion.quick, value: mark)
        .accessibilityHidden(true)
    }

    /// For menus, which take pictures only.
    @MainActor static func picture(_ mark: BrowserSessionMark) -> UIImage? {
        if case .symbol(let name) = mark { return UIImage(systemName: name) }
        let renderer = ImageRenderer(content: SessionSign(mark: mark, size: 18, tint: .black).frame(width: 30, height: 26))
        renderer.scale = UITraitCollection.current.displayScale > 0 ? UITraitCollection.current.displayScale : 2
        if case .emoji = mark { return renderer.uiImage?.withRenderingMode(.alwaysOriginal) }
        return renderer.uiImage?.withRenderingMode(.alwaysTemplate)
    }
}

/// The sign on the tile that rows begin with.
struct SessionTile: View {
    let mark: BrowserSessionMark
    let filled: Bool
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 38
    var body: some View {
        let tint = Design.Topic.calm.color
        SessionSign(mark: mark, size: side * 0.48, tint: filled ? .white : tint)
            .frame(width: side, height: side)
            .background { RoundedRectangle(cornerRadius: side * 0.3, style: .continuous).fill(filled ? tint : tint.opacity(0.16)) }
            .accessibilityHidden(true)
    }
}

/// Letter, symbol or emoji for a session.
struct SessionIconPicker: View {
    /// The mark while nothing is chosen.
    let standard: BrowserSessionMark
    @Binding var icon: String?
    @State private var kind = Kind.letter
    @State private var typed = ""
    private enum Kind: String, CaseIterable { case letter = "Letter", symbol = "Icon", emoji = "Emoji" }

    static let symbols = ["person.crop.circle.fill", "person.fill", "person.2.fill", "house.fill", "briefcase.fill", "graduationcap.fill", "book.fill", "books.vertical.fill", "newspaper.fill",
                          "cart.fill", "bag.fill", "creditcard.fill", "banknote.fill", "chart.line.uptrend.xyaxis", "building.columns.fill", "hammer.fill", "wrench.and.screwdriver.fill",
                          "laptopcomputer", "desktopcomputer", "iphone", "terminal.fill", "globe", "network", "cloud.fill", "envelope.fill",
                          "bubble.left.fill", "phone.fill", "camera.fill", "photo.fill", "film.fill", "play.rectangle.fill", "music.note", "headphones",
                          "gamecontroller.fill", "sportscourt.fill", "figure.run", "bicycle", "car.fill", "airplane", "tram.fill", "map.fill",
                          "fork.knife", "cup.and.saucer.fill", "heart.fill", "star.fill", "bolt.fill", "flame.fill", "leaf.fill", "pawprint.fill",
                          "sun.max.fill", "moon.fill", "sparkles", "paintbrush.fill", "gift.fill", "cross.case.fill", "stethoscope", "atom",
                          "flag.fill", "tag.fill", "key.fill", "shield.fill"]
    static let emojis = ["😀", "😎", "🤓", "🥳", "🤖", "👻", "👨‍💻", "👩‍💻", "👨‍👩‍👧", "🧕", "🕌", "🌙", "🏠", "🏢", "🏫", "🏥",
                         "💼", "📚", "🎓", "📝", "📰", "📈", "💰", "💳", "🛒", "🛍️", "🎁", "📦", "💻", "📱", "🎮", "🎧",
                         "🎬", "🎵", "📷", "🎨", "⚽️", "🏀", "🏋️", "🚴", "🚗", "✈️", "🗺️", "🏖️", "🍽️", "☕️", "🍕", "🍎",
                         "🐱", "🐶", "🦊", "🐼", "🌸", "🌳", "☀️", "⭐️", "🔥", "⚡️", "❤️", "💙", "💚", "🚀", "🔒", "🧪"]

    var body: some View {
        VStack(alignment: .leading, spacing: Design.Space.m) {
            Picker("Session Sign", selection: Binding(get: { kind }, set: choose)) { ForEach(Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("session.icon.kind")
            switch kind {
            case .letter:
                Text("The first letter of the name. Sessions that begin alike get a small number.").font(.footnote).foregroundStyle(.secondary)
            case .symbol: grid(Self.symbols.map { .symbol($0) })
            case .emoji:
                HStack(spacing: Design.Space.s) {
                    Image(systemName: "face.smiling").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Or type any emoji", text: $typed).autocorrectionDisabled().accessibilityIdentifier("session.icon.emoji")
                        .onChange(of: typed) { _, text in
                            guard !text.isEmpty else { return }
                            if let found = BrowserSessionMark.emoji(in: text) { icon = BrowserSessionMark.emoji(found).stored; if typed != found { typed = found } }
                            else { typed = "" }
                        }
                }
                .frame(minHeight: Design.Size.touch)
                grid(Self.emojis.map { .emoji($0) })
            }
        }
        .onAppear { kind = Self.kind(icon == nil ? standard : BrowserSessionMark.chosen(icon)) }
        .motion(Design.Motion.quick, value: kind)
    }
    private static func kind(_ mark: BrowserSessionMark?) -> Kind {
        switch mark {
        case .symbol: .symbol
        case .emoji: .emoji
        default: .letter
        }
    }
    private func choose(_ kind: Kind) {
        self.kind = kind
        // Another kind is only looked at until something of it is tapped; the letter needs no choice.
        if kind == .letter { icon = BrowserSessionMark.letterChosen }
    }
    private func grid(_ marks: [BrowserSessionMark]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: Design.Size.touch), spacing: Design.Space.xs)], spacing: Design.Space.xs) {
            ForEach(marks, id: \.stored) { mark in
                let chosen = mark.stored == (icon ?? standard.stored)
                Button { Haptics.select(); typed = ""; icon = mark.stored } label: {
                    SessionSign(mark: mark, size: 20, tint: chosen ? Design.onAccent : .primary)
                        .frame(maxWidth: .infinity, minHeight: Design.Size.touch)
                        .background(chosen ? Design.accent : Design.fill, in: .rounded(Design.Radius.control))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.press).hoverEffect(.highlight)
                .accessibilityLabel(Self.name(mark)).accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
    }
    private static func name(_ mark: BrowserSessionMark) -> String {
        switch mark {
        case .symbol(let name): name.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " ")
        case .emoji(let text): text
        case .letter(let letter, _): letter
        }
    }
}
