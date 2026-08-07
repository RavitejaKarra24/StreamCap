import Carbon.HIToolbox
import XCTest
@testable import StreamCap

/// Coordinate conversion and output sizing.
///
/// The failure these guard against is the one the README calls out: Core Graphics is
/// top-left origin measured from the primary display, AppKit is bottom-left. Mixing
/// them works by accident on a single-display Mac and silently crops or misplaces
/// content on every other layout, which is exactly the kind of bug nobody notices
/// until someone else reports it.
final class CaptureRegionTests: XCTestCase {
    private let primary = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    /// A second display to the left of the primary, so global x is negative.
    private let leftOfPrimary = CGRect(x: -2560, y: 0, width: 2560, height: 1440)

    func testSourceRectOnPrimaryDisplay() {
        let region = CaptureRegion(
            displayID: 1,
            appKitFrame: CGRect(x: 100, y: 200, width: 800, height: 600)
        )
        // The region's top edge sits at AppKit y = 800; the display is 1080 tall, so
        // it is 280 points below the top.
        XCTAssertEqual(
            region.sourceRect(displayAppKitFrame: primary),
            CGRect(x: 100, y: 280, width: 800, height: 600)
        )
    }

    func testSourceRectStripsGlobalOffsetOnSecondaryDisplay() {
        let region = CaptureRegion(
            displayID: 2,
            appKitFrame: CGRect(x: -2000, y: 200, width: 800, height: 600)
        )
        // Passing the stored rect straight to ScreenCaptureKit would leave x at -2000.
        XCTAssertEqual(
            region.sourceRect(displayAppKitFrame: leftOfPrimary),
            CGRect(x: 560, y: 640, width: 800, height: 600)
        )
    }

    func testSourceRectHandlesDisplayAbovePrimary() {
        let above = CGRect(x: 0, y: 1080, width: 1920, height: 1080)
        let region = CaptureRegion(
            displayID: 3,
            appKitFrame: CGRect(x: 60, y: 1500, width: 400, height: 300)
        )
        // Offset and y-flip apply at once: top edge at global 1800, display top 2160.
        XCTAssertEqual(
            region.sourceRect(displayAppKitFrame: above),
            CGRect(x: 60, y: 360, width: 400, height: 300)
        )
    }

    func testRegionFlushToTopLeftLandsAtOrigin() {
        let region = CaptureRegion(
            displayID: 2,
            appKitFrame: CGRect(x: -2560, y: 1040, width: 500, height: 400)
        )
        XCTAssertEqual(
            region.sourceRect(displayAppKitFrame: leftOfPrimary),
            CGRect(x: 0, y: 0, width: 500, height: 400)
        )
    }

    func testPixelSizeScalesForRetina() {
        let region = CaptureRegion(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 800, height: 600)
        )
        XCTAssertEqual(region.pixelSize(scale: 1).width, 800)
        XCTAssertEqual(region.pixelSize(scale: 2).width, 1600)
        XCTAssertEqual(region.pixelSize(scale: 2).height, 1200)
    }

    func testPixelSizeClampsNonsenseScale() {
        let region = CaptureRegion(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 800, height: 600)
        )
        // A zero scale would otherwise hand the encoder a zero-sized input.
        XCTAssertEqual(region.pixelSize(scale: 0).width, 800)
    }

    func testSliverIsNotUsable() {
        let sliver = CaptureRegion(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 10, height: 400)
        )
        XCTAssertFalse(sliver.isUsable)
    }

    func testNormalRegionIsUsable() {
        let region = CaptureRegion(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 400, height: 300)
        )
        XCTAssertTrue(region.isUsable)
    }
}

final class CaptureQualityTests: XCTestCase {
    func testNativeKeepsSourcePixels() {
        let size = CaptureQuality.native.outputSize(nativeWidth: 3840, nativeHeight: 2160)
        XCTAssertEqual(size.width, 3840)
        XCTAssertEqual(size.height, 2160)
    }

    func testCapAppliesToLongEdgeAndPreservesAspect() {
        let size = CaptureQuality.high.outputSize(nativeWidth: 3840, nativeHeight: 2160)
        XCTAssertEqual(size.width, 1920)
        XCTAssertEqual(size.height, 1080)
    }

    func testUpscalingNeverHappens() {
        // A 720p source at the 2160p preset stays 720p rather than being blown up.
        let size = CaptureQuality.uhd.outputSize(nativeWidth: 1280, nativeHeight: 720)
        XCTAssertEqual(size.width, 1280)
        XCTAssertEqual(size.height, 720)
    }

    func testDimensionsAreAlwaysEven() {
        // H.264 rejects odd dimensions, and a portrait or oddly-sized window is the
        // usual way one sneaks in.
        for quality in CaptureQuality.allCases {
            let size = quality.outputSize(nativeWidth: 1001, nativeHeight: 777)
            XCTAssertEqual(size.width % 2, 0, "\(quality.rawValue) produced an odd width")
            XCTAssertEqual(size.height % 2, 0, "\(quality.rawValue) produced an odd height")
        }
    }

    func testPortraitSourceCapsOnHeight() {
        let size = CaptureQuality.high.outputSize(nativeWidth: 1080, nativeHeight: 3840)
        XCTAssertEqual(size.height, 1920)
        XCTAssertEqual(size.width, 540)
    }
}

final class HotKeyBindingTests: XCTestCase {
    func testBindingWithoutCommandOrControlIsRejected() {
        // A bare or shift-only combination would swallow ordinary typing everywhere,
        // because Carbon hot keys are process-wide.
        let shiftOnly = HotKeyBinding(keyCode: 15, modifiers: UInt32(shiftKey))
        XCTAssertFalse(shiftOnly.isValid)
    }

    func testRoundTripThroughStorage() {
        let binding = HotKeyBinding(keyCode: 15, modifiers: UInt32(controlKey | cmdKey))
        let restored = HotKeyBinding(storageString: binding.storageString)
        XCTAssertEqual(restored, binding)
    }

    func testInvalidStorageIsRejectedRatherThanGuessed() {
        XCTAssertNil(HotKeyBinding(storageString: "garbage"))
        XCTAssertNil(HotKeyBinding(storageString: "1:2:3"))
        // Valid shape, but a combination that would be unsafe to register.
        XCTAssertNil(HotKeyBinding(storageString: "0:15"))
    }

    func testDisplayNameUsesStandardModifierOrder() {
        let binding = HotKeyBinding(
            keyCode: 15,
            modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey)
        )
        XCTAssertEqual(binding.displayName, "⌃⌥⇧⌘R")
    }

    func testDefaultsAreValid() {
        for action in GlobalHotKeyCenter.Action.allCases {
            XCTAssertTrue(action.defaultBinding.isValid, "\(action) has an unusable default")
        }
    }
}

final class CameraLayoutTests: XCTestCase {
    private let content = CGRect(x: 100, y: 200, width: 1000, height: 800)
    private let tile = CGSize(width: 200, height: 200)

    func testFloatingHasNoComputedOrigin() {
        XCTAssertNil(CameraLayout.floating.origin(for: tile, in: content))
    }

    func testCornersLandInsideTheContent() {
        for layout in CameraLayout.allCases where layout.isPinned {
            guard let origin = layout.origin(for: tile, in: content) else {
                XCTFail("\(layout.rawValue) produced no origin")
                continue
            }
            let frame = CGRect(origin: origin, size: tile)
            XCTAssertTrue(
                content.contains(frame),
                "\(layout.rawValue) placed the tile outside the recorded area"
            )
        }
    }

    func testInsetShrinksSoTheTileStillFitsATinyTarget() {
        // A region barely larger than the tile must not push it outside.
        let tight = CGRect(x: 0, y: 0, width: 220, height: 220)
        for layout in CameraLayout.allCases where layout.isPinned {
            guard let origin = layout.origin(for: tile, in: tight) else { continue }
            let frame = CGRect(origin: origin, size: tile)
            XCTAssertTrue(tight.contains(frame), "\(layout.rawValue) overflowed a tight target")
        }
    }
}
