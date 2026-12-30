import SwiftUI
import WebKit
import FileManagerCore

// Sound, speed and controls of the videos on a page.

extension BrowserModel {
    func setGlobalMute(_ value: Bool) { for browser in family { browser.muteEverything(value) } }
    private func muteEverything(_ value: Bool) {
        globallyMuted = value
        let script = BrowserMediaScript.call("mute", value ? "true" : "false")
        for (id, view) in views {
            installScripts(view.configuration.userContentController, tab: id)
            view.evaluateJavaScript(script, completionHandler: nil)
        }
    }

    /// The volume was raised: what plays on the pages in front gets its sound, although everything starts silent.
    func hearPlaying() {
        guard globallyMuted else { return }
        for browser in family {
            for tab in browser.visibleTabs where browser.playingTabs.contains(tab) && !browser.mutedTabs.contains(tab) {
                browser.views[tab]?.evaluateJavaScript(BrowserMediaScript.call("hear"), completionHandler: nil)
            }
        }
    }

    /// Silences every player of a page, in all its frames (a long-standing WebKit call, read defensively).
    static func setMuted(_ muted: Bool, _ view: WKWebView) {
        let selector = NSSelectorFromString("_setPageMuted:")
        guard view.responds(to: selector), let method = view.method(for: selector) else { return }
        typealias Call = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method, to: Call.self)(view, selector, muted ? 1 : 0)
    }

    func toggleMute(_ id: UUID) {
        let muted = !mutedTabs.contains(id)
        mutedTabs.set(muted, id)
        if let view = views[id] { Self.setMuted(muted, view) }
    }

    static let pageSpeedChoices: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    func setPageSpeed(_ speed: Double, tab: UUID) {
        pageSpeeds[tab] = speed == 1 ? nil : speed
        views[tab]?.evaluateJavaScript(BrowserMediaScript.call("speed", String(speed)), completionHandler: nil)
    }

    func notePlaying(_ playing: Bool, frame: String, tab: UUID) {
        if playing {
            guard playingFrames[tab, default: []].count < 64 else { return }
            playingFrames[tab, default: []].insert(frame)
        } else { playingFrames[tab]?.remove(frame) }
        playingTabs.set(playingFrames[tab]?.isEmpty == false, tab)
        if playing, globallyMuted { MediaSession.shared.listenForVolume() }
    }

    func clearPlaying(_ tab: UUID) {
        playingFrames[tab] = nil
        loopingTabs.remove(tab)
        playingTabs.remove(tab)
    }

    func toggleLoop(_ tab: UUID) {
        let on = !loopingTabs.contains(tab)
        loopingTabs.set(on, tab)
        controlVideo("loop", value: on ? 1 : 0, tab: tab)
    }

    /// Skips or repeats the video that plays, in whichever frame it is.
    func controlVideo(_ action: String, value: Double = 0, tab: UUID) {
        views[tab]?.evaluateJavaScript(BrowserMediaScript.call("control", "'\(action)', \(value)"), completionHandler: nil)
    }
}
