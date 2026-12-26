import XCTest
@testable import FileManagerCore

final class PlaybackBoundsTests: XCTestCase {
    func testMalformedLongSubtitleNumbersAreRejectedBeforeIntegerOverflow() throws {
        for width in 7...64 {
            let digits = String(repeating: "9", count: width)
            for time in [digits, digits + ":01", "00:" + digits, "00:04:" + digits] {
                XCTAssertNil(SubtitleTrack.timestamp(time[...].utf8, alone: true))
            }
        }
        XCTAssertEqual(SubtitleTrack.timestamp("01:02:03.456"[...].utf8, alone: true), 3723.456)
    }
    func testSoftLimiterIsFiniteAndSymmetricEvenAtMaximumInputAmplitude() {
        for value in [Float(0.8), 0.81, 1, 10, 100_000, Float.greatestFiniteMagnitude] {
            XCTAssertTrue(SoundShaper.limited(value).isFinite)
            XCTAssertLessThanOrEqual(abs(SoundShaper.limited(value)), 1)
            XCTAssertEqual(SoundShaper.limited(-value), -SoundShaper.limited(value))
        }
    }

    func testLiveMotionBoundsUntrustedFrameCountsWithoutLosingTheTurn() {
        let safe = LiveTiming(count: LiveFramePlan.maximumFrames, interval: 0.1, motion: .init(backAndForth: true))
        let extreme = LiveTiming(count: .max, interval: 0.1, motion: .init(backAndForth: true))
        XCTAssertEqual(safe, extreme)
        XCTAssertEqual(extreme.frame(at: .max), safe.frame(at: .max))
        XCTAssertTrue(LiveTiming(count: 2, interval: .greatestFiniteMagnitude, motion: .init(speed: .half)).hold.isFinite)
        XCTAssertEqual(LiveTiming(count: .min, interval: .nan).frame(at: .max), 0)
    }
    func testQueueWarmupAndCountdownTrackActualWallClockAtSlowSpeed() {
        for rate in [0.10, 0.11, 0.19, 0.24, 0.25, 0.5, 1, 2, 4] {
            XCTAssertEqual(PlaybackSpeed.remaining(duration: 200, position: 198.5, rate: rate),
                           1.5 / rate, accuracy: 1e-8)
        }
        XCTAssertTrue(PlaybackSpeed.remaining(duration: 0, position: 0, rate: 1).isInfinite)
        XCTAssertEqual(PlaybackSpeed.remaining(duration: 4, position: 4.1, rate: 0.1), 0)
    }

    func testTimerJitterDoesNotPreventLearningDecoderStartDelay() {
        for fps in [24.0, 30.7, 60, 120] {
            for rate in [0.1, 0.5, 1, 2, 4] {
                XCTAssertFalse(LoopTiming.missedHandoff(lateness: 0.0008, fps: fps, rate: rate))
                XCTAssertTrue(LoopTiming.missedHandoff(lateness: 0.12, fps: fps, rate: rate))
            }
        }
        XCTAssertFalse(LoopTiming.missedHandoff(lateness: 0.012, fps: 30, rate: 1))
        XCTAssertTrue(LoopTiming.missedHandoff(lateness: 0.012, fps: 60, rate: 1))
    }

    func testExtremeRoomAndRuntimeMetadataNeverTrap() throws {
        let windows = try XCTUnwrap(BackwardWindows(from: 0, to: 2, fps: 30, room: .max))
        XCTAssertEqual(windows.next, 0..<Int64(LoopTimeline.timescale) * 2)
        let plan = try XCTUnwrap(BackwardPlan(seconds: 1e17, width: 2, height: 2, fps: 1, room: .max))
        XCTAssertEqual(plan.bytes, Int.max)
    }

    func testOversizedAndHDREstimatesDoNotForceFourFramesOrOverflow() {
        XCTAssertNil(BackwardPlan.decodedFrames(width: .max, height: .max, hdr: true, room: .max))
        XCTAssertNil(BackwardPlan.decodedFrames(width: 0, height: 720, hdr: false, room: 1))
        XCTAssertNil(BackwardPlan.decodedFrames(width: 7680, height: 4320, hdr: true, room: 64 * 1_048_576))
        XCTAssertEqual(BackwardPlan.decodedFrames(width: 3840, height: 2160, hdr: true, room: 64 * 1_048_576), 2)
        XCTAssertEqual(BackwardPlan.decodedFrames(width: 3, height: 3, hdr: false, room: 17), 1)
        XCTAssertNil(BackwardPlan.decodedFrames(width: 3, height: 3, hdr: false, room: 16))
        XCTAssertEqual(BackwardPlan.decodedFrames(width: 16, height: 16, hdr: false, room: .max), 240)
    }
}
