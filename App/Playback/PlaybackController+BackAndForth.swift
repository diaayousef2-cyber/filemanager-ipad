import AVFoundation
import UIKit
import FileManagerCore

/// What Back and Forth needs beside the loop itself.
struct BackwardState {
    /// The pictures in the opposite order, once made: `wantedLoop` then has a way back.
    var copy: BackwardCopy?
    struct Previous { weak var value: BackwardCopy? }
    /// An old composition may still own the previous cut across an A-B edit.
    var generations: [Previous] = []
    var pressureLimited = false
    /// The stretch a copy is being made of now.
    var making: (range: ClosedRange<Double>, work: Task<Void, Never>)?
    /// Copies that failed; after two the choice is off for this item.
    var failures = 0
    /// VLC is on its way out for Apple's player.
    var changing = false
    /// A transport stream as a plain movie in memory, which Apple's player opens; or that cannot be.
    var converted: MemoryMovie?
    var unconvertible = false
    var warning: NSObjectProtocol?
}

/// Back and Forth: the loop runs to its end, back to its start and on again. The way back is a copy of the
/// pictures in the opposite order, made in memory while the item plays, and a part of the loop's one timeline
/// (`LoopTimeline.back`): both turns are cuts the decoder reads ahead across, at every speed. Until the
/// copy is ready, and wherever there can be none, the item simply repeats.
extension PlaybackController {
    var wantsBackward: Bool { repeatMode == .backAndForth && file.entry.kind == .video && !preview }
    /// The picture runs backward now.
    var goingBackward: Bool {
        guard !usingVLC, let timeline, let time = player?.currentTime().seconds else { return false }
        return timeline.goesBack(at: time)
    }

    /// Why this item (or the stretch chosen in it) cannot play backward, in one sentence; nil when it can.
    var backwardProblem: String? {
        if file.entry.kind != .video { return "Only videos can play backward." }
        if streamed { return "A saved stream cannot play backward." }
        if editedRecording { return "Make a full video of this edited recording first." }
        if usingVLC, !applePlayable, !convertible { return "Only VLC can open this video, and it cannot play backward." }
        if backward.pressureLimited { return "Playing forward to free memory. Choose Back and Forth again to retry." }
        if backward.failures >= 2 { return "This video could not be prepared to play backward." }
        guard duration > 0, videoSize.width > 0, videoSize.height > 0 else { return nil }
        let longest = BackwardPlan.longest(width: videoSize.width, height: videoSize.height, fps: fps, room: BackwardRoom.shared.bytes)
        let ends = loop.flatMap { loop in loop.end.map { $0 - loop.start } } ?? duration
        return ends <= longest ? nil : "Too long to play backward. Set A and B at most \(max(1, Int(longest / 60))) minutes apart."
    }
    /// What happens now, for the menu.
    var backwardNote: String? {
        guard wantsBackward, backwardProblem == nil else { return nil }
        if backwardCrowded { return "Other videos use the memory for playing backward." }
        return backward.making != nil || backward.changing ? "Getting ready to play backward…" : nil
    }

    // MARK: The copy

    /// The way back in the copy at hand.
    func wayBack(start: Double, end: Double) -> ClosedRange<Double>? {
        wantsBackward && !usingVLC ? backward.copy?.pictures.stretch(start, end) : nil
    }

    /// Makes the copy `loop` needs, once it plays and none at hand will do; lets go of everything when the
    /// mode is off.
    func prepareBackward(for loop: LoopRange?) {
        guard wantsBackward else { dropBackward(); return }
        guard let loop, !usingVLC, !stopped, playing, player != nil, let asset, backwardProblem == nil else { return }
        if backward.copy?.pictures.covers(loop.start, loop.end) == true { stopMaking(); return }
        if let range = backward.making?.range, range.lowerBound <= loop.start, range.upperBound >= loop.end { return }
        stopMaking()
        watchMemory()
        // A little more than A–B, so moving an edge by some frames needs no new copy.
        let margin = loop.full ? 0 : 1.0
        let range = max(0, loop.start - margin)...min(max(loop.end, duration), loop.end + margin)
        let work = Task { [weak self] in
            var made: BackwardCopy?, failure: Error?
            do { made = try await BackwardMaker.make(asset, from: range.lowerBound, to: range.upperBound) } catch { failure = error }
            guard !Task.isCancelled, let self, !self.stopped, self.backward.making?.range == range else { return }
            self.backward.making = nil
            self.backwardMade(made, failure: failure, range: range)
        }
        backward.making = (range, work)
    }

    private func backwardMade(_ copy: BackwardCopy?, failure: Error?, range: ClosedRange<Double>) {
        assign(\.backwardCrowded, failure is BackwardMaker.Crowded)
        if let copy {
            backward.generations.removeAll { $0.value == nil }
            backward.generations.append(.init(value: copy))
            backward.copy = copy
            syncLoop()
        } else if backwardCrowded {
            // The copy of another stretch of this video may be what takes the room. Asked again in a moment.
            backward.copy = nil
            backward.making = (range, Task { [weak self] in
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, let self, !self.stopped else { return }
                self.backward.making = nil
                self.prepareBackward(for: self.loopApplied)
            })
        } else if UIApplication.shared.applicationState == .active {
            // (In the background the encoder is taken away: that says nothing about the video.)
            backward.failures += 1
        }
        objectWillChange.send()
    }

    private func stopMaking() { backward.making?.work.cancel(); backward.making = nil }

    /// The mode is off: nothing of it stays. What still plays keeps its copy until the next one takes over.
    private func dropBackward() {
        guard backward.copy != nil || backward.making != nil || backward.failures > 0 || backwardCrowded else { return }
        forgetBackward(); backward.failures = 0
    }

    /// The copy is gone (also from the player's items, which end now): the player closes or opens again.
    func clearBackward() {
        backward.copy?.discard()
        forgetBackward()
        for generation in backward.generations { generation.value?.discard() }
        backward.generations.removeAll()
        if let token = backward.warning { NotificationCenter.default.removeObserver(token); backward.warning = nil }
    }
    private func forgetBackward() {
        stopMaking()
        backward.copy = nil
        assign(\.backwardCrowded, false)
    }

    /// No timeline with this way back plays: on without one.
    func giveUpBackward(at media: Double?) {
        forgetBackward(); backward.failures = 2
        objectWillChange.send()
        loopApplied = wantedLoop()
        rebuildNative(at: media)
    }

    private func watchMemory() {
        guard backward.warning == nil else { return }
        backward.warning = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.releaseBackwardForPressure()
            }
        }
    }

    /// Keep playing forward rather than pinning an entire reverse movie while iPadOS
    /// asks for memory. Capture the media position before detaching a reverse timeline.
    func releaseBackwardForPressure() {
        guard backward.making != nil || backward.generations.contains(where: { $0.value != nil }) else { return }
        backward.pressureLimited = wantsBackward
        if !stopped, !usingVLC, player != nil, transport.started,
           timeline?.back != nil || pending?.timeline?.back != nil || loopApplied?.back != nil {
            // Reopening retires current and queued compositions and clears ALL their generations.
            reopenNative(at: playerSeconds ?? seconds)
        } else { clearBackward() }
        objectWillChange.send()
    }

    // MARK: From VLC to Apple's player

    /// Containers that hold what Apple's player can decode, once put into a plain movie.
    private static let convertible: Set<String> = ["ts"]
    private var convertible: Bool {
        !backward.unconvertible && file.entry.size <= Int64(RepeatMovie.byteLimit) && Self.convertible.contains((file.entry.name as NSString).pathExtension.lowercased())
    }

    /// VLC only plays forward: the item goes on with Apple's player, where that can open it.
    func leaveVLCForBackward() {
        guard wantsBackward, vlc != nil, !backward.changing, backwardProblem == nil else { return }
        backward.changing = true
        // Not from inside one of VLC's own events.
        Task { [weak self] in
            guard let self else { return }
            let ready = self.applePlayable ? true : await self.convertForApple()
            self.backward.changing = false
            guard !self.stopped, self.usingVLC, self.wantsBackward else { return }
            if ready { self.switchToApple() } else { self.objectWillChange.send() }
        }
    }

    /// Puts a transport stream into a plain movie in memory and takes that for the file. False when it cannot be.
    func convertForApple() async -> Bool {
        guard convertible else { return false }
        let source = file
        let movie = await Task.detached(priority: .userInitiated) { () -> MemoryMovie? in
            guard let raw = try? source.data(limit: RepeatMovie.byteLimit), let plain = RepeatMovie.plainMovie(raw) else { return nil }
            return MemoryMovie(plain.data)
        }.value
        guard let movie, !stopped, (try? await movie.asset.load(.isPlayable)) == true, !stopped else { backward.unconvertible = true; return false }
        backward.converted = movie; asset = movie.asset; applePlayable = true
        return true
    }
}
