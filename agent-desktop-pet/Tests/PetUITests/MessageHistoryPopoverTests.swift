import AppKit
import XCTest
import PetCore
@testable import PetUI

@MainActor
final class MessageHistoryPopoverTests: XCTestCase {
    func testPlacementOpensBelowMenuBarAnchorAndStaysInsideRightEdge() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = CGRect(x: 1390, y: 860, width: 42, height: 24)

        let frame = MessageHistoryPopoverController.placementFrame(
            anchor: anchor,
            visibleFrame: visible,
            backingScaleFactor: 2,
            errorCount: 0,
            completionCount: 0
        )

        XCTAssertEqual(frame.width, 412)
        XCTAssertEqual(frame.height, 190)
        XCTAssertEqual(frame.maxX, visible.maxX)
        XCTAssertEqual(frame.maxY, anchor.minY - 8, accuracy: 0.5)
        XCTAssertGreaterThanOrEqual(frame.minY, visible.minY)
    }

    func testPlacementUsesNegativeScreenCoordinatesAndClampsLongHistoryHeight() {
        let visible = CGRect(x: -1920, y: -120, width: 1920, height: 1080)
        let anchor = CGRect(x: -24, y: 920, width: 40, height: 24)

        let frame = MessageHistoryPopoverController.placementFrame(
            anchor: anchor,
            visibleFrame: visible,
            backingScaleFactor: 2,
            errorCount: 12,
            completionCount: 12
        )

        XCTAssertEqual(frame.width, 412)
        XCTAssertEqual(frame.height, 520)
        XCTAssertGreaterThanOrEqual(frame.minX, visible.minX)
        XCTAssertLessThanOrEqual(frame.maxX, visible.maxX)
        XCTAssertGreaterThanOrEqual(frame.minY, visible.minY)
        XCTAssertLessThanOrEqual(frame.maxY, visible.maxY)
    }

    func testEmptyHistoryUsesCompactHeight() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let anchor = CGRect(x: 700, y: 840, width: 40, height: 24)

        let frame = MessageHistoryPopoverController.placementFrame(
            anchor: anchor,
            visibleFrame: visible,
            backingScaleFactor: 1,
            errorCount: 0,
            completionCount: 0
        )

        XCTAssertEqual(frame.size, CGSize(width: 412, height: 190))
    }

    func testShowIsIdempotentAndCloseReleasesVisiblePanelState() {
        _ = NSApplication.shared
        let anchorWindow = NSWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: 80, height: 32),
                                    styleMask: [.borderless], backing: .buffered, defer: false)
        let anchor = NSView(frame: anchorWindow.contentView?.bounds ?? .zero)
        anchorWindow.contentView = anchor
        anchorWindow.orderOut(nil)
        defer { anchorWindow.orderOut(nil) }

        let controller = MessageHistoryPopoverController(onDelete: { _, _ in })
        var visibilityChanges: [Bool] = []
        controller.onVisibilityChange = { visibilityChanges.append($0) }
        controller.show(anchor: anchor, anchorRect: anchor.bounds)
        controller.show(anchor: anchor, anchorRect: anchor.bounds)

        XCTAssertTrue(controller.isVisible)
        XCTAssertEqual(visibilityChanges, [true])

        controller.close()
        XCTAssertFalse(controller.isVisible)
        XCTAssertEqual(visibilityChanges, [true, false])
    }

    func testMixedMessagesUseEventTimeAndDeleteOnlyTheSelectedKind() {
        let panel = MessageHistoryPopoverModel(size: .zero)
        let now = Date(timeIntervalSince1970: 1_765_800_000)
        let error = PetErrorRecord(id: UUID(), sessionID: "codex:api", project: "API", source: .mainAgent,
                                   message: "failed\nrequest", occurredAt: now)
        let earlier = CompletionHistoryRecord(id: error.id, sessionID: error.sessionID, project: error.project,
                                              completedAt: now.addingTimeInterval(-1))
        let latest = CompletionHistoryRecord(sessionID: earlier.sessionID, project: earlier.project,
                                            completedAt: now.addingTimeInterval(1))
        panel.replace(errors: [error], completions: [earlier, latest])
        XCTAssertEqual(panel.records.map(\.id), [.completion(latest.id), .error(error.id), .completion(earlier.id)])
        XCTAssertEqual(panel.records.compactMap(\.messagePreview), ["failed request"])

        var deletedErrors: Set<UUID> = []
        var deletedCompletions: Set<UUID> = []
        panel.onDelete = { deletedErrors = $0; deletedCompletions = $1 }
        panel.delete([.completion(earlier.id)])
        XCTAssertTrue(deletedErrors.isEmpty)
        XCTAssertEqual(deletedCompletions, [earlier.id])
        XCTAssertEqual(panel.records.map(\.id), [.completion(latest.id), .error(error.id)])

        let visibleIDs = Set(panel.records.map(\.id))
        let incoming = CompletionHistoryRecord(sessionID: "codex:other", project: "Web",
                                               completedAt: now.addingTimeInterval(2))
        panel.replace(errors: [error], completions: [incoming, latest])
        panel.delete(visibleIDs)
        XCTAssertEqual(deletedErrors, [error.id])
        XCTAssertEqual(deletedCompletions, [latest.id])
        XCTAssertEqual(panel.records.map(\.id), [.completion(incoming.id)])
    }
}
