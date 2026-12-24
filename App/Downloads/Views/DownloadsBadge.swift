import SwiftUI
import FileManagerCore

/// The downloads button of a bar: an arrow, with a ring that fills while something downloads, the number of
/// downloads under way, and a mark when one needs the person. Reads only the summary of the open library.
struct DownloadsButton: View {
    let center: DownloadCenter
    var action: () -> Void
    @Environment(\.privateRealm) private var privately

    var body: some View {
        let summary = center.summary(privately: privately)
        Button(action: action) {
            DownloadsMark(summary: summary)
                .frame(width: Design.Size.touch, height: Design.Size.touch)
                .contentShape(.hoverEffect, Circle()).hoverEffect(.highlight)
        }
        .buttonStyle(.press)
        .help("Downloads")
        .accessibilityLabel("Downloads").accessibilityValue(Self.spoken(summary))
        .accessibilityShowsLargeContentViewer { Label("Downloads", systemImage: "arrow.down.circle") }
        .accessibilityIdentifier("browser.downloads")
    }
    static func spoken(_ summary: DownloadSummary) -> String {
        var parts: [String] = []
        if summary.count > 0 { parts.append("\(summary.count) in progress") }
        if let share = summary.fraction { parts.append(Format.percent(share)) }
        if summary.problems > 0 { parts.append("\(summary.problems) need attention") }
        return parts.joined(separator: ", ")
    }
}

/// The same for places that have no downloads button of their own: it is there only while something is under way
/// or needs the person, and takes no room otherwise.
struct DownloadsBadge: View {
    let center: DownloadCenter
    var action: () -> Void
    @Environment(\.privateRealm) private var privately
    var body: some View {
        if center.badged(privately: privately) {
            DownloadsButton(center: center, action: action).accessibilityIdentifier("downloads.badge").arrives(scale: 0.6)
        }
    }
}

/// The badge with the downloads behind it, for screens outside the browser. Put it in a bar only while
/// `center.badged`; it stays until its panel is closed.
struct DownloadsPanelButton: View {
    @EnvironmentObject private var app: AppModel
    @State private var shown = false
    var body: some View {
        DownloadsButton(center: app.downloads) { shown = true }
            .accessibilityIdentifier("downloads.badge")
            .popover(isPresented: $shown) {
                DownloadsView(center: app.downloads, browser: app.activeBrowser)
                    .frame(minWidth: 380, idealWidth: 440, minHeight: 480, idealHeight: 640)
                    .modifier(DownloadChoiceSheets(browser: app.activeBrowser, center: app.downloads))
                    .environmentObject(app)
            }
    }
}

/// The quality picker and Advanced Detection, opened by links added in the list. Any screen that shows
/// `DownloadsView` outside the browser needs it.
struct DownloadChoiceSheets: ViewModifier {
    @ObservedObject var browser: BrowserModel
    let center: DownloadCenter
    /// Only one view on screen may show them: a panel over the browser takes them from the browser beneath it.
    var enabled = true
    var finished: () -> Void = {}
    var dismissed: () -> Void = {}
    func body(content: Content) -> some View {
        let profile = browser.selectedSession
        let stream = enabled ? browser.streamRequest : nil, detection = enabled ? browser.detection : nil
        return content
            // A late answer of an earlier sheet must not close the one that shows now.
            .sheet(item: Binding(get: { stream }, set: { if $0 == nil, let id = stream?.id, browser.streamRequest?.id == id { browser.streamRequest = nil } }), onDismiss: dismissed) { request in
                StreamOptionsSheet(request: request, browser: browser, center: center) {
                    if browser.browsingAvailable, browser.selectedSession == (request.session ?? profile) { finished() }
                }
            }
            .sheet(item: Binding(get: { detection }, set: { if $0 == nil, let id = detection?.id, browser.detection?.id == id { browser.detection = nil } }), onDismiss: dismissed) { request in
                AdvancedDetectionView(request: request, model: browser, center: center) {
                    if browser.browsingAvailable, browser.selectedSession == request.session { finished() }
                }
            }
    }
}

private struct DownloadsMark: View {
    let summary: DownloadSummary
    var body: some View {
        let running = summary.running > 0
        ZStack {
            if running { ProgressRing(value: summary.fraction, size: 28, symbol: "arrow.down").transition(.opacity) }
            else { Image(systemName: "arrow.down.circle").font(Design.Typography.icon).transition(.opacity) }
        }
        .overlay(alignment: .topTrailing) {
            if summary.count > 1 { CountBadge(count: summary.count).offset(x: 8, y: -8).arrives(scale: 0.5) }
            else if summary.problems > 0, !running { Circle().fill(Design.warning).frame(width: 9, height: 9).offset(x: 3, y: -3).arrives(scale: 0.5) }
        }
        .motion(Design.Motion.quick, value: running)
        .motion(Design.Motion.quick, value: summary.count)
        .motion(Design.Motion.quick, value: summary.problems)
    }
}
