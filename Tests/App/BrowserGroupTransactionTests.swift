import Combine
import Foundation
import XCTest
@testable import FileManager

@MainActor final class BrowserGroupTransactionTests: XCTestCase {
    private func browser() throws -> (BrowserModel, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (BrowserModel(snapshotURL: root.appendingPathComponent("Browser.json"), shield: try BrowserShield.fixture(in: root)), root)
    }

    func testCreateBlankAtTabLimitDoesNotStealTheSelectedTabOrCreateAnOrphanGroup() throws {
        let (model, root) = try browser()
        defer { model.tearDown(); try? FileManager.default.removeItem(at: root) }
        for _ in 1..<BrowserModel.tabLimit { model.newTab(background: true) }
        let before = model.tabs, selected = model.selectedTab
        var publications = 0
        let observation = model.$sessions.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }
        XCTAssertThrowsError(try model.applyGroup(TabGroupDraft(model)))
        XCTAssertEqual(model.selectedTab, selected)
        XCTAssertEqual(model.tabs, before)
        XCTAssertTrue(model.groups.isEmpty)
        XCTAssertEqual(publications, 0)
        let chosen = try XCTUnwrap(before.last?.id)
        let id = try model.applyGroup(TabGroupDraft(model, members: [chosen]))
        let grouped = model.tabs
        model.newTab(group: id) // The filtered overview uses this exact insertion, not the current tab.
        XCTAssertEqual(model.tabs, grouped)
        XCTAssertEqual(model.selectedTab, selected)
        XCTAssertNil(model.tab(selected)?.group)
        XCTAssertEqual(publications, 1)
    }

    func testOnePublicationPerChangedGroupAndNoneForUnchangedDraftOrAnotherProfile() throws {
        let (model, root) = try browser()
        defer { model.tearDown(); try? FileManager.default.removeItem(at: root) }
        for _ in 0..<7 { model.newTab(background: true) }
        let targets = Set(model.tabs.prefix(5).map(\.id)), outside = try XCTUnwrap(model.tabs.last?.id)
        var publications = 0
        let observation = model.$sessions.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }
        var draft = TabGroupDraft(model, members: targets); draft.name = "First"
        let groupID = try model.applyGroup(draft)
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(Set(model.tabs.filter { $0.group == groupID }.map(\.id)), targets)
        let saved = try XCTUnwrap(model.group(groupID))
        var edit = TabGroupDraft(editing: saved, in: model)
        XCTAssertEqual(try model.applyGroup(edit), groupID)
        XCTAssertEqual(publications, 1)
        // Another view added a tab after the editor opened. A title edit must not remove it.
        model.setGroup(groupID, for: outside)
        edit.name = "Second"
        XCTAssertEqual(try model.applyGroup(edit), groupID)
        XCTAssertEqual(publications, 3)
        XCTAssertEqual(model.group(groupID)?.name, "Second")
        XCTAssertEqual(model.tab(outside)?.group, groupID)
        model.enterIncognito()
        let inPrivate = publications
        XCTAssertThrowsError(try model.applyGroup(edit))
        XCTAssertEqual(publications, inPrivate)
        XCTAssertTrue(model.groups.isEmpty)
    }

    func testBlankGroupPreservesSplitAndAutoGroupingIsStableInOneMutation() throws {
        let (model, root) = try browser()
        defer { model.tearDown(); try? FileManager.default.removeItem(at: root) }
        let partner = model.selectedTab
        model.newTab()
        let original = model.selectedTab
        model.openSplit(with: partner)
        let id = try model.applyGroup(TabGroupDraft(model))
        XCTAssertNotEqual(model.selectedTab, original)
        XCTAssertEqual(model.activeTab.group, id)
        XCTAssertEqual(model.splitPartner, partner)
        XCTAssertNil(model.tab(original)?.group)
        model.closeSplit()
        for host in ["a.test","b.test","a.test","b.test"] {
            model.newTab(url: URL(string: "https://" + host + "/"), background: true)
        }
        let originalTabs = model.tabs, selected = model.selectedTab
        var publications = 0
        let observation = model.$sessions.dropFirst().sink { _ in publications += 1 }
        defer { observation.cancel() }
        model.groupTabsByWebsite()
        XCTAssertEqual(publications, 1)
        XCTAssertEqual(model.selectedTab, selected)
        for host in ["a.test","b.test"] {
            let group = try XCTUnwrap(model.groups.first { $0.name == host })
            XCTAssertEqual(model.tabs.filter { $0.group == group.id }.map(\.id), originalTabs.filter { URL(string: $0.address)?.host == host }.map(\.id))
        }
        model.groupTabsByWebsite()
        XCTAssertEqual(publications, 1)
    }
}
