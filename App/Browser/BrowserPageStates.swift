import SwiftUI
import FileManagerCore

/// A failed page: what happened in a picture and a sentence, what to do, and the way forward.
struct BrowserErrorPage: View {
    let model: BrowserModel
    let tab: UUID
    let failure: BrowserPageError
    @State private var details = false

    private var isInsecure: Bool {
        if case .insecure = failure.kind { return true }
        return failure.kind == .clientCertificate
    }
    private var tint: Color { isInsecure ? Design.danger : failure.kind == .offline ? Design.Topic.calm.color : Design.warning }

    var body: some View {
        ScrollView {
            VStack(spacing: Design.Space.l) {
                StatePicture(symbol: failure.symbol, tint: tint, mood: failure.kind == .offline ? .searching : .failed)
                VStack(spacing: Design.Space.s) {
                    Text(failure.title).font(Design.Typography.title).accessibilityAddTraits(.isHeader)
                    if let host = failure.url?.host { FactChip(host, symbol: "globe", tint: tint) }
                    Text(failure.advice).font(.body).foregroundStyle(.secondary).frame(maxWidth: 460)
                }
                .multilineTextAlignment(.center)
                .entrance(1)
                actions.entrance(2)
                if !failure.detail.isEmpty { detail.entrance(3) }
                if failure.canVisitAnyway { anyway.entrance(4) }
            }
            .padding(Design.Space.xl)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center, for: .alignment)
        .pageBackground(tint)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("browser.errorPage")
    }

    private var actions: some View {
        let back = model.canGoBack(tab)
        return FlowLayout(spacing: Design.Space.m) {
            if isInsecure { Button("Go Back", systemImage: "chevron.backward") { model.goBack(tab) }.primaryAction().disabled(!back) }
            else {
                Button("Try Again", systemImage: "arrow.clockwise") { model.reload(tab) }.primaryAction().accessibilityIdentifier("browser.error.retry")
                if back { Button("Go Back", systemImage: "chevron.backward") { model.goBack(tab) }.secondaryAction() }
            }
        }
    }
    private var detail: some View {
        DisclosureGroup("Details", isExpanded: $details) {
            Text(failure.detail + (failure.url.map { "\n" + $0.absoluteString } ?? "")).font(.footnote.monospaced())
                .foregroundStyle(.secondary).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(.top, Design.Space.s)
        }
        .font(.subheadline.weight(.medium))
        .padding(Design.Space.l).cardSurface(radius: Design.Radius.tile).frame(maxWidth: 460)
    }
    private var anyway: some View {
        VStack(spacing: 0) {
            Button("Visit This Website Anyway", role: .destructive) { model.visitAnyway(tab) }.rowAction().accessibilityIdentifier("browser.error.visitAnyway")
            Text("The exception lasts until the app quits.").font(.caption).foregroundStyle(.secondary)
        }
        .padding(.top, Design.Space.l)
    }
}

/// A short notice over a page that stays shown.
struct BrowserBannerView: View {
    let model: BrowserModel
    let tab: UUID
    let banner: BrowserBanner

    var body: some View {
        NoticeBanner(banner.title, symbol: banner.symbol, tone: banner.retry || banner.search != nil ? .warning : .neutral, floating: true, dismiss: { model.dismissBanner(tab) }) {
            if let search = banner.search { Button("Search Instead") { model.searchInstead(search, tab: tab) }.rowAction() }
            if banner.retry { Button("Retry") { model.reload(tab) }.rowAction() }
        }
        .accessibilityIdentifier("browser.banner")
    }
}
