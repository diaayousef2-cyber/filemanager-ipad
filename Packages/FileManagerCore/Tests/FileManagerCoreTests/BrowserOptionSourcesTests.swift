import Foundation
import XCTest
@testable import FileManagerCore

final class BrowserOptionSourcesTests: XCTestCase {
    func testEveryFieldReportsTheLayerThatSuppliedItIncludingEqualValues() {
        let keys = ["websiteMode", "appearance", "allowJavaScript", "zoom", "paging", "pullToRefresh", "passkeys", "agent"]
        for i in 0..<1_200 {
            var site = BrowserSiteSettings()
            var tab = BrowserTabOptions()
            // Include overrides equal to their default: the origin must track explicit choice, not equality.
            if i.isMultiple(of: 2) { site.websiteMode = .mobile }
            if i.isMultiple(of: 3) { site.appearance = .light }
            if i.isMultiple(of: 4) { site.allowJavaScript = false }
            if i.isMultiple(of: 5) { site.zoom = 105 }
            if i.isMultiple(of: 6) { site.paging = .off }
            if i.isMultiple(of: 7) { site.pullToRefresh = true }
            if i.isMultiple(of: 8) { site.passkeys = false }
            if i.isMultiple(of: 9) { site.agent = .safariPad }
            if i.isMultiple(of: 10) { tab.websiteMode = .desktop }
            if i.isMultiple(of: 11) { tab.appearance = .dark }
            if i.isMultiple(of: 12) { tab.allowJavaScript = true }
            if i.isMultiple(of: 13) { tab.zoom = 95 }
            let result = BrowserResolvedOptions(tab: tab, site: site, websiteMode: .mobile, appearance: .system)
            XCTAssertEqual(Set(result.origins.keys), Set(keys))
            let all = result.origins
            for (index, key) in keys.enumerated() {
                let expected: BrowserSettingOrigin = index < 4 && i.isMultiple(of: 10 + index) ? .tab :
                    i.isMultiple(of: 2 + index) ? .site : .browser
                XCTAssertEqual(result.origin(key), expected, key)
                XCTAssertEqual(all[key], expected, key)
            }
            XCTAssertEqual(result.origin("other"), .browser)
            XCTAssertEqual(result.zoom, BrowserZoom.clamp(tab.zoom ?? site.zoom ?? 100))
        }
    }
}
