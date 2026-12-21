import Foundation
import WebKit

/// Identifies what a browser action was meant for without retaining a web view or its private
/// profile. URL equality alone cannot distinguish reloading the same URL in the very same view.
struct BrowserDocumentStamp: Equatable {
    let model: UUID
    let profile: UUID
    let tab: UUID
    let generation: UInt64
    let view: ObjectIdentifier?
    let address: URL?
}

extension BrowserModel {
    /// Drawing a settings panel must not wake a dormant page or create a WKWebView for the start page.
    var controlPageURL: URL? { views[selectedTab]?.url ?? currentPageURL }

    func documentStamp(for tab: UUID) -> BrowserDocumentStamp? {
        guard browsingAvailable, let (session, index) = tabLocation(tab) else { return nil }
        let view = views[tab], profile = sessions[session]
        return BrowserDocumentStamp(model: tabDragToken, profile: profile.id, tab: tab, generation: documentGeneration[tab, default: 0],
                                    view: view.map(ObjectIdentifier.init), address: view?.url ?? URL(string: profile.tabs[index].address))
    }

    func holds(_ owner: BrowserDocumentStamp, selected: Bool = false) -> Bool {
        (!selected || (owner.profile == selectedSession && owner.tab == selectedTab)) && documentStamp(for: owner.tab) == owner
    }
}
