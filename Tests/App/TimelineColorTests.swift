import XCTest
import UIKit
@testable import FileManager

/// The colors of the player's timeline over a film.
@MainActor final class TimelineColorTests: XCTestCase {
    /// How light a color is over a picture of the given lightness.
    private func shown(_ color: CGColor?, over picture: CGFloat) throws -> CGFloat {
        var white: CGFloat = 0, alpha: CGFloat = 0
        XCTAssertTrue(UIColor(cgColor: try XCTUnwrap(color)).getWhite(&white, alpha: &alpha))
        return white * alpha + picture * (1 - alpha)
    }

    /// The played part is told from the rest over a white, a gray and a black film, also with Increase Contrast.
    func testTheTimelineIsReadableOverAnyPicture() throws {
        for contrast in [UIAccessibilityContrast.normal, .high] {
            let slider = PrecisionSlider(frame: CGRect(x: 0, y: 0, width: 300, height: 44))
            slider.traitOverrides.accessibilityContrast = contrast
            slider.overPicture = true
            slider.setPosition(seconds: 50, duration: 100, rate: 0)
            slider.layoutIfNeeded(); slider.updateTraitsIfNeeded()
            let layers = try XCTUnwrap(slider.layer.sublayers), track = layers[1], played = layers[3]
            XCTAssertEqual(played.frame.width, track.frame.width / 2, accuracy: 1)
            for picture in [0.0, 0.5, 1.0] as [CGFloat] {
                let rest = try shown(track.backgroundColor, over: picture), done = try shown(played.backgroundColor, over: rest)
                XCTAssertEqual(done, 1, accuracy: 0.01)
                XCTAssertGreaterThan(done - rest, contrast == .high ? 0.8 : 0.45, "over \(picture)")
            }
        }
        // Music keeps the accent.
        let music = PrecisionSlider(frame: CGRect(x: 0, y: 0, width: 300, height: 44))
        XCTAssertEqual(music.layer.sublayers?[3].backgroundColor, music.tintColor.resolvedColor(with: music.traitCollection).cgColor)
    }
}
