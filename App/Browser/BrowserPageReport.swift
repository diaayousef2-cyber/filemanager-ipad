import SwiftUI
import UniformTypeIdentifiers
import WebKit
import FileManagerCore

/// A page report: what the app, the tab, the web view and the page itself can tell about a page, saved as
/// a JSON file through Files (Site Controls). Nothing leaves the iPad unless the person shares the file.
/// No cookies, passwords or form contents are in it.
extension BrowserModel {
    func pageReport(_ tab: UUID) async -> Data {
        var report: [String: Any] = ["generated": ISO8601DateFormatter().string(from: Date()), "app": Self.appFacts()]
        report["browser"] = [
            "appearance": preferences.appearance.rawValue, "systemDark": systemDark, "websiteMode": preferences.websiteMode.rawValue,
            "paging": preferences.paging.rawValue, "passkeys": preferences.passkeys, "collapseBars": preferences.collapseBars,
            "residentPages": views.count, "residentLimit": residentLimit, "tabs": tabs.count, "private": incognitoSession(containing: tab),
            "privateLibrary": privateLibrary,
        ] as [String: Any]
        if let entry = self.tab(tab) {
            var facts: [String: Any] = ["address": entry.address, "title": entry.title, "selected": tab == selectedTab, "visible": visibleTabs.contains(tab),
                                        "reader": readerArticles[tab] != nil, "readerAvailable": readerAvailable.contains(tab),
                                        "translated": translator.translating(tab), "loading": loadingTabs.contains(tab),
                                        "error": pageErrors[tab].map { String(describing: $0) } as Any, "blocked": blockedPages[tab]?.absoluteString as Any,
                                        "pagingButton": pagingOffers.buttons[tab].map { String(describing: $0) } as Any]
            if let options = options(for: tab) {
                facts["options"] = ["websiteMode": options.websiteMode.rawValue, "appearance": options.appearance.rawValue, "javaScript": options.allowJavaScript,
                                    "zoom": options.zoom, "paging": options.paging.rawValue, "pullToRefresh": options.pullToRefresh, "passkeys": options.passkeys,
                                    "agent": options.agent.rawValue, "agentSent": BrowserIdentity.agent(for: options) as Any,
                                    "from": options.origins.mapValues { String(describing: $0) }] as [String: Any]
            }
            if let site = siteKey(for: views[tab]?.url ?? pageURL(tab)) { facts["site"] = site }
            if let stats = shieldStats[tab] { facts["shieldBlocked"] = Self.fields(stats) }
            if let shield = shieldTabs[tab] { facts["shield"] = String(String(describing: shield.effective).prefix(1_500)) }
            report["tab"] = facts
        }
        if let view = views[tab] {
            let scroll = view.scrollView
            report["webView"] = [
                "url": view.url?.absoluteString as Any, "title": view.title as Any, "loading": view.isLoading, "progress": view.estimatedProgress,
                "secureContentOnly": view.hasOnlySecureContent, "back": view.backForwardList.backList.count, "forward": view.backForwardList.forwardList.count,
                "zoom": view.pageZoom, "style": view.overrideUserInterfaceStyle == .dark ? "dark" : view.overrideUserInterfaceStyle == .light ? "light" : "inherited",
                "customAgent": view.customUserAgent as Any, "size": [view.bounds.width, view.bounds.height],
                "content": [scroll.contentSize.width, scroll.contentSize.height], "offset": [scroll.contentOffset.x, scroll.contentOffset.y],
                "insetTop": scroll.contentInset.top, "obscuredTop": view.obscuredContentInsets.top, "bars": bars.visibility,
                "inWindow": view.window != nil, "indicator": scroll.indicatorStyle == .white ? "light" : scroll.indicatorStyle == .black ? "dark" : "default",
            ] as [String: Any]
            let page = try? await view.callAsyncJavaScript("return globalThis.fmPageReport?.() ?? null", arguments: [:], in: nil, contentWorld: BrowserPagination.world)
            if let text = page as? String, let data = text.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) {
                report["page"] = value
            } else {
                report["page"] = "The page did not answer (no page script, JavaScript off, or a page that is not HTML)."
            }
        }
        let options: JSONSerialization.WritingOptions = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? JSONSerialization.data(withJSONObject: Self.clean(report), options: options)) ?? Data("{}".utf8)
    }

    /// A file name for the report: site and time.
    func pageReportName(_ tab: UUID) -> String {
        let site = siteKey(for: views[tab]?.url ?? pageURL(tab)) ?? "page"
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return "Page Report \(site) \(format.string(from: Date()))"
    }

    private static func appFacts() -> [String: Any] {
        var machine = utsname()
        uname(&machine)
        let model = withUnsafeBytes(of: &machine.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let info = Bundle.main.infoDictionary ?? [:]
        return ["version": info["CFBundleShortVersionString"] as Any, "build": info["CFBundleVersion"] as Any,
                "system": UIDevice.current.systemVersion, "device": model,
                "memoryGB": Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824,
                "lowPower": ProcessInfo.processInfo.isLowPowerModeEnabled, "thermal": ProcessInfo.processInfo.thermalState.rawValue]
    }

    /// A value's stored properties by name (numbers, text and flags as they are).
    private static func fields(_ value: Any) -> [String: Any] {
        var out: [String: Any] = [:]
        for child in Mirror(reflecting: value).children {
            guard let label = child.label else { continue }
            out[label] = child.value is Int || child.value is Double || child.value is Bool || child.value is String ? child.value : String(describing: child.value)
        }
        return out
    }

    /// JSON can hold no nil: empty values become null, and every other value something JSON can hold.
    private static func clean(_ value: Any) -> Any {
        let mirror = Mirror(reflecting: value)
        if mirror.displayStyle == .optional { return mirror.children.first.map { clean($0.value) } ?? NSNull() }
        if let dictionary = value as? [String: Any] { return dictionary.mapValues(clean) }
        if let array = value as? [Any] { return array.map(clean) }
        return plain(value)
    }

    private static func plain(_ value: Any) -> Any {
        if value is String || value is Bool || value is Int || value is Double || value is NSNumber || value is NSNull { return value }
        if let number = value as? CGFloat { return Double(number) }
        if let url = value as? URL { return url.absoluteString }
        return String(describing: value)
    }
}

/// The report as a file for the Files exporter.
struct PageReportFile: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { data = configuration.file.regularFileContents ?? Data() }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

/// Site Controls' button: gathers the report, then asks where in Files to save it.
struct PageReportButton: View {
    @ObservedObject var model: BrowserModel
    let tab: UUID
    @State private var file: PageReportFile?
    @State private var name = ""
    @State private var gathering = false

    var body: some View {
        Button {
            gathering = true
            Task {
                let data = await model.pageReport(tab)
                name = model.pageReportName(tab)
                file = PageReportFile(data: data)
                gathering = false
            }
        } label: {
            HStack {
                Label("Save Page Report…", systemImage: "stethoscope")
                Spacer()
                if gathering { ProgressView().controlSize(.small) }
            }
        }
        .disabled(gathering)
        .frame(minHeight: 44)
        .accessibilityHint("Saves what the browser and this page can tell about the page, as a file in Files")
        .accessibilityIdentifier("site.pageReport")
        .fileExporter(isPresented: Binding(get: { file != nil }, set: { if !$0 { file = nil } }), document: file, contentType: .json, defaultFilename: name) { result in
            if case .failure(let error) = result { model.error = "The report could not be saved: \(error.localizedDescription)" }
            file = nil
        }
    }
}
