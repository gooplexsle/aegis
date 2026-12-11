import XCTest
import PetCore
@testable import PetUI

@MainActor
final class MagpieRetryBubbleTests: XCTestCase {
    func testRetryingSessionShowsExplicitRetryMessageAndProject() throws {
        let now = Date(timeIntervalSince1970: 1_000)
        var session = SessionInfo(id: "magpie:conversation-1", cwd: "agent-desktop-pet", now: now)
        session.state = .retrying
        session.waitingText = "Magpie 正在切换提供方重试（第 2 次尝试）：OpenAI / gpt-x"
        let snapshot = PetSnapshot(state: .retrying, stateSince: now, primary: session,
                                   sessions: [session], toolPulse: 0, notice: nil)

        let content = try XCTUnwrap(BubbleLayer.makeContent(for: .thinking, snapshot: snapshot))
        XCTAssertEqual(content.title, "Magpie 正在切换提供方重试（第 2 次尝试）：OpenAI / gpt-x")
        XCTAssertEqual(content.subtitle, "项目 agent-desktop-pet")
        XCTAssertEqual(session.state.label, "正在重试")
    }
}
