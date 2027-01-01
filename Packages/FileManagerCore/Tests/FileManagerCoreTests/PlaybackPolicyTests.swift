import XCTest
@testable import FileManagerCore

final class PlaybackPolicyTests: XCTestCase {
    func testSuspensionReasonsCannotResumeThroughEachOtherOrAnExplicitPause() {
        for coverFirst in [false, true] {
            for uncoverFirst in [false, true] {
                for allowed in [false, true] {
                    for pause in [false, true] {
                        var gate = PlaybackSuspension()
                        if coverFirst { XCTAssertTrue(gate.cover(wantsPlay: true)); XCTAssertTrue(gate.beginInterruption(wantsPlay: false)) }
                        else { XCTAssertTrue(gate.beginInterruption(wantsPlay: true)); XCTAssertTrue(gate.cover(wantsPlay: false)) }
                        XCTAssertFalse(gate.cover(wantsPlay: false)); XCTAssertFalse(gate.beginInterruption(wantsPlay: false))
                        if pause { gate.cancelResume() }
                        if uncoverFirst {
                            XCTAssertFalse(gate.uncover()); XCTAssertTrue(gate.active)
                            XCTAssertEqual(gate.endInterruption(shouldResume: allowed), allowed && !pause)
                        } else {
                            XCTAssertFalse(gate.endInterruption(shouldResume: allowed)); XCTAssertTrue(gate.active)
                            XCTAssertEqual(gate.uncover(), allowed && !pause)
                        }
                        XCTAssertFalse(gate.active); XCTAssertFalse(gate.resumeWanted)
                        XCTAssertFalse(gate.uncover()); XCTAssertFalse(gate.endInterruption(shouldResume: true))
                    }
                }
            }
        }
        var paused = PlaybackSuspension()
        paused.beginInterruption(wantsPlay: false)
        XCTAssertFalse(paused.endInterruption(shouldResume: true))
    }

    func testWaveformEnvelopeMatchesScalarPeaksAcrossPacketBoundaries() throws {
        for count in [1, 17, 480, 3073, 4096] {
            for bins in [1, 7, 480] {
                let samples = (0..<(count + 4)).map { i in i % 13 == 0 ? Int16.min : Int16(truncatingIfNeeded: i * 3_001) }
                var expected = Array(repeating: UInt32(0), count: bins)
                for (i, sample) in samples.enumerated() {
                    let bin = min(bins - 1, i * bins / count)
                    expected[bin] = max(expected[bin], Int32(sample).magnitude)
                }
                let top = max(Float(0.05 * 32768), Float(expected.max() ?? 0))
                var envelope = try XCTUnwrap(WaveformEnvelope(duration: Double(count), sampleRate: 1, bins: bins))
                XCTAssertEqual(envelope.normalized(), [])
                samples.withUnsafeBufferPointer { data in
                    for i in stride(from: 0, to: data.count, by: 31) {
                        envelope.append(UnsafeBufferPointer(rebasing: data[i..<min(i + 31, data.count)]))
                    }
                }
                XCTAssertEqual(envelope.normalized(), expected.map { Float($0) / top })
            }
        }
        XCTAssertNil(WaveformEnvelope(duration: .nan, sampleRate: 4000, bins: 480))
    }

    func testSlowExactSeekCannotBeAcknowledgedByItsTimeout() {
        XCTAssertEqual(PlaybackSeekDeadline.action(dragging: false, hasNewer: false, extended: false), .waitForDecoder)
        XCTAssertEqual(PlaybackSeekDeadline.action(dragging: false, hasNewer: false, extended: true), .abandon)
        for extended in [false, true] {
            XCTAssertEqual(PlaybackSeekDeadline.action(dragging: true, hasNewer: false, extended: extended), .supersede)
            XCTAssertEqual(PlaybackSeekDeadline.action(dragging: false, hasNewer: true, extended: extended), .supersede)
        }
    }

    func testVLCRepeatClockRejectsImpossibleInterpolationAndFalseWrap() {
        var clock = VLCRepeatClock()
        clock.reset(seconds: 0, at: 100)
        for i in 1...40 {
            let t = Double(i) / 20
            XCTAssertNil(clock.accept(6157.071, at: 100 + t, rate: 1, end: 3600))
            XCTAssertNil(clock.accept(t + 4, at: 100 + t, rate: 1, end: 3600))
            XCTAssertEqual(clock.accept(t, at: 100 + t, rate: 1, end: 3600) ?? -1, t, accuracy: 0.000001)
        }
        XCTAssertNil(clock.accept(0.05, at: 102.05, rate: 1, end: 3600))
        clock.reset(seconds: 1.9, at: 20)
        XCTAssertNil(clock.accept(0.01, at: 20.01, rate: 1, end: 2))
        XCTAssertEqual(clock.accept(0.02, at: 20.12, rate: 1, end: 2, mayWrap: true), 0.02)
        clock.reset(seconds: 0, at: 30)
        for i in 1...100 {
            _ = clock.accept(Double(i) * 0.09, at: 30 + Double(i) * 0.01, rate: 1, end: 3600)
        }
        XCTAssertLessThan(clock.seconds ?? 100, 1.2, "small biases cannot accumulate")
    }

    func testPreparedABClockRejectsCapturedSimulatorJumpsAndAFalseFirstPicture() {
        let a = 0.5, b = 3.5, tolerance = 0.5 / 12
        var clock = VLCRepeatClock()
        clock.reset(seconds: a, at: 0)
        func read(_ raw: Double, _ wall: Double) -> Double? {
            clock.accept(raw, at: wall, rate: 1, end: b, start: a, frameTolerance: tolerance)
        }
        // Actual failed simulator input: 0.835 -> 2.333 in 253ms.
        XCTAssertNil(read(1.833, 0.01))
        XCTAssertNil(read(0.153, 0.232))
        XCTAssertEqual(read(0.72, 0.22), 0.72)
        XCTAssertNil(read(2.333, 0.46))
        XCTAssertEqual(read(0.98, 0.48), 0.98)
        XCTAssertNil(read(b, 1.616))
        XCTAssertEqual(read(3.48, 2.98), 3.48)
        XCTAssertNil(read(0.5, 3.01), "a prepared decoder has no internal rewind")
        clock.reset(seconds: a, at: 3.01)
        XCTAssertNil(read(3.48, 3.02), "the outgoing decoder cannot stand in for the new pass")
        XCTAssertEqual(read(a + 0.04, 3.05), a + 0.04)
    }

    func testPreparedClockRecoversAfterDelayedSampleButNotOneJumpOrFrozenReading() {
        var clock = VLCRepeatClock()
        clock.reset(seconds: 0.5, at: 0)
        func read(_ seconds: Double, _ at: Double) -> Double? {
            clock.accept(seconds, at: at, rate: 1, end: 3.5, start: 0.5, frameTolerance: 0.5 / 12)
        }
        XCTAssertEqual(read(0.5, 0.01), 0.5)
        XCTAssertEqual(read(0.7, 0.50), 0.7)
        XCTAssertNil(read(1.05, 0.55), "one correction cannot move the thumb")
        XCTAssertNil(read(1.05, 0.57), "a duplicated timestamp is not progress")
        XCTAssertNil(read(2.3, 0.58), "not possible since the first physical picture")
        XCTAssertNil(read(1.10, 0.60), "the outlier invalidated the previous candidate")
        XCTAssertEqual(read(1.15, 0.65), 1.15, "two timely consecutive decoder samples restore the clock")
        XCTAssertEqual(read(1.2, 0.70), 1.2)
        XCTAssertNil(read(3.5, 1.70), "reacquisition cannot move the physical pass deadline")
        clock.reset(seconds: 0.5, at: 5)
        XCTAssertNil(read(1.25, 5.01), "a new pass does not inherit the preceding correction")
    }

    func testShortLocalRepeatRecoversCapturedStablePhaseLeadWithoutPublishingIt() throws {
        // audit29continuity4 repeat-24: preroll at relative t=4473ms.
        // Actual fresh front reports: 4525@109, 4574@159, 4625@210,
        // 4676@261. At 12 fps the strict half-frame tolerance is 41.7ms.
        let samples: [(at: Double, raw: Double)] = [
            (0.052, 0.109), (0.101, 0.159), (0.152, 0.210), (0.203, 0.261)
        ]
        let halfFrame = 0.5 / 12
        var fallback = VLCRepeatClock(), unchanged = VLCRepeatClock()
        fallback.reset(seconds: 0, at: 0)
        unchanged.reset(seconds: 0, at: 0)
        for (index, sample) in samples.enumerated() {
            let old = unchanged.accept(sample.raw, at: sample.at, rate: 1, end: 2, frameTolerance: halfFrame)
            XCTAssertNil(old, "the new evidence is opt-in; strict AB and other clocks retain their existing policy")
            let result = fallback.accept(sample.raw, at: sample.at, rate: 1, end: 2,
                                         frameTolerance: halfFrame, recoverSmallPhaseLead: true)
            if index == 0 {
                XCTAssertNil(result, "one out-of-bound sample cannot establish cadence")
                XCTAssertEqual(fallback.seconds, 0)
            } else {
                let published = try XCTUnwrap(result)
                XCTAssertEqual(published, sample.at, accuracy: 0.000001)
                XCTAssertLessThan(published, sample.raw, "do not publish the untrusted lead")
            }
        }
        // Continue the observed 50ms cadence through the last second. Even
        // after many samples the phase bound is immutable, not cumulative.
        for step in 1...33 {
            let at = samples.last!.at + Double(step) * 0.05
            let raw = samples.last!.raw + Double(step) * 0.05
            let published = try XCTUnwrap(fallback.accept(raw, at: at, rate: 1, end: 2,
                                                         frameTolerance: halfFrame, recoverSmallPhaseLead: true))
            XCTAssertEqual(published, at, accuracy: 0.000001)
            XCTAssertLessThanOrEqual(published, at + 0.000001)
        }
        XCTAssertGreaterThan(try XCTUnwrap(fallback.seconds), 1.8)
    }

    func testShortLocalPhaseLeadRecoveryRejectsCoarseFrozenAndDiscontinuousSamplesAcrossReset() throws {
        let halfFrame = 0.5 / 12
        var clock = VLCRepeatClock()
        clock.reset(seconds: 0, at: 10)
        func read(_ raw: Double, _ relative: Double) -> Double? {
            clock.accept(raw, at: 10 + relative, rate: 1, end: 2,
                         frameTolerance: halfFrame, recoverSmallPhaseLead: true)
        }
        // Separate captured coarse startup reports; 3s and 6137.689s are
        // also outside the 2s media. No wall-only progress may be invented.
        XCTAssertNil(read(1, 0.01))
        XCTAssertNil(read(2, 0.02))
        XCTAssertNil(read(3, 0.03))
        XCTAssertNil(read(6137.689, 0.04))
        XCTAssertEqual(clock.seconds, 0)
        XCTAssertNil(read(0.109, 0.052))
        XCTAssertNil(read(1, 0.064), "an impossible tick invalidates the candidate")
        XCTAssertNil(read(0.159, 0.101), "a new sample must establish its own pair")
        XCTAssertNil(read(0.159, 0.110), "a duplicated timestamp cannot establish cadence")
        XCTAssertEqual(clock.seconds, 0)
        XCTAssertNil(read(0.210, 0.152))
        XCTAssertEqual(try XCTUnwrap(read(0.261, 0.203)), 0.203, accuracy: 0.000001)
        XCTAssertNil(read(0.261, 0.214), "a frozen timestamp never advances the recovered clock")
        XCTAssertEqual(try XCTUnwrap(clock.seconds), 0.203, accuracy: 0.000001)
        XCTAssertNil(read(0.311, 0.253))
        XCTAssertNil(read(0.348, 0.265), "a bounded but too-fast delta is not real cadence")
        XCTAssertEqual(try XCTUnwrap(clock.seconds), 0.203, accuracy: 0.000001)
        XCTAssertNil(read(0.361, 0.303))
        // The controller drops a malformed callback before filtering; this
        // must invalidate the candidate without changing the accepted clock.
        clock.discardPhaseLeadCandidate()
        XCTAssertNil(read(0.411, 0.353))
        XCTAssertEqual(try XCTUnwrap(read(0.461, 0.403)), 0.403, accuracy: 0.000001)
        XCTAssertNil(read(0.400, 0.350), "an old report cannot retain a candidate")
        XCTAssertNil(read(0.511, 0.453))
        XCTAssertEqual(try XCTUnwrap(clock.seconds), 0.403, accuracy: 0.000001)
        clock.reset(seconds: 0, at: 20)
        XCTAssertNil(clock.accept(0.109, at: 20.052, rate: 1, end: 2,
                                  frameTolerance: halfFrame, recoverSmallPhaseLead: true))
        XCTAssertEqual(clock.seconds, 0, "seek/buffer/input reset invalidates the preceding evidence")
        XCTAssertEqual(try XCTUnwrap(clock.accept(0.159, at: 20.101, rate: 1, end: 2,
                                                 frameTolerance: halfFrame, recoverSmallPhaseLead: true)), 0.101, accuracy: 0.000001)
    }
    func testPreparedABMissedPromotionRecoversOnlyBoundedCadence() throws {
        // audit29-s7-vlc-ab-production AB-36: deadline t3824, front
        // promoted t3962, so the missed-position anchor is A + 138ms.
        // Captured fresh reports in original-file coordinates, rounded to
        // the trace's milliseconds (input origin A = 0.500):
        // t3964/raw183, t3982/raw202, t4030/raw250, t4080/raw300.
        let anchor = 0.638, start = 0.5, end = 3.5, halfFrame = 0.5 / 12
        let captured: [(at: Double, raw: Double)] = [
            (0.002, 0.683), (0.020, 0.702), (0.068, 0.750), (0.118, 0.800)
        ]
        var strict = VLCRepeatClock(), recovery = VLCRepeatClock()
        strict.reset(seconds: anchor, at: 0)
        recovery.reset(seconds: anchor, at: 0)
        func read(_ raw: Double, _ at: Double) -> Double? {
            recovery.accept(raw, at: at, rate: 1, end: end, start: start,
                            frameTolerance: halfFrame, recoverSmallPhaseLead: true)
        }
        for (index, sample) in captured.enumerated() {
            XCTAssertNil(strict.accept(sample.raw, at: sample.at, rate: 1, end: end, start: start,
                                       frameTolerance: halfFrame),
                         "existing strict prepared AB policy rejects this lead")
            XCTAssertEqual(strict.seconds, anchor)
            let result = read(sample.raw, sample.at)
            if index == 0 {
                XCTAssertNil(result, "a late promotion does not itself establish a new cadence")
                XCTAssertEqual(recovery.seconds, anchor)
            } else {
                let accepted = try XCTUnwrap(result)
                XCTAssertEqual(accepted, anchor + sample.at, accuracy: 0.000001)
                XCTAssertLessThan(accepted, sample.raw, "only physical phase, not the raw lead")
                XCTAssertLessThanOrEqual(accepted, end)
            }
        }

        // Synthetic regressions after the captured sequence. The repeated
        // sample stays in the phase-evidence window but has zero progression.
        XCTAssertNil(read(0.800, 0.119), "frozen native time invalidates the two-sample proof")
        XCTAssertEqual(try XCTUnwrap(recovery.seconds), 0.756, accuracy: 0.000001)
        XCTAssertNil(read(0.850, 0.168))
        XCTAssertEqual(try XCTUnwrap(read(0.900, 0.218)), 0.856, accuracy: 0.000001)
        XCTAssertNil(read(2.000, 0.219), "coarse jump is not phase evidence")
        XCTAssertEqual(try XCTUnwrap(recovery.seconds), 0.856, accuracy: 0.000001)
        XCTAssertNil(read(0.950, 0.268))
        XCTAssertEqual(try XCTUnwrap(read(1.000, 0.318)), 0.956, accuracy: 0.000001)

        // Extend the observed cadence, not the evidence from the actual cut.
        // Every bounded lead may recover phase but never publish the lead,
        // even close to B. An impossible sample past B is rejected.
        for step in 1...50 {
            let raw = 1.0 + Double(step) * 0.05
            let at = 0.318 + Double(step) * 0.05
            let accepted = try XCTUnwrap(read(raw, at))
            XCTAssertEqual(accepted, anchor + at, accuracy: 0.000001)
            XCTAssertLessThan(accepted, raw)
            XCTAssertLessThanOrEqual(accepted, end)
        }
        XCTAssertNil(read(3.501, 2.819))
        XCTAssertEqual(try XCTUnwrap(recovery.seconds), 3.456, accuracy: 0.000001)

        recovery.reset(seconds: anchor, at: 20)
        XCTAssertNil(read(0.683, 20.002))
        XCTAssertEqual(recovery.seconds, anchor, "reset cannot inherit the previous input's cadence")
        XCTAssertEqual(try XCTUnwrap(read(0.702, 20.020)), 0.658, accuracy: 0.000001)
    }
    func testNativeRepeatAcceptsLateFirstReportWithoutFalseEarlyWrap() {
        var clock = VLCRepeatClock()
        clock.reset(seconds: 1.82, at: 10)
        XCTAssertNil(clock.accept(0.15, at: 10.03, rate: 1, end: 2, mayWrap: true))
        XCTAssertEqual(clock.accept(0.15, at: 10.22, rate: 1, end: 2, mayWrap: true), 0.15)
        XCTAssertEqual(clock.accept(0.25, at: 10.32, rate: 1, end: 2, mayWrap: true), 0.25)
        clock.reset(seconds: 1.82, at: 20)
        XCTAssertNil(clock.accept(0.15, at: 20.22, rate: 1, end: 2, mayWrap: false))
        XCTAssertNil(clock.accept(1.1, at: 20.22, rate: 1, end: 2, mayWrap: true))
    }

    func testLoopbackRequestsRefuseTraversalAndParseRanges() {
        let token = "AbCdEfGhIjKlMnOpQrStUv01"
        func parse(_ target: String, _ headers: [String] = []) -> LoopbackHTTP.Parsed {
            LoopbackHTTP.parse(Array((["GET " + target + " HTTP/1.1"] + headers + ["", ""]).joined(separator: "\r\n").utf8))
        }
        guard case let .request(request, _) = parse("/\(token)/video/seg%20001.ts", ["Range: bytes=10-19"]) else { return XCTFail("valid request") }
        XCTAssertEqual(request.path, ["video", "seg 001.ts"]); XCTAssertEqual(request.range, .from(10, through: 19))
        for evil in ["..", "%2e%2e", "a%2Fb", "a%00", "a%5Cb"] {
            if case .request = parse("/\(token)/" + evil) { XCTFail("accepted \(evil)") }
        }
        XCTAssertEqual(LoopbackHTTP.slice(.suffix(5), size: 3), .partial(0, 2))
        XCTAssertEqual(LoopbackHTTP.slice(.from(3, through: nil), size: 3), .unsatisfiable)
    }

    func testSubtitlesInAllThreeFormats() throws {
        let srt = try SubtitleTrack.parse("1\n00:00:01,000 --> 00:00:02,000\n<b>Hi</b>\n")
        XCTAssertEqual(srt.text(at: 1.5), "Hi")
        let vtt = try SubtitleTrack.parse("WEBVTT\n\n00:01.000 --> 00:02.000 align:start\nYo &amp; you\n")
        XCTAssertEqual(vtt.text(at: 1.1), "Yo & you")
        let ass = try SubtitleTrack.parse("[Events]\nFormat: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text\nDialogue: 0,0:00:01.00,0:00:02.00,D,,0,0,0,,{\\i1}One\\Ntwo\n")
        XCTAssertEqual(ass.text(at: 1.5), "One\ntwo")
        XCTAssertNil(ass.text(at: 2))
    }

    func testEditTimeMapThroughTrimAndSpeed() throws {
        var edits = VideoEdits(); edits.trimStart = 10; edits.trimEnd = 30; edits.speed = 2
        let map = try XCTUnwrap(EditTimeMap(edits: edits, duration: 60))
        XCTAssertEqual(map.duration, 10)
        XCTAssertEqual(map.edited(fromSource: 20), 5); XCTAssertEqual(map.source(fromEdited: 5), 20)
        XCTAssertEqual(map.edited(fromSource: 0), 0); XCTAssertEqual(map.source(fromEdited: 99), 30)
        edits.trimEnd = 5; XCTAssertNil(EditTimeMap(edits: edits, duration: 60))
    }

    func testLoopTapsAndSwipe() throws {
        var loop = ABLoop.next(nil, at: 5, duration: 60)
        loop = ABLoop.next(loop, at: 3, duration: 60)
        XCTAssertEqual(loop, ABLoop(start: 3, end: 5))
        XCTAssertEqual(LoopTiming.target(5.01, start: 3, end: 5, full: false), 3, "a seek past B lands at A")
        XCTAssertEqual(LoopTiming.target(4, start: 3, end: 5, full: false), 4)
        XCTAssertEqual(loop?.placing(end: 3.05, duration: 60), ABLoop(start: 3, end: 3 + ABLoop.minimumLength), "B stops short of A")
        XCTAssertEqual(LoopTiming.turnDelay(end: 5, reported: 4.8, age: 0.05, rate: 1) ?? -1, 0.12, accuracy: 1e-9)
        XCTAssertEqual(LoopTiming.turnDelay(end: 5, reported: 3, age: 0, rate: 1) ?? -1, 1.97, accuracy: 0.0001, "a far end is timed from the report at hand")
        XCTAssertEqual(LoopTiming.target(59.99, start: 0, end: 60, full: true), 0, "the very end of a repeating item is its start")
        let line = try XCTUnwrap(LoopTimeline(start: 3, end: 5))
        XCTAssertEqual(line.media(at: 4), 4); XCTAssertEqual(line.media(at: 5), 3); XCTAssertEqual(line.media(at: 8.5), 4.5, accuracy: 1e-9)
        XCTAssertEqual(line.pass(at: 4), 0); XCTAssertEqual(line.pass(at: 5.1), 1); XCTAssertEqual(line.repeats, LoopTimeline.maxRepeats)
        XCTAssertEqual(LoopTimeline(start: 0, end: 2, quick: true)?.repeats, LoopTimeline.quickRepeats, "a quick timeline opens at once")
        XCTAssertEqual(LoopTimeline(start: 0, end: 600)?.repeats, 2)
        XCTAssertNil(LoopTimeline(start: 3, end: 3.1), "shorter than a loop")
        let taking = try XCTUnwrap(LoopTimeline(start: 3, end: 5, lead: 4.5))
        XCTAssertEqual(taking.media(at: 0), 4.5); XCTAssertEqual(taking.media(at: 0.5), 3); XCTAssertEqual(taking.time(of: 4.6) ?? -1, 0.1, accuracy: 1e-9)
        XCTAssertEqual(taking.time(of: 3.5) ?? -1, 1, accuracy: 1e-9, "before the copy's start, inside the loop: in its first pass")
        XCTAssertNil(taking.time(of: 1), "before the loop and the copy's start")
        XCTAssertEqual(LoopTimeline(start: 3, end: 5, lead: 5)?.lead, 3, "taking over at B begins with a pass")
        XCTAssertNil(ABLoop.next(loop, at: 9, duration: 60))
        var taps = TapSeekAccumulator()
        _ = taps.tap(direction: 1, at: 0); _ = taps.tap(direction: 1, at: 0.3)
        XCTAssertEqual(taps.total, 20)
        XCTAssertEqual(SwipeSeek.direction(x: 2, y: 10), .pending)
        for sign in [-1.0, 1.0] {
            XCTAssertEqual(SwipeSeek.direction(x: sign * 30, y: 40), .seek)
            XCTAssertEqual(SwipeSeek.direction(x: 10, y: sign * 20), .seek)
            XCTAssertEqual(SwipeSeek.direction(x: 10, y: sign * 21), .pull)
            XCTAssertEqual(SwipeSeek.direction(x: sign * 12, y: 0), .seek)
        }
        XCTAssertEqual(SwipeSeek.moved(50, by: 500, width: 1000, duration: 60, rate: 1), 60)
        XCTAssertEqual(SwipeSeek.moved(50, by: -500, width: 1000, duration: 60, rate: 0.1), 47, accuracy: 0.0001)
    }

    func testEnormousForwardAndBackwardTimelineRejectsOverflowingTotal() throws {
        let huge = Double(Int64.max) / Double(LoopTimeline.timescale) / 5
        XCTAssertNil(LoopTimeline(start: 0, end: huge, back: 1...(huge - 1)))
        let forward = try XCTUnwrap(LoopTimeline(start: 0, end: huge))
        XCTAssertTrue(forward.total.isFinite)
        for fraction in [0.99, 1, 1.01] {
            let time = Double(Int64.max) / Double(LoopTimeline.timescale) * fraction
            XCTAssertTrue(forward.media(at: time).isFinite)
        }
    }

    func testResumeBookAndSmartRules() throws {
        var book = ResumeBook(), now = Date()
        XCTAssertFalse(book.record(key: "a.mp4", name: "a", position: 30, duration: 3000, now: now))
        XCTAssertTrue(book.record(key: "a.mp4", name: "a", position: 300, duration: 3000, now: now))
        book.relocate(from: "a.mp4", to: "b.mp4"); XCTAssertEqual(book.position(for: "b.mp4"), 300)
        now = now.addingTimeInterval(1)
        XCTAssertTrue(book.record(key: "b.mp4", name: "b", position: 2990, duration: 3000, now: now))
        XCTAssertNil(book.position(for: "b.mp4"))
        var rules = SmartRules(); rules.kinds = ["video"]; rules.folder = "Movies"; rules.sort = .name
        let items = [SmartCandidate(name: "B", kind: "video", ancestors: ["Movies"], modified: now, size: 1),
                     SmartCandidate(name: "A", kind: "video", ancestors: ["Movies", "Movies/Old"], modified: now, size: 1),
                     SmartCandidate(name: "C", kind: "audio", ancestors: ["Movies"], modified: now, size: 1)]
        XCTAssertEqual(SmartPlaylistEngine.evaluate(rules, candidates: items, now: now, entropy: 0), [1, 0])
        rules.includeSubfolders = false
        XCTAssertEqual(SmartPlaylistEngine.evaluate(rules, candidates: items, now: now, entropy: 0), [0])
        var list = FileAlbum(name: "Smart", rules: rules); try FileAlbum.validate([list], privateMode: false)
        list.entries = [PlaylistReference(path: "x.mp4")]
        XCTAssertThrowsError(try FileAlbum.validate([list], privateMode: false), "smart playlists have no fixed entries")
    }
}
