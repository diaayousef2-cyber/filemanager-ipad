import ImageIO
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import UserNotifications
import FileManagerCore

// What only iPadOS has: notifications, keeping the screen on, working on in the background, picture formats.
extension DownloadCenter {
    /// Connects the center to the system, once.
    func connectSystem() {
        announcer = { [weak self] item in
            guard let self else { return }
            // Nothing tells of the private library outside it, not even a line without a name.
            guard settings.notifyWhenDone, !inForeground, !item.isPrivate else { return }
            let content = UNMutableNotificationContent()
            content.title = "Download finished"
            content.body = item.name
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: item.id.uuidString, content: content, trigger: nil))
        }
        activity = { [weak self] running in self?.activityChanged(running) }
    }

    private func activityChanged(_ running: Bool) {
        ScreenAwake.set(.downloads, running && settings.keepAwake && inForeground)
        if running {
            BackgroundKeeper.shared.begin(.downloads) { [weak self] in self?.publicStatus() } lost: { [weak self] in self?.holdLost?() }
        } else if inForeground {
            BackgroundKeeper.shared.end(.downloads)
        } else {
            // The app may be stopped the moment it is let go: what is finished has to be on disk before.
            Task { [weak self] in
                guard let self else { return }
                _ = await writer.flush()
                if !hasBackgroundWork { BackgroundKeeper.shared.end(.downloads) }
            }
        }
    }

    /// For the system's own progress panel, which anyone can see: only how far, as soon as something private is running.
    private func publicStatus() -> BackgroundKeeper.Status? {
        let running = entries.filter { $0.phase == .running }
        guard !running.isEmpty else { return nil }
        guard !running.contains(where: { $0.item.isPrivate }) else { return .neutral(DownloadSummary(running.map(\.item)).fraction) }
        // The panel is public even if private work is merely queued (and has not started yet).
        let summary = DownloadSummary(entries.filter { !$0.isPrivate && ($0.phase == .running || $0.phase == .queued) }.map(\.item))
        var detail = [summary.fraction.map(Format.percent), summary.speed > 0 ? Format.rate(summary.speed) : nil].compactMap { $0 }.joined(separator: " · ")
        if detail.isEmpty { detail = "Connecting" }
        return .init(title: summary.count == 1 ? running[0].name : "Downloading \(summary.count) files", detail: detail, fraction: summary.fraction)
    }

    /// Asks for notification permission once, the first time downloads continue in the background.
    func askForNotifications() {
        guard settings.notifyWhenDone, running.values.contains(where: { !$0.privately }), !UserDefaults.standard.bool(forKey: "downloadsAskedToNotify") else { return }
        UserDefaults.standard.set(true, forKey: "downloadsAskedToNotify")
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    /// A cover as JPEG, at most 1,000 points wide: sites often send WebP, which no MP4 player shows.
    nonisolated static func jpeg(_ data: Data) async -> Data? {
        await Task.detached(priority: .utility) { () -> Data? in
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 1_000]
            guard let picture = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            let result = NSMutableData()
            guard let output = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(output, picture, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
            return CGImageDestinationFinalize(output) ? result as Data : nil
        }.value
    }
}
