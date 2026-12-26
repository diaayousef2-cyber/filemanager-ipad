import SwiftUI
import FileManagerCore

/// A new address for a download whose link ran out; the bytes stay.
struct NewLinkSheet: View {
    let id: UUID
    let center: DownloadCenter
    @State private var text = ""
    @State private var mirror = false
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool

    var body: some View {
        let url = LinkBatch.url(text)
        PanelSheet("New Link", size: .small, close: .cancel, confirm: PanelAction(mirror ? "Add" : "Continue", enabled: url != nil, id: "download.newLink.confirm") {
            guard let url else { return }
            if mirror { center.addMirror(url, to: id) } else { center.relink(id, to: url) }
            dismiss()
        }) {
            CardForm {
                Section {
                    TextField("https://…", text: $text, axis: .vertical).lineLimit(1...4).focused($typing)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled().accessibilityIdentifier("download.newLink")
                    PasteButton(payloadType: String.self) { texts in
                        let first = texts.first ?? ""
                        Task { @MainActor in text = LinkBatch.links(in: first).links.first?.absoluteString ?? first }
                    }.buttonBorderShape(.capsule).tint(Design.accent).fixedSize()
                    if center.records[id]?.kind == .file { Toggle("Keep the Present Link and Use This One When It Fails", isOn: $mirror) }
                } footer: {
                    Text("What is already there is compared with the new place first. If it is another file, nothing is overwritten.")
                }
            }
        }
        .onAppear { typing = true }
    }
}

/// A name and password for a server that asks for them.
struct DownloadLoginSheet: View {
    let id: UUID
    let center: DownloadCenter
    @State private var user = ""
    @State private var password = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        PanelSheet("Sign In", size: .small, close: .cancel, confirm: PanelAction("Sign In", enabled: !user.isEmpty, id: "download.login.confirm") {
            center.signIn(DownloadLogin(user: user, password: password), for: id)
            dismiss()
        }) {
            CardForm {
                Section {
                    TextField("User name", text: $user).textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("Password", text: $password).textContentType(.password)
                } header: { Text(center.records[id]?.source.host ?? "Server") } footer: {
                    Text("Used for this download only, sent to this server only, and forgotten when it is done.")
                }
            }
        }
    }
}

struct RenameDownloadSheet: View {
    let id: UUID
    let center: DownloadCenter
    @State private var name = ""
    @State private var original = ""
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        PanelSheet("Rename", size: .small, close: .cancel, unsaved: name != original, confirm: PanelAction("Rename", enabled: !trimmed.isEmpty && trimmed != original, id: "download.rename.confirm") {
            center.rename(id, to: trimmed)
            dismiss()
        }) {
            CardForm { Section { TextField("Name", text: $name).textInputAutocapitalization(.never).autocorrectionDisabled() } footer: { Text("The finished file gets this name.") } }
        }
        .onAppear { original = center.entry(id)?.name ?? ""; name = original }
    }
}

/// A time for downloads to begin.
struct StartLaterSheet: View {
    let ids: [UUID]
    let center: DownloadCenter
    var done: () -> Void = {}
    @State private var date = Date().addingTimeInterval(3_600)
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        PanelSheet("Start Later", size: .small, close: .cancel, confirm: PanelAction("Set", id: "download.startLater.confirm") {
            for id in ids { center.schedule(id, at: date) }
            done(); dismiss()
        }) {
            CardForm {
                Section { DatePicker("Start", selection: $date, in: Date()..., displayedComponents: [.date, .hourAndMinute]).datePickerStyle(.graphical) } footer: {
                    Text("The app has to be open then, or still at work in the background. Otherwise it starts when you open it.")
                }
                if ids.contains(where: { center.records[$0]?.startAt != nil }) {
                    Section { Button("Go by the Queue Again") { for id in ids { center.schedule(id, at: nil) }; done(); dismiss() } }
                }
            }
        }
    }
}

/// What was downloaded, by day and by kind. Public downloads only.
struct DownloadStatisticsView: View {
    let center: DownloadCenter
    @State private var asked: Confirmation?
    var body: some View {
        let numbers = center.statistics, days = recent(numbers), week = days.suffix(7).reduce(Int64(0)) { DownloadStatistics.addCount($0, $1.bytes) }
        PanelSheet("Statistics", size: .standard, close: .close) {
            CardList {
                Section {
                    TileGrid {
                        StatTile("Today", text: Format.bytes(numbers.bytes(on: Date())), value: Double(numbers.bytes(on: Date())), symbol: "sun.max")
                        StatTile("Last 7 Days", text: Format.bytes(week), value: Double(week), symbol: "calendar")
                        StatTile("In All", text: Format.bytes(numbers.bytes), value: Double(numbers.bytes), symbol: "tray.full")
                        StatTile("Files", count: numbers.files, symbol: "doc.on.doc")
                    }
                }
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                Section("Last 30 Days") { DayBars(days: days).frame(height: 120).padding(.vertical, Design.Space.s) }
                if !numbers.kinds.isEmpty {
                    Section("By Kind") {
                        ForEach(DownloadCategory.allCases.filter { numbers.kinds[$0.rawValue] ?? 0 > 0 }.sorted { numbers.kinds[$0.rawValue]! > numbers.kinds[$1.rawValue]! }) { kind in
                            RowLabel(kind.title, symbol: kind.symbol, tint: DownloadIcon.color(kind), filled: false, value: Format.bytes(numbers.kinds[kind.rawValue] ?? 0))
                        }
                    }
                }
                Section {
                    Button("Start Counting Anew", systemImage: "arrow.counterclockwise", role: .destructive) {
                        asked = Confirmation("Start counting anew?", message: "Only these numbers are deleted, no files.", action: "Start Anew", run: center.resetStatistics)
                    }.disabled(numbers.files == 0)
                } footer: { Text("Since " + numbers.since.formatted(date: .long, time: .omitted) + ".") }
            }
            .listStyle(.insetGrouped)
        }
        .confirmation($asked)
    }
    private func recent(_ numbers: DownloadStatistics) -> [DayBars.Day] {
        let calendar = Calendar.current, today = calendar.startOfDay(for: Date())
        return (0..<30).reversed().compactMap { back in calendar.date(byAdding: .day, value: -back, to: today).map { DayBars.Day(date: $0, bytes: numbers.bytes(on: $0)) } }
    }
}

private struct DayBars: View {
    struct Day: Identifiable { let date: Date, bytes: Int64; var id: Date { date } }
    let days: [Day]
    var body: some View {
        let top = Double(max(1, days.map(\.bytes).max() ?? 1))
        VStack(spacing: Design.Space.xs) {
            GeometryReader { bounds in
                HStack(alignment: .bottom, spacing: 3) {
                    ForEach(days) { day in
                        Capsule().fill(day.bytes > 0 ? Design.accent : Design.fill)
                            .frame(maxWidth: .infinity).frame(height: max(4, bounds.size.height * Double(day.bytes) / top))
                    }
                }
                .frame(maxHeight: .infinity, alignment: .bottom)
            }
            HStack {
                Text(days.first?.date ?? Date(), format: .dateTime.day().month())
                Spacer()
                Text("Today")
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Downloads by day")
        .accessibilityValue("Most on one day: " + Format.bytes(days.map(\.bytes).max() ?? 0))
    }
}
