import XCTest
@testable import StreamCap

/// The auto-zoom planner.
///
/// This is the whole reason the effect cannot be produced live: a zoom has to start
/// easing in *before* the click that motivates it, which needs a timeline that only
/// exists once recording has finished. These check that the plan is well-formed for
/// the awkward cases — overlapping clicks, clicks at the frame edge, an empty track.
final class ZoomPlanTests: XCTestCase {
    private func click(_ t: Double, _ x: Double = 0.5, _ y: Double = 0.5) -> CursorTrackFile.Click {
        CursorTrackFile.Click(t: t, x: x, y: y, kind: .left)
    }

    func testEmptyTrackProducesNoZoom() {
        let plan = ZoomPlan.build(clicks: [], duration: 10)
        XCTAssertTrue(plan.segments.isEmpty)
        XCTAssertEqual(plan.state(at: 5).scale, 1)
    }

    func testZoomBeginsBeforeTheClick() {
        // The defining behaviour: at the moment of the click the zoom is already fully
        // in, which is only possible because the planner can see the future.
        let plan = ZoomPlan.build(clicks: [click(5)], duration: 10)
        let segment = try? XCTUnwrap(plan.segments.first)
        XCTAssertNotNil(segment)
        XCTAssertLessThan(plan.segments[0].start, 5)
        XCTAssertEqual(plan.state(at: 5).scale, ZoomPlan.defaultScale, accuracy: 0.01)
    }

    func testScaleIsOneOutsideEverySegment() {
        let plan = ZoomPlan.build(clicks: [click(5)], duration: 20)
        XCTAssertEqual(plan.state(at: 0).scale, 1)
        XCTAssertEqual(plan.state(at: 19).scale, 1)
    }

    func testRampIsContinuousAtBothEnds() {
        // A discontinuity here is a visible snap in the output.
        let plan = ZoomPlan.build(clicks: [click(5)], duration: 20)
        let segment = plan.segments[0]
        XCTAssertEqual(plan.state(at: segment.start).scale, 1, accuracy: 0.001)
        XCTAssertEqual(plan.state(at: segment.end).scale, 1, accuracy: 0.001)
    }

    func testNearbyClicksMergeIntoOneZoom() {
        // Double-clicks and drag handles should not zoom out and back in between them.
        let plan = ZoomPlan.build(clicks: [click(5), click(5.3), click(5.6)], duration: 20)
        XCTAssertEqual(plan.segments.count, 1)
    }

    func testDistantClicksStaySeparate() {
        let plan = ZoomPlan.build(clicks: [click(2), click(12)], duration: 20)
        XCTAssertEqual(plan.segments.count, 2)
    }

    func testSegmentsNeverOverlap() {
        let clicks = (0..<40).map { click(Double($0) * 0.7, 0.3, 0.7) }
        let plan = ZoomPlan.build(clicks: clicks, duration: 40)
        for pair in zip(plan.segments, plan.segments.dropFirst()) {
            XCTAssertLessThanOrEqual(
                pair.0.end, pair.1.start,
                "overlapping segments make state(at:) order-dependent"
            )
        }
    }

    func testSegmentsStayInsideTheRecording() {
        let plan = ZoomPlan.build(clicks: [click(0.1), click(9.9)], duration: 10)
        for segment in plan.segments {
            XCTAssertGreaterThanOrEqual(segment.start, 0)
            XCTAssertLessThanOrEqual(segment.end, 10)
        }
    }

    func testRampsNeverExceedHalfTheSegment() {
        // Otherwise a short segment ramps in and out past its own midpoint and the
        // eased scale becomes discontinuous.
        let plan = ZoomPlan.build(clicks: [click(5)], duration: 10, hold: 0.2, ramp: 3)
        for segment in plan.segments {
            let length = segment.end - segment.start
            XCTAssertLessThanOrEqual(segment.rampIn, length / 2 + 0.001)
            XCTAssertLessThanOrEqual(segment.rampOut, length / 2 + 0.001)
        }
    }

    func testUnsortedClicksAreHandled() {
        let plan = ZoomPlan.build(clicks: [click(12), click(2)], duration: 20)
        XCTAssertEqual(plan.segments.count, 2)
        XCTAssertLessThan(plan.segments[0].start, plan.segments[1].start)
    }

    // MARK: sourceRect

    func testSourceRectIsFullFrameWhenNotZoomed() {
        XCTAssertEqual(
            ZoomPlan.sourceRect(scale: 1, focus: CGPoint(x: 0.5, y: 0.5)),
            CGRect(x: 0, y: 0, width: 1, height: 1)
        )
    }

    func testSourceRectStaysInsideTheFrameAtEveryCorner() {
        // A click in a corner must zoom as far as it can and stop, not sample past the
        // edge and render a band of empty pixels.
        let corners = [
            CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 0),
            CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 1),
        ]
        for scale in [1.2, 1.6, 2.0, 2.5] {
            for focus in corners {
                let rect = ZoomPlan.sourceRect(scale: scale, focus: focus)
                XCTAssertGreaterThanOrEqual(rect.minX, -0.0001, "left edge escaped at \(scale) \(focus)")
                XCTAssertGreaterThanOrEqual(rect.minY, -0.0001, "top edge escaped at \(scale) \(focus)")
                XCTAssertLessThanOrEqual(rect.maxX, 1.0001, "right edge escaped at \(scale) \(focus)")
                XCTAssertLessThanOrEqual(rect.maxY, 1.0001, "bottom edge escaped at \(scale) \(focus)")
            }
        }
    }

    func testSourceRectShrinksWithScale() {
        let wide = ZoomPlan.sourceRect(scale: 1.25, focus: CGPoint(x: 0.5, y: 0.5))
        let tight = ZoomPlan.sourceRect(scale: 2.5, focus: CGPoint(x: 0.5, y: 0.5))
        XCTAssertLessThan(tight.width, wide.width)
        XCTAssertEqual(tight.width, 0.4, accuracy: 0.001)
    }

    // MARK: smoothstep

    func testSmoothstepEndpointsAndClamping() {
        XCTAssertEqual(ZoomPlan.smoothstep(0), 0)
        XCTAssertEqual(ZoomPlan.smoothstep(1), 1)
        XCTAssertEqual(ZoomPlan.smoothstep(0.5), 0.5, accuracy: 0.0001)
        XCTAssertEqual(ZoomPlan.smoothstep(-5), 0)
        XCTAssertEqual(ZoomPlan.smoothstep(5), 1)
    }

    func testSmoothstepIsMonotonic() {
        var previous = -1.0
        for step in 0...100 {
            let value = ZoomPlan.smoothstep(Double(step) / 100)
            XCTAssertGreaterThanOrEqual(value, previous)
            previous = value
        }
    }

    func testVeryShortSegmentRampsStayContinuous() {
        let plan = ZoomPlan.build(
            clicks: [CursorTrackFile.Click(t: 0.04, x: 0.5, y: 0.5, kind: .left)],
            duration: 0.08,
            scale: 2.0,
            hold: 0.04,
            ramp: 0.45
        )
        XCTAssertEqual(plan.segments.count, 1)
        let seg = plan.segments[0]
        XCTAssertLessThanOrEqual(seg.rampIn + seg.rampOut, seg.end - seg.start + 1e-9)
        let mid = (seg.start + seg.end) / 2
        let justBefore = plan.state(at: mid - 0.0005).scale
        let justAfter = plan.state(at: mid + 0.0005).scale
        XCTAssertEqual(justBefore, justAfter, accuracy: 0.02)
    }

    func testLargeRampDoesNotProduceOverlappingSegments() {
        // When ramp > mergeWindow, clicks whose ramp-in overlaps the previous segment
        // must merge instead of producing overlapping segments.
        let plan = ZoomPlan.build(
            clicks: [
                CursorTrackFile.Click(t: 2.0, x: 0.3, y: 0.3, kind: .left),
                CursorTrackFile.Click(t: 5.0, x: 0.7, y: 0.7, kind: .left),
            ],
            duration: 10,
            scale: 1.6,
            hold: 1.6,
            ramp: 1.8
        )
        for pair in zip(plan.segments, plan.segments.dropFirst()) {
            XCTAssertLessThanOrEqual(pair.0.end, pair.1.start)
        }
    }
}

final class PolishSettingsTests: XCTestCase {
    func testDisabledIsANoOpSoNoRenderIsStarted() {
        XCTAssertTrue(PolishSettings.disabled.isNoOp)
        XCTAssertFalse(PolishSettings.disabled.changesVideo)
    }

    func testCinematicChangesVideo() {
        XCTAssertTrue(PolishSettings.cinematic.changesVideo)
        XCTAssertFalse(PolishSettings.cinematic.isNoOp)
    }

    func testSpeedAloneStillCountsAsWork() {
        var settings = PolishSettings.disabled
        settings.speed = 2
        XCTAssertTrue(settings.changesTiming)
        XCTAssertFalse(settings.isNoOp)
    }
}
