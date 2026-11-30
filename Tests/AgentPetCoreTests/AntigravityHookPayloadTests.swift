import XCTest
@testable import AgentPetCore

final class AntigravityHookPayloadTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func event(_ json: String) -> AgentEvent? {
        AntigravityHookPayload.decode(from: Data(json.utf8))?.makeEvent(now: now)
    }

    func testPreToolUseIsWorking() {
        let e = event(#"{"conversationId":"c1","workspacePaths":["/Users/me/proj"],"stepIdx":0,"toolCall":{"name":"run_command"}}"#)
        XCTAssertEqual(e?.agentKind, .antigravity)
        XCTAssertEqual(e?.sessionId, "c1")
        XCTAssertEqual(e?.eventName, "working")
        XCTAssertEqual(e?.project, "/Users/me/proj")
        XCTAssertEqual(e?.message, "正在执行命令")
        XCTAssertEqual(StateMapper.state(for: .antigravity, eventName: e!.eventName), .working)
    }

    func testDecodesModel() {
        let e = event(#"{"conversationId":"c1","workspacePaths":["/p"],"stepIdx":0,"toolCall":{"name":"run_command"},"model":{"display_name":"Gemini 3 Pro"}}"#)
        XCTAssertEqual(e?.model, "Gemini 3 Pro")
    }

    func testStopWithTerminationReasonIsDone() {
        let e = event(#"{"conversationId":"c2","executionNum":1,"terminationReason":"model_stop","fullyIdle":true}"#)
        XCTAssertEqual(e?.eventName, "done")
        XCTAssertEqual(StateMapper.state(for: .antigravity, eventName: e!.eventName), .done)
    }

    func testBackgroundWorkIsNotCompleted() {
        let e = event(#"{"conversationId":"c2","fullyIdle":false}"#)
        XCTAssertEqual(e?.eventName, "working")
    }

    func testExplicitCancellationEndsForegroundDespiteBackgroundFlag() {
        let e = event(#"{"conversationId":"c2","terminationReason":"user_canceled","fullyIdle":false}"#)
        XCTAssertEqual(e?.eventName, "done")
        XCTAssertEqual(e?.turnResult, .cancelled)
        XCTAssertEqual(e?.message, "任务已停止")
    }

    func testNativeUppercaseUserCanceledReasonIsGreenStop() {
        let e = event(#"{"conversationId":"c2","terminationReason":"USER_CANCELED","fullyIdle":false}"#)!
        XCTAssertEqual(e.eventName, "done")
        XCTAssertEqual(e.turnResult, .cancelled)
        let store = SessionStore(); store.apply(e, now: now)
        XCTAssertEqual(store.session(id: "c2")!.indicator, .read)
    }

    func testAbnormalTerminationReasonsFailEvenWhenNotFullyIdle() {
        for reason in ["ERROR", "MAX_INVOCATIONS", "MAX_FORCED_INVOCATIONS", "MAX_TOKEN_BUDGET_EXCEEDED", "max_steps_exceeded"] {
            let e = event(#"{"conversationId":"c2","terminationReason":"\#(reason)","fullyIdle":false}"#)!
            XCTAssertEqual(e.eventName, "done", reason)
            XCTAssertEqual(e.turnResult, .failed, reason)
            XCTAssertEqual(e.message, "任务结束，发生错误", reason)
        }
    }

    func testDesktopTranscriptProvenanceDistinguishesDesktopAndCLI() {
        let id = UUID().uuidString.lowercased()
        let home = NSHomeDirectory()
        let desktopPath = home + "/.gemini/antigravity/brain/\(id)/.system_generated/logs/transcript.jsonl"
        let cliPath = home + "/.gemini/antigravity-cli/brain/\(id)/.system_generated/logs/transcript.jsonl"
        let otherID = UUID().uuidString.lowercased()
        let mismatchedPath = home + "/.gemini/antigravity/brain/\(otherID)/.system_generated/logs/transcript.jsonl"

        let desktopEvent = event(#"{"conversationId":"\#(id)","invocationNum":1,"transcriptPath":"\#(desktopPath)"}"#)
        XCTAssertEqual(desktopEvent?.antigravityDesktop, true)
        let cliEvent = event(#"{"conversationId":"\#(id)","invocationNum":1,"transcriptPath":"\#(cliPath)"}"#)
        XCTAssertEqual(cliEvent?.antigravityDesktop, false)
        let mismatched = event(#"{"conversationId":"\#(id)","invocationNum":1,"transcriptPath":"\#(mismatchedPath)"}"#)
        XCTAssertNil(mismatched?.antigravityDesktop)

        let store = SessionStore()
        store.apply(desktopEvent!, now: now)
        let session = store.session(id: id)!
        XCTAssertEqual(session.antigravityDesktop, true)
        XCTAssertEqual(
            AntigravityHumanInput.databasePath(for: session, cliHome: "/tmp/cli", desktopHome: "/tmp/desktop"),
            "/tmp/desktop/conversations/\(id).db"
        )
        var cliSession = session; cliSession.antigravityDesktop = false
        XCTAssertEqual(
            AntigravityHumanInput.databasePath(for: cliSession, cliHome: "/tmp/cli", desktopHome: "/tmp/desktop"),
            "/tmp/cli/conversations/\(id).db"
        )
    }

    func testOnlyPreInvocationCanReopenCancelledTask() {
        XCTAssertEqual(event(#"{"conversationId":"c2","invocationNum":2}"#)?.antigravityNewInvocation, true)
        XCTAssertEqual(event(#"{"conversationId":"c2","stepIdx":8}"#)?.antigravityNewInvocation, false)
    }

    func testPreInvocationIsWorking() {
        let e = event(#"{"conversationId":"c3","invocationNum":2,"initialNumSteps":5}"#)
        XCTAssertEqual(e?.eventName, "working")
    }

    func testPostToolUseIsWorking() {
        let e = event(#"{"conversationId":"c4","stepIdx":3,"error":""}"#)
        XCTAssertEqual(e?.eventName, "working")
    }

    func testNativeReadFilePathShowsOnlyTheFilename() {
        let e = event(#"{"hookEventName":"PostToolUse","conversationId":"c4","stepIdx":2,"toolCall":{"name":"read_file","args":{"Path":"/private/project/sample.txt"}}}"#)
        XCTAssertEqual(e?.eventName, "working")
        XCTAssertEqual(e?.message, "正在读取 sample.txt")
        XCTAssertEqual(e?.antigravityStepFloor, 2)
    }

    func testDesktopTranscriptTitleUsesOnlyTheWrappedUserRequest() throws {
        let id = UUID().uuidString.lowercased()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cli = root.appendingPathComponent("antigravity-cli")
        let desktop = root.appendingPathComponent("antigravity")
        let logs = desktop.appendingPathComponent("brain/\(id)/.system_generated/logs")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = logs.appendingPathComponent("transcript.jsonl")
        func title(_ transcript: String?) -> String? {
            AntigravityMetadata.title(sessionID: id, transcriptPath: transcript, home: cli.path)
        }
        func write(_ content: String) throws {
            try JSONSerialization.data(withJSONObject: ["type": "USER_INPUT", "source": "USER_EXPLICIT", "content": content])
                .write(to: file)
        }
        func annotate(_ title: String, in home: URL) throws {
            let annotations = home.appendingPathComponent("annotations")
            try FileManager.default.createDirectory(at: annotations, withIntermediateDirectories: true)
            try Data("title: \"\(title)\"\n".utf8).write(to: annotations.appendingPathComponent(id + ".pbtxt"))
        }
        try annotate("CLI 原生标题", in: cli)
        try write("<USER_REQUEST>\n检查配置\n保留 <view>\n</USER_REQUEST>\n附加上下文")
        XCTAssertEqual(title(file.path), "检查配置 保留 <view>")

        try write("普通 CLI 请求\n保留 <view>")
        XCTAssertEqual(title(file.path), "普通 CLI 请求 保留 <view>")
        try annotate("桌面原生标题", in: desktop)
        XCTAssertEqual(title(file.path), "桌面原生标题")
        XCTAssertEqual(title(nil), "CLI 原生标题")
    }

    func testMissingConversationIdIsNil() {
        XCTAssertNil(event(#"{"stepIdx":0,"toolCall":{"name":"x"}}"#))
    }

    func testRoutedThroughHookPayloads() {
        let data = Data(#"{"conversationId":"c5","terminationReason":"model_stop"}"#.utf8)
        let e = HookPayload.event(forAgent: .antigravity, stdin: data, now: now)
        XCTAssertEqual(e?.agentKind, .antigravity)
        XCTAssertEqual(e?.eventName, "done")
    }
}
