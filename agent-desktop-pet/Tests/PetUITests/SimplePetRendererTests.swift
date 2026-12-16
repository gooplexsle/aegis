import XCTest
import PetCore
@testable import PetUI

@MainActor
final class SimplePetRendererTests: XCTestCase {
    func testNotificationTextHighlightsProjectAndUsesStructuredAgentSource() {
        let now = Date(timeIntervalSince1970: 1_000)
        var main = SessionInfo(id: "codex:thread", cwd: "/Projects/PetX", now: now)
        main.pendingErrorMessage = "provider timeout\nsecond line"
        let mainText = SimplePetRenderer.notificationText(for: main)
        XCTAssertEqual(mainText.project, "PetX")
        XCTAssertEqual(mainText.agent, "主代理")
        XCTAssertEqual(mainText.message, "provider timeout second line")

        var subagent = main
        subagent.cwd = "/Projects/A very long project name that stays the primary notification label"
        subagent.pendingErrorSource = .subagent
        subagent.pendingErrorAgentID = "agent-17"
        subagent.pendingErrorAgentType = "reviewer"
        subagent.pendingErrorMessage = String(repeating: "provider timeout ", count: 12)
        let subagentText = SimplePetRenderer.notificationText(for: subagent)
        XCTAssertEqual(subagentText.project, "A very long project name that stays the primary notification label")
        XCTAssertEqual(subagentText.agent, "子代理·reviewer")
        XCTAssertEqual(subagentText.message.count, 121)
        XCTAssertTrue(subagentText.message.hasSuffix("…"))
        XCTAssertFalse(subagentText.message.contains("\n"))
    }

    func testNotificationAgentFallbackDoesNotGuessSourceFromMessage() {
        let now = Date(timeIntervalSince1970: 1_000)
        var session = SessionInfo(id: "codex:thread", cwd: nil, now: now)
        session.pendingErrorMessage = "Subagent worker failed"
        XCTAssertEqual(SimplePetRenderer.notificationText(for: session).agent, "主代理")

        session.pendingErrorSource = .subagent
        session.pendingErrorAgentType = " \n "
        let text = SimplePetRenderer.notificationText(for: session)
        XCTAssertEqual(text.agent, "子代理")
        XCTAssertEqual(text.project, "未记录项目")
    }

    func testAvatarAndItsHitRegionUseTheSameCompactSize() throws {
        let avatar = ChatGPTAvatar.makeLayer()
        XCTAssertEqual(avatar.bounds, CGRect(x: 0, y: 0, width: 44, height: 44))

        let frame = CGRect(x: 108, y: 88, width: 44, height: 44)
        let path = ChatGPTAvatar.hitPath(in: frame)
        XCTAssertEqual(path.boundingBoxOfPath.width, 44 * 0.94, accuracy: 0.01)
        XCTAssertEqual(path.boundingBoxOfPath.height, 44 * 0.94, accuracy: 0.01)
        XCTAssertFalse(path.contains(CGPoint(x: frame.minX, y: frame.minY)), "The avatar has transparent margins")
        XCTAssertTrue(path.contains(CGPoint(x: frame.midX, y: frame.midY)), "The white center remains clickable")
        let visiblePoint = try XCTUnwrap(firstFilledPoint(in: path))

        let renderer = SimplePetRenderer(skin: .coder)
        XCTAssertEqual(renderer.hitTest(visiblePoint), .pet)
        XCTAssertEqual(renderer.hitTest(CGPoint(x: 130, y: 110)), .pet)
        for point in [CGPoint(x: 107, y: 110), CGPoint(x: 153, y: 110),
                      CGPoint(x: 130, y: 87), CGPoint(x: 130, y: 133)] {
            XCTAssertNil(renderer.hitTest(point), "Only the 44pt avatar receives clicks when no error is visible")
        }
    }

    func testAvatarHasBlackKnotLinesWhiteInteriorAndTransparentExterior() throws {
        let size = 176
        let bytesPerRow = size * 4
        var pixels = [UInt8](repeating: 0, count: size * bytesPerRow)
        let rendered = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: size, height: size,
                                          bitsPerComponent: 8, bytesPerRow: bytesPerRow,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                                            | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.scaleBy(x: 4, y: 4)
            ChatGPTAvatar.makeLayer().render(in: context)
            return true
        }
        XCTAssertTrue(rendered)

        let centerOffset = (size / 2 * size + size / 2) * 4
        XCTAssertGreaterThanOrEqual(pixels[centerOffset], 250)
        XCTAssertGreaterThanOrEqual(pixels[centerOffset + 1], 250)
        XCTAssertGreaterThanOrEqual(pixels[centerOffset + 2], 250)
        XCTAssertEqual(pixels[centerOffset + 3], 255, "The knot's center is white rather than transparent")

        let hasBlackPixel = stride(from: 0, to: pixels.count, by: 4).contains { offset in
            pixels[offset + 3] == 255 && pixels[offset] < 5
                && pixels[offset + 1] < 5 && pixels[offset + 2] < 5
        }
        XCTAssertTrue(hasBlackPixel, "The official knot lines remain black")

        let hasWhiteFringe = stride(from: 0, to: pixels.count, by: 4).contains { offset in
            pixels[offset + 3] < 255 && pixels[offset] > 0
        }
        XCTAssertFalse(hasWhiteFringe, "White pixels along the transparent edge leave a halo on dark windows")

        for (x, y) in [(0, 0), (size - 1, 0), (0, size - 1), (size - 1, size - 1),
                       (size / 2, 0), (0, size / 2)] {
            XCTAssertEqual(pixels[(y * size + x) * 4 + 3], 0,
                           "No white background plate or outer expansion is rendered")
        }
    }

    func testOnlyPendingErrorDisplaysAClickableBubble() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let renderer = SimplePetRenderer(skin: .coder)
        let points = (stride(from: 5.0, through: 255.0, by: 5.0)).flatMap { x in
            stride(from: 185.0, through: 255.0, by: 5.0).map { CGPoint(x: x, y: $0) }
        }

        let idle = SessionInfo(id: "codex:thread", cwd: "/project", now: now)
        renderer.apply(PetSnapshot(state: .idle, stateSince: now, primary: idle,
                                   sessions: [idle], toolPulse: 0, notice: nil))
        XCTAssertFalse(points.contains { renderer.hitTest($0) == .bubble })
        let avatarPoint = try XCTUnwrap(firstFilledPoint(in: ChatGPTAvatar.hitPath(in: Canvas.avatarFrame)))
        XCTAssertEqual(renderer.hitTest(avatarPoint), .pet)
        XCTAssertNil(renderer.hitTest(CGPoint(x: 20, y: 20)))

        var failed = idle
        failed.hasPendingError = true
        failed.pendingErrorID = UUID()
        failed.pendingErrorMessage = "provider timeout"
        let error = PetSnapshot(state: .error, stateSince: now, primary: failed,
                                sessions: [failed], toolPulse: 0, notice: nil)
        renderer.apply(error)
        XCTAssertTrue(points.contains { renderer.hitTest($0) == .bubble })
        XCTAssertEqual(renderer.hitTest(avatarPoint), .pet)

        var retrying = failed
        retrying.state = .thinking
        let retry = PetSnapshot(state: .thinking, stateSince: now, primary: retrying,
                                sessions: [retrying], toolPulse: 0, notice: nil)
        renderer.apply(retry)
        XCTAssertTrue(points.contains { renderer.hitTest($0) == .bubble },
                      "A retry cannot hide an error before the user views it")

        var completed = idle
        completed.state = .done
        let done = PetSnapshot(state: .done, stateSince: now, primary: completed,
                               sessions: [completed], toolPulse: 0, notice: nil)
        renderer.apply(done)
        XCTAssertEqual(renderer.debugName, "completion-notice")
        XCTAssertTrue(points.contains { renderer.hitTest($0) == .bubble },
                      "A completed turn also has a clickable notification")

        renderer.apply(PetSnapshot(state: .idle, stateSince: now, primary: idle,
                                   sessions: [idle], toolPulse: 0, notice: nil))
        XCTAssertFalse(points.contains { renderer.hitTest($0) == .bubble })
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
