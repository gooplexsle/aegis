import XCTest
import PetCore
@testable import PetUI

final class EdgeHidingTests: XCTestCase {
    private let screen = PetEdgeScreen(id: "main", visibleFrame: CGRect(x: 0, y: 40, width: 1440, height: 840))
    private let size = CGSize(width: 260, height: 260)

    private func dock(_ x: CGFloat, _ y: CGFloat, scale: CGFloat = 1) throws -> PetEdgeDock {
        try XCTUnwrap(PetEdgeGeometry.dock(for: CGRect(x: x, y: y, width: 260 * scale, height: 260 * scale),
                                         scale: scale, in: screen))
    }

    func testEachEdgeUsesExistingPetMargins() throws {
        let examples: [(CGPoint, PetScreenEdge, CGPoint)] = [
            (CGPoint(x: -40, y: 300), .left, CGPoint(x: -60, y: 300)),
            (CGPoint(x: 1220, y: 300), .right, CGPoint(x: 1240, y: 300)),
            (CGPoint(x: 500, y: 35), .bottom, CGPoint(x: 500, y: 18)),
            (CGPoint(x: 500, y: 600), .top, CGPoint(x: 500, y: 620))
        ]
        for (origin, edge, expectedOrigin) in examples {
            let result = try dock(origin.x, origin.y)
            XCTAssertEqual(result.edge, edge)
            XCTAssertEqual(result.expandedFrame.origin, expectedOrigin)
            XCTAssertEqual(result.expandedFrame.size, size)
        }
    }

    func testInteriorDoesNotDockAndThresholdIsInclusive() throws {
        XCTAssertNil(PetEdgeGeometry.dock(for: CGRect(x: 400, y: 300, width: 260, height: 260), scale: 1, in: screen))
        XCTAssertEqual(try dock(-32, 300).edge, .left)
        XCTAssertNil(PetEdgeGeometry.dock(for: CGRect(x: -31, y: 300, width: 260, height: 260), scale: 1, in: screen))
    }

    func testRestoredDockRecognizesExactSavedFramesOnEveryEdge() throws {
        let examples: [(CGRect, PetScreenEdge, CGPoint)] = [
            (CGRect(x: -60, y: 300, width: 260, height: 260), .left, CGPoint(x: -60, y: 300)),
            (CGRect(x: 1240, y: 300, width: 260, height: 260), .right, CGPoint(x: 1240, y: 300)),
            (CGRect(x: 500, y: 18, width: 260, height: 260), .bottom, CGPoint(x: 500, y: 18)),
            (CGRect(x: 500, y: 620, width: 260, height: 260), .top, CGPoint(x: 500, y: 620))
        ]

        for (frame, expectedEdge, expectedOrigin) in examples {
            let restored = try XCTUnwrap(
                PetEdgeGeometry.restoredDock(for: frame, scale: 1, among: [screen])
            )
            XCTAssertEqual(restored.screenID, screen.id)
            XCTAssertEqual(restored.edge, expectedEdge)
            XCTAssertEqual(restored.expandedFrame.origin, expectedOrigin)
        }
    }

    func testRestoredDockRejectsDefaultRightPlacementAndNonEdgeFrame() {
        // The normal startup position is 24 pt in from the right dock origin.
        let defaultRight = CGRect(x: 1216, y: 300, width: 260, height: 260)
        XCTAssertNil(PetEdgeGeometry.restoredDock(for: defaultRight, scale: 1, among: [screen]))

        let interior = CGRect(x: 400, y: 300, width: 260, height: 260)
        XCTAssertNil(PetEdgeGeometry.restoredDock(for: interior, scale: 1, among: [screen]))
    }

    func testCornerChoosesOnlyNearestEdge() throws {
        let result = try dock(-45, 600)
        XCTAssertEqual(result.edge, .left)
        XCTAssertEqual(result.expandedFrame.origin, CGPoint(x: -60, y: 600))
    }

    func testAvatarHandleStaysInsideScreenAtEveryEdge() throws {
        for edge in PetScreenEdge.allCases {
            let dock = PetEdgeDock(screenID: screen.id, edge: edge,
                                   expandedFrame: CGRect(x: -60, y: 18, width: 260, height: 260))
            let handle = PetEdgeGeometry.handleFrame(for: dock, in: screen)
            XCTAssertTrue(screen.visibleFrame.contains(handle), "\(edge): \(handle)")
            XCTAssertEqual(handle.size, CGSize(width: 44, height: 44))
            switch edge {
            case .left:
                XCTAssertEqual(handle.minX, screen.visibleFrame.minX)
                XCTAssertEqual(handle.midY, dock.expandedFrame.midY)
            case .right:
                XCTAssertEqual(handle.maxX, screen.visibleFrame.maxX)
                XCTAssertEqual(handle.midY, dock.expandedFrame.midY)
            case .bottom:
                XCTAssertEqual(handle.minY, screen.visibleFrame.minY)
                XCTAssertEqual(handle.midX, dock.expandedFrame.midX)
            case .top:
                XCTAssertEqual(handle.maxY, screen.visibleFrame.maxY)
                XCTAssertEqual(handle.midX, dock.expandedFrame.midX)
            }
        }
    }

    func testRevealedCanvasFitsWithinScreenWithMessageNotifications() {
        for edge in PetScreenEdge.allCases {
            let dock = PetEdgeDock(screenID: screen.id, edge: edge,
                                   expandedFrame: CGRect(x: -60, y: 18, width: 260, height: 260))
            let revealed = PetEdgeGeometry.revealedFrame(for: dock, in: screen)
            XCTAssertTrue(screen.visibleFrame.contains(revealed))
            XCTAssertEqual(revealed.size, size)
        }
    }

    func testScreenSelectionUsesVisibleOverlapAcrossNegativeCoordinates() throws {
        let left = PetEdgeScreen(id: "left", visibleFrame: CGRect(x: -1920, y: -180, width: 1920, height: 1080))
        let screens = [left, screen]
        XCTAssertEqual(PetEdgeGeometry.screen(for: CGRect(x: -200, y: 300, width: 260, height: 260), among: screens)?.id, "left")
        XCTAssertEqual(PetEdgeGeometry.screen(for: CGRect(x: -30, y: 300, width: 260, height: 260), among: screens)?.id, "main")
        XCTAssertEqual(PetEdgeGeometry.screen(for: CGRect(x: -2500, y: 0, width: 260, height: 260), among: screens)?.id, "left")
        let edge = PetEdgeDock(screenID: "left", edge: .right,
                               expandedFrame: CGRect(x: -200, y: 100, width: 260, height: 260))
        let handle = PetEdgeGeometry.handleFrame(for: edge, in: left)
        XCTAssertEqual(handle.maxX, 0, "The tab cannot leak onto the neighboring display")
        XCTAssertTrue(left.visibleFrame.contains(handle))
    }

    func testDisplayRemovalRelocatesAndResizePreservesDockEdge() throws {
        let original = PetEdgeDock(screenID: "removed", edge: .right,
                                   expandedFrame: CGRect(x: -200, y: 300, width: 260, height: 260))
        let result = try XCTUnwrap(PetEdgeGeometry.relocated(original, size: CGSize(width: 520, height: 520), scale: 2, among: [screen]))
        XCTAssertEqual(result.screenID, "main")
        XCTAssertEqual(result.edge, .right)
        XCTAssertEqual(result.expandedFrame.minX, 1040)
        XCTAssertEqual(result.expandedFrame.size, CGSize(width: 520, height: 520))
        XCTAssertTrue(screen.visibleFrame.contains(PetEdgeGeometry.revealedFrame(for: result, in: screen)))
        XCTAssertNil(PetEdgeGeometry.relocated(original, size: size, scale: 1, among: []))
    }

    func testSmallDisplayClampsTabWithoutInvertingBounds() throws {
        let tiny = PetEdgeScreen(id: "tiny", visibleFrame: CGRect(x: -40, y: -10, width: 10, height: 20))
        let original = PetEdgeDock(screenID: "tiny", edge: .left,
                                   expandedFrame: CGRect(x: -1000, y: 1000, width: 520, height: 520))
        let result = try XCTUnwrap(PetEdgeGeometry.relocated(original, size: original.expandedFrame.size, scale: 2, among: [tiny]))
        XCTAssertTrue(tiny.visibleFrame.contains(PetEdgeGeometry.handleFrame(for: result, in: tiny)))
        XCTAssertEqual(PetEdgeGeometry.handleFrame(for: result, in: tiny).size, CGSize(width: 10, height: 20))
    }

    func testHoverAndUndockingPreserveOnlyPointerAndDragState() throws {
        var state = PetEdgeHidingState()
        state.finishDrag(at: try dock(-60, 300))
        state.reveal()
        XCTAssertFalse(state.isCollapsed)
        state.pointerLeft()
        XCTAssertTrue(state.isCollapsed)
        state.beginDrag()
        XCTAssertNil(state.dock)
        XCTAssertTrue(state.isDragging)
        state.pointerLeft()
        XCTAssertFalse(state.isCollapsed)
        state.finishDrag(at: nil)
        XCTAssertFalse(state.isCollapsed)
        XCTAssertFalse(state.isDragging)
    }

    func testMessageRecordsDoNotPinDockAndAvatarCanRevealItInPlace() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let error = PetErrorRecord(id: UUID(), sessionID: "error", project: "Failed",
                                   source: .mainAgent, message: "provider timeout", occurredAt: now)
        let completions = (1...4).map { index in
            CompletionHistoryRecord(sessionID: "completion-\(index)", project: "Project \(index)",
                                    completedAt: now.addingTimeInterval(TimeInterval(index)))
        }
        let snapshots = [
            PetSnapshot(state: .error, stateSince: now, primary: nil, sessions: [], toolPulse: 0,
                        notice: nil, errorRecords: [error]),
            PetSnapshot(state: .done, stateSince: now, primary: nil, sessions: [], toolPulse: 0,
                        notice: nil, completionRecords: completions),
            PetSnapshot(state: .error, stateSince: now, primary: nil, sessions: [], toolPulse: 0,
                        notice: nil, errorRecords: [error], completionRecords: completions)
        ]
        let edge = try dock(-60, 300)

        for snapshot in snapshots {
            XCTAssertTrue(snapshot.errorRecords.count == 1 || snapshot.completionRecords.count == 4)

            var state = PetEdgeHidingState()
            state.finishDrag(at: edge)
            state.pointerLeft()
            XCTAssertTrue(state.isCollapsed)
            XCTAssertEqual(state.dock, edge)

            state.reveal()
            XCTAssertFalse(state.isCollapsed)
            XCTAssertEqual(state.dock, edge)

            state.pointerLeft()
            XCTAssertTrue(state.isCollapsed)
            XCTAssertEqual(state.dock, edge)
        }
    }
}
