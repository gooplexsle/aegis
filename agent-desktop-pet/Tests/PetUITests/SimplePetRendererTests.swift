import XCTest
import PetCore
@testable import PetUI

@MainActor
final class SimplePetRendererTests: XCTestCase {
    func testCanvasAndClickableAvatarStayFixedAcrossMessageScenarios() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        let error = PetErrorRecord(id: UUID(), sessionID: "codex:error", project: "Failed",
                                   source: .mainAgent, message: "provider timeout", occurredAt: now)
        let completions = (1...6).map { index in
            CompletionHistoryRecord(sessionID: "codex:done-\(index)", project: "Project \(index)",
                                    completedAt: now.addingTimeInterval(TimeInterval(index)))
        }
        let snapshots = [
            PetSnapshot(state: .idle, stateSince: now, primary: nil, sessions: [], toolPulse: 0, notice: nil),
            PetSnapshot(state: .error, stateSince: now, primary: nil, sessions: [], toolPulse: 0, notice: nil,
                        errorRecords: [error]),
            PetSnapshot(state: .done, stateSince: now, primary: nil, sessions: [], toolPulse: 0, notice: nil,
                        completionRecords: completions),
            PetSnapshot(state: .error, stateSince: now, primary: nil, sessions: [], toolPulse: 0, notice: nil,
                        errorRecords: [error], completionRecords: completions)
        ]
        let renderer = SimplePetRenderer(skin: .coder)
        let avatarHitPoint = try XCTUnwrap(firstFilledPoint(in: ChatGPTAvatar.hitPath(in: Canvas.avatarFrame)))

        for snapshot in snapshots {
            renderer.apply(snapshot)
            XCTAssertEqual(renderer.preferredCanvasSize, Canvas.size)
            XCTAssertEqual(renderer.rootLayer.bounds.size, Canvas.size)
            XCTAssertEqual(renderer.rootLayer.sublayers?.count, 1)
            XCTAssertEqual(renderer.hitTest(avatarHitPoint), .pet)
            XCTAssertNil(renderer.hitTest(CGPoint(x: 130, y: 190)))
        }

        XCTAssertEqual(renderer.debugName, "idle")
    }

    func testTransparentCanvasRegionIsNotClickable() throws {
        let renderer = SimplePetRenderer(skin: .coder)
        let avatarPoint = try XCTUnwrap(firstFilledPoint(in: ChatGPTAvatar.hitPath(in: Canvas.avatarFrame)))

        XCTAssertEqual(renderer.hitTest(avatarPoint), .pet)
        XCTAssertNil(renderer.hitTest(CGPoint(x: 130, y: 160)))
        XCTAssertNil(renderer.hitTest(CGPoint(x: 20, y: 20)))
        XCTAssertNil(renderer.hitTest(CGPoint(x: 259, y: 259)))
        XCTAssertEqual(renderer.rootLayer.sublayers?.count, 1)
    }

    func testAvatarArtworkHasNoBackgroundPlate() {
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
        XCTAssertEqual(pixels[centerOffset + 3], 255)

        let hasBlackPixel = stride(from: 0, to: pixels.count, by: 4).contains { offset in
            pixels[offset + 3] == 255 && pixels[offset] < 5
                && pixels[offset + 1] < 5 && pixels[offset + 2] < 5
        }
        XCTAssertTrue(hasBlackPixel)

        for (x, y) in [(0, 0), (size - 1, 0), (0, size - 1), (size - 1, size - 1),
                       (size / 2, 0), (0, size / 2)] {
            XCTAssertEqual(pixels[(y * size + x) * 4 + 3], 0)
        }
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
