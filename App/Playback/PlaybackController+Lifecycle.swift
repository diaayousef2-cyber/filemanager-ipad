import AVFoundation
import UniformTypeIdentifiers
import VLCKit
import FileManagerCore

/// Opening, switching and recovering decoders, covers and the background, closing.
extension PlaybackController {
    func start() async {
        guard !stopped, !Task.isCancelled, transport.open() else { return }
        if !preview { MediaSession.shared.register(self); restoreChoices() }
        if !preview, !hasDeferredStageSeek, persistentLoop == nil, restoreSeconds == 0, let saved = ResumeCenter.shared.startPosition(for: file.entry) { restoreSeconds = saved; clock.seconds = saved; resumedFrom = saved }
        do {
            if let refusal = file.refusal { throw FMError.unsupported(refusal) }
            if let (files, path) = try await SavedStream.source(for: file, vault: vault) {
                try Task.checkCancellation(); guard !stopped else { await files.close(); return }
                let server = LocalStreamServer(files: files); self.server = server
                let url = try await server.start(path: path)
                try Task.checkCancellation(); guard !stopped else { return }
                streamURL = url; streamed = true
                // AVFoundation plays HLS, not DASH; saved DASH folders keep VLC (through the same server).
                if ["mpd"].contains((file.entry.name as NSString).pathExtension.lowercased()) { usingVLC = true }
            }
            if !(streamed && usingVLC) { asset = makeAsset() }
            guard asset != nil || usingVLC else { throw FMError.invalidData }
            // A host that refuses the playback session still plays (with the default session).
            if preview { await MediaSession.shared.prepareSilence() }
            else if transport.wantsPlay, !suspended { await MediaSession.shared.prepareAudio(for: self) }
            try Task.checkCancellation(); guard !stopped else { return }
            // Settings → Media → Always Use VLC: Apple's decoder stays one tap away when it can play the file.
            if !usingVLC, !preview, UserDefaults.standard.bool(forKey: Self.preferVLCKey) { usingVLC = true; vlcBySetting = true }
            // Only QuickTime and MPEG-4 files can be edited recordings: anything else VLC opens at once.
            let ext = (file.mediaName as NSString).pathExtension.lowercased()
            if !streamed, file.kind == .video {
                mpeg = await file.mpegInfo()
                try Task.checkCancellation(); guard !stopped else { return }
                if let length = mpeg?.seconds, duration <= 0 { duration = length }
                // Apple's decoder reads none of these files; only the way back needs its copy.
                if mpeg != nil, !wantsBackward { usingVLC = true }
            }
            let mayBeEdited = file.kind == .video && !streamed && ["mov", "mp4", "m4v", "qt"].contains(ext)
            if usingVLC, !mayBeEdited, !wantsBackward || asset == nil {
                startVLC()
                if let asset { applePlayable = (try? await asset.load(.isPlayable)) == true && !stopped }
                return
            }
            guard var asset else { throw FMError.invalidData }
            var playable = (try? await asset.load(.isPlayable)) == true
            try Task.checkCancellation(); guard !stopped else { return }
            if !playable, wantsBackward, await convertForApple(), let plain = self.asset { asset = plain; playable = true }
            try Task.checkCancellation(); guard !stopped else { return }
            applePlayable = playable
            if playable, mayBeEdited {
                editedRecording = await LoopComposer.isEdited(asset); playsWhole = editedRecording || preview
                try Task.checkCancellation(); guard !stopped else { return }
            }
            // VLC plays an edited recording's whole file (what was trimmed away too, then stops):
            // Apple's decoder plays exactly its edit.
            if editedRecording { usingVLC = false }
            // A loop is one long timeline on Apple's decoder: one decoder, no turn at all. VLC as a
            // general preference gives way to that where turns come often; VLC chosen for this very
            // file does not, except back and forth, which only Apple's decoder plays.
            if usingVLC, playable, wantsBackward { usingVLC = false }
            if usingVLC, vlcBySetting, playable, await turnsOften(asset) { usingVLC = false }
            try Task.checkCancellation(); guard !stopped else { return }
            if usingVLC || !playable {
                usingVLC = true
                // When Repeat 1 is already selected, prepare the continuous
                // source before opening VLC, so even its first boundary does
                // not need a two-decoder handoff.
                let movie = await initialRepeatMovie(for: asset)
                try Task.checkCancellation(); guard !stopped, usingVLC else { return }
                startVLC(movie: movie); return
            }
            try await startNative(asset)
        } catch is CancellationError {} catch { if !stopped { self.error = error.localizedDescription } }
    }

    /// The file as Apple's decoder opens it: a private one is decrypted in memory as it is read.
    func makeAsset() -> AVURLAsset? {
        if let streamURL { return AVURLAsset(url: streamURL) }
        if let plain = backward.converted?.again() { backward.converted = plain; return plain.asset }
        if let url = file.url {
            // Apple's decoder goes by the name; what the file really is has to be said.
            let type = file.forced ? UTType(filenameExtension: (file.mediaName as NSString).pathExtension)?.preferredMIMEType : nil
            return AVURLAsset(url: url, options: type.map { [AVURLAssetOverrideMIMETypeKey: $0] })
        }
        guard let reader = file.reader, let loader = EncryptedAssetLoader(reader: reader, name: file.mediaName, sourceID: file.id) else { return nil }
        self.loader = loader
        return loader.asset
    }

    // MARK: Decoders

    /// Plays the same file with VLC (codecs Apple's decoder lacks).
    func switchDecoder() {
        guard !usingVLC, !stopped, !editedRecording || !applePlayable else { return }
        vlcBySetting = false
        if scrubbing { endScrub() }
        transport.seekDropped()
        restoreSeconds = seconds; usingVLC = true; error = nil
        // VLC cannot play backward, and the mode would lead straight back here.
        if repeatMode == .backAndForth { repeatMode = .one }
        // A clip that repeats goes straight to its continuous source.
        guard let asset, transport.wantsPlay, loopApplied?.full == true, duration <= RepeatMovie.longest else { startVLC(); return }
        teardownNative()
        Task { [weak self] in
            guard let self else { return }
            let movie = await self.initialRepeatMovie(for: asset)
            guard !self.stopped, self.usingVLC, self.vlc == nil else { return }
            self.startVLC(movie: movie)
        }
    }

    /// Back from VLC to Apple's decoder (system Picture in Picture, AirPlay, saving frames), where it can play the file.
    func switchToApple() {
        guard usingVLC, applePlayable, let asset, !stopped else { return }
        vlcBySetting = false
        if scrubbing { endScrub() }
        transport.seekDropped()
        restoreSeconds = seconds; positionTrusted = false
        teardownVLC()
        usingVLC = false; seekable = true; setWaiting(false); error = nil
        openNative(asset)
    }

    func openNative(_ asset: AVURLAsset) {
        Task { [weak self] in
            guard let self else { return }
            do { try await self.startNative(asset) } catch is CancellationError {} catch { if !self.stopped { self.error = error.localizedDescription } }
        }
    }

    /// Apple's decoder gave up on what it plays. The person hears of it only when nothing else
    /// helps: a loop's timeline is left for the plain file, a file that had played is opened again
    /// where it was, and one that still does not play goes to VLC.
    func nativeFailed(_ message: String?) {
        guard !stopped, !usingVLC else { return }
        if timeline != nil, let loop = loopApplied, unbuildable != loop {
            if loop.back != nil { backward.failures = 2 } else { unbuildable = loop }
            reopenNative(); return
        }
        if nativeReady, nativeRecoveries < (streamed ? 3 : 1) { nativeRecoveries += 1; reopenNative(); return }
        if !editedRecording, !fellBack { fellBack = true; switchDecoder(); return }
        error = message ?? "Apple’s decoder could not play this file. Try VLC."
        pause(user: false)
    }

    /// The file opened again with Apple's decoder at the same place (it failed, or the system's
    /// media services restarted and every player with them).
    func reopenNative(at media: Double? = nil) {
        guard !stopped, !usingVLC, transport.started else { return }
        if scrubbing { endScrub() }
        transport.seekDropped()
        restoreSeconds = media ?? seconds; positionTrusted = false; composition = nil; selections = [:]
        teardownNative()
        guard let asset = makeAsset() else { error = "This file could not be opened again."; return }
        self.asset = asset
        openNative(asset)
    }

    /// The system's media services restarted: nothing made before that plays any more.
    func mediaServicesReset() {
        guard !stopped, transport.started else { return }
        if usingVLC {
            guard vlc != nil else { return }
            let choices = (audio: audioChoice, subtitle: subtitleChoice)
            restoreSeconds = seconds; teardownVLC(); vlcChoicesToRestore = choices; startVLC()
        } else if player != nil { reopenNative() }
    }

    // MARK: Covering, interruptions, background

    func setCovered(_ covered: Bool) {
        if covered {
            if transport.cover() { pause(user: false, preservingSuspension: true); dropWaiting() }
        } else if transport.uncover() { play(user: false) }
        refreshActivity()
    }

    func interruptionBegan() {
        guard !stopped else { return }
        // AVPlayer can send its system-pause KVO just before the audio session
        // posts the interruption. An intervening explicit pause clears this.
        let wasSystemPaused = systemPauseAt.map { CACurrentMediaTime() - $0 < 1 } ?? false
        if transport.interrupt(pausedMomentsAgo: wasSystemPaused) { pause(user: false, preservingSuspension: true); dropWaiting() }
    }
    func interruptionEnded(shouldResume: Bool) {
        guard !stopped else { return }
        if transport.endInterruption(shouldResume: shouldResume) { play(user: false) }
    }

    /// The app went to the background: public audio keeps playing (and video in Picture in
    /// Picture); VLC video cannot render off screen and pauses.
    func enteredBackground() {
        guard !pictureInPictureActive else { return }
        if usingVLC && file.kind == .video {
            if playing || transport.resumesAfterSeek { pause(user: false) }
            dropWaiting()
        }
    }

    /// A paused player needs nobody waiting for its next turn: decoders go back to the panes that play.
    func dropWaiting() { dropStandbys(); dropNativeStandby() }

    func stateSnapshot() -> PreviewWorkspace {
        var state = PreviewWorkspace(); state.seconds = seconds; state.rate = rate; state.edits = edits
        state.repeatMode = repeatMode; state.shuffle = shuffle; state.playNext = playNext; state.usingVLC = usingVLC && !vlcBySetting; state.loop = loop
        state.wasPlaying = transport.wouldPlay
        return state
    }

    func stop() {
        guard !stopped else { return }
        notePosition()
        if !preview { ResumeCenter.shared.flush(for: file.entry) }
        transport.close()
        stopPictureInPicture()
        if !preview { MediaSession.shared.unregister(self) }
        externalTask?.cancel(); soundTask?.cancel(); speedWork?.cancel()
        teardownNative()
        teardownVLC()
        seeks.stop(); setWaiting(false); setSeeking(false)
        backward.converted?.empty(); backward.converted = nil
        loader = nil; ended = nil; navigate = nil; intent = nil; persistLoop = nil
        server?.stop(); server = nil
    }

    /// Played to its end (or round its loop): next time it starts from the beginning.
    func forgetPosition() { if !preview { ResumeCenter.shared.finished(file.entry) } }

    func notePosition(periodic: Bool = false) {
        if positionTrusted, !preview { ResumeCenter.shared.note(file.entry, position: seconds, duration: duration, periodic: periodic) }
    }
}
