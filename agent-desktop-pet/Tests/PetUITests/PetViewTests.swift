import AppKit
import XCTest
@testable import PetUI

@MainActor
final class PetViewTests: XCTestCase {
    func testCollapsedAvatarClickOpensHistoryWithoutExpanding() throws {
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: 22, y: 22),
                                            modifierFlags: [], timestamp: 0, windowNumber: 0,
                                            context: nil, eventNumber: 0, clickCount: 1, pressure: 0))
        }
        let down = try event(.leftMouseDown)
        let up = try event(.leftMouseUp)
        try assertCollapsedActivationKeepsAvatarInPlace { view in
            // PetView reads the system pointer for drag detection, even for local events.
            let pointer = NSEvent.mouseLocation
            view.mouseDown(with: down)
            view.mouseUp(with: up)
            try XCTSkipIf(pointer != NSEvent.mouseLocation, "Pointer moved during the simulated click")
        }
    }

    func testCollapsedAvatarAccessibilityPressOpensHistoryWithoutExpanding() {
        assertCollapsedActivationKeepsAvatarInPlace { view in
            XCTAssertTrue(view.accessibilityPerformPress())
        }
    }

    private func assertCollapsedActivationKeepsAvatarInPlace(_ activate: (PetView) throws -> Void) rethrows {
        let view = PetView(renderer: SimplePetRenderer(skin: .coder))
        let frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        view.frame = frame
        view.collapsedEdge = .left
        var clicks: [HitTarget] = []
        var requestedReveal = false
        view.onClick = { clicks.append($0) }
        view.onRevealFromEdge = { _ in requestedReveal = true }

        try activate(view)

        XCTAssertEqual(clicks, [.pet])
        XCTAssertFalse(requestedReveal)
        XCTAssertEqual(view.collapsedEdge, .left)
        XCTAssertEqual(view.frame, frame)
    }

    func testCollapsedAvatarOnlyReceivesClicksOnVisibleMark() throws {
        let view = PetView(renderer: SimplePetRenderer(skin: .coder))
        view.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        view.collapsedEdge = .left

        let frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        let hit = try XCTUnwrap(firstFilledPoint(in: ChatGPTAvatar.hitPath(in: frame)))
        XCTAssertEqual(view.interactionTarget(at: hit), .pet)
        XCTAssertEqual(view.interactionTarget(at: CGPoint(x: 22, y: 22)), .pet,
                       "White space inside the knot belongs to the same avatar hit area")
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 0, y: 0)))
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 45, y: 22)))
    }

    func testCollapsedAvatarHitAreaStaysSmallAndTransparentWhileCanvasResizes() throws {
        let view = PetView(renderer: SimplePetRenderer(skin: .coder))
        view.collapsedEdge = .right

        let frame = CGRect(x: 108, y: 108, width: 44, height: 44)
        let hit = try XCTUnwrap(firstFilledPoint(in: ChatGPTAvatar.hitPath(in: frame)))
        XCTAssertEqual(view.interactionTarget(at: hit), .pet)
        XCTAssertEqual(view.interactionTarget(at: CGPoint(x: 130, y: 130)), .pet)
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 22, y: 22)))
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 108, y: 108)))
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 153, y: 130)))
    }

    func testCollapsedAvatarConvertsCanvasPointsBeforeHitTesting() throws {
        let view = PetView(renderer: SimplePetRenderer(skin: .coder))
        view.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        view.scale = 2
        view.collapsedEdge = .bottom

        let frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        let hit = try XCTUnwrap(firstFilledPoint(in: ChatGPTAvatar.hitPath(in: frame)))
        XCTAssertEqual(view.interactionTarget(at: CGPoint(x: hit.x / 2, y: hit.y / 2)), .pet)
        XCTAssertEqual(view.interactionTarget(at: CGPoint(x: 11, y: 11)), .pet)
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 0, y: 0)))
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 23, y: 11)))
    }

    func testCollapsedAvatarHitPathTracksChangedBoundsAndKeepsTransparentCorners() {
        let view = PetView(renderer: SimplePetRenderer(skin: .coder))
        view.collapsedEdge = .left
        XCTAssertEqual(view.interactionTarget(at: CGPoint(x: 130, y: 130)), .pet)

        view.frame = CGRect(x: 0, y: 0, width: 44, height: 44)
        view.layout()
        XCTAssertEqual(view.interactionTarget(at: CGPoint(x: 22, y: 22)), .pet)
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 130, y: 130)))
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 0, y: 0)))

        view.frame = CGRect(x: 0, y: 0, width: 260, height: 260)
        view.layout()
        XCTAssertEqual(view.interactionTarget(at: CGPoint(x: 130, y: 130)), .pet)
        XCTAssertNil(view.interactionTarget(at: CGPoint(x: 22, y: 22)))
    }

    private func firstFilledPoint(in path: CGPath) -> CGPoint? {
        let bounds = path.boundingBoxOfPath
        for y in stride(from: bounds.minY, through: bounds.maxY, by: 0.5) {
            for x in stride(from: bounds.minX, through: bounds.maxX, by: 0.5) {
                let point = CGPoint(x: x, y: y)
                if path.contains(point, using: .winding, transform: .identity) { return point }
            }
        }
        return nil
    }
}
