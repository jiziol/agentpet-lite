import AppKit
import SwiftUI
import XCTest
@testable import AgentPetCore
@testable import agentpet

final class UnreadAutoClearPolicyTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 10_000)

    private func completedUnread(_ kind: AgentKind, id: String? = nil, endedAt: Date? = nil,
                                 startedAt: Date? = nil) -> AgentSession {
        let end = endedAt ?? at
        var s = AgentSession(id: id ?? kind.rawValue, agentKind: kind, state: .done, source: .hook, updatedAt: end)
        s.notificationVersion = 1
        s.readThroughVersion = 0
        s.turnStartedAt = startedAt ?? end.addingTimeInterval(-30)
        s.turnEndedAt = end
        switch kind {
        case .codex: s.codexTurnID = "turn-1"; s.codexTurnResult = .completed
        case .antigravity: s.antigravityTurnResult = .completed
        case .opencode: s.opencodeTurnID = "turn-1"; s.opencodeTurnResult = .completed
        case .pi: s.piTurnResult = .completed
        case .dsh:
            s.dsh = DSHObservation(schema: 1, profileID: String(repeating: "a", count: 24),
                hostID: UUID().uuidString, hostStartedAt: end.addingTimeInterval(-120),
                nativeSessionID: s.id, revision: 2, nativeSeq: 3, turn: 1,
                phase: .done, result: .completed, pending: [],
                startedAt: s.turnStartedAt, endedAt: end,
                baseline: false, heartbeat: false, gap: false, navigationSocket: nil)
        default: break
        }
        return s
    }

    @MainActor
    func testDefaultOffFourTiersFirstEnable30MinutesAndRememberLastTierAcrossReload() throws {
        let suiteName = "agentpet.unread-autoclear.test.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let initial = BubbleSettings(defaults: defaults)
        XCTAssertFalse(initial.unreadAutoClearEnabled)
        XCTAssertEqual(initial.unreadAutoClearDuration, .thirtyMinutes)
        XCTAssertNil(initial.effectiveUnreadAutoClear)
        XCTAssertEqual(UnreadAutoClearDuration.allCases, [.fifteenMinutes, .thirtyMinutes, .oneHour, .threeHours])
        XCTAssertEqual(UnreadAutoClearDuration.allCases.map(\.seconds), [900, 1800, 3600, 10800])

        // First enable defaults to 30 minutes.
        initial.unreadAutoClearEnabled = true
        XCTAssertEqual(initial.unreadAutoClearDuration, .thirtyMinutes)
        XCTAssertEqual(initial.effectiveUnreadAutoClear, .thirtyMinutes)

        // Choose each tier, disable, re-enable, and verify reload remembers the last choice.
        for tier in UnreadAutoClearDuration.allCases {
            initial.unreadAutoClearEnabled = true
            initial.unreadAutoClearDuration = tier
            XCTAssertEqual(initial.effectiveUnreadAutoClear, tier)
            initial.unreadAutoClearEnabled = false
            XCTAssertNil(initial.effectiveUnreadAutoClear)
            XCTAssertEqual(initial.unreadAutoClearDuration, tier)

            let reloadedOff = BubbleSettings(defaults: defaults)
            XCTAssertFalse(reloadedOff.unreadAutoClearEnabled)
            XCTAssertEqual(reloadedOff.unreadAutoClearDuration, tier)

            reloadedOff.unreadAutoClearEnabled = true
            XCTAssertEqual(reloadedOff.effectiveUnreadAutoClear, tier)

            let reloadedOn = BubbleSettings(defaults: defaults)
            XCTAssertTrue(reloadedOn.unreadAutoClearEnabled)
            XCTAssertEqual(reloadedOn.unreadAutoClearDuration, tier)
            XCTAssertEqual(reloadedOn.effectiveUnreadAutoClear, tier)
        }
    }

    func testAllFourTiersExpireOnlyAtExactDeadlineAcrossMaintainedAgents() {
        let kinds: [AgentKind] = [.codex, .antigravity, .opencode, .dsh, .pi]
        for tier in UnreadAutoClearDuration.allCases {
            for kind in kinds {
                let s = completedUnread(kind)
                let deadline = at.addingTimeInterval(tier.seconds)
                XCTAssertEqual(BubblePresentation.unreadSuccessDeadline(s, autoClear: tier), deadline)

                var before = BubblePresentation.Configuration(now: deadline.addingTimeInterval(-0.001), unreadAutoClear: tier)
                XCTAssertEqual(BubblePresentation.visible([s], settings: before).map(\.id), [s.id], "\(kind) \(tier)")

                before.now = deadline
                XCTAssertTrue(BubblePresentation.visible([s], settings: before).isEmpty, "\(kind) \(tier)")

                // Disabling the short timer keeps it visible until the day limit.
                let disabled = BubblePresentation.Configuration(now: at.addingTimeInterval(4 * 3600), unreadAutoClear: nil)
                XCTAssertEqual(BubblePresentation.visible([s], settings: disabled).map(\.id), [s.id])
            }
        }
    }

    func testProtectsUnknownFailedCancelledWorkingWaitingPendingApprovalChoiceAndMissingCompletionTime() {
        let farFuture = at.addingTimeInterval(4 * 3600)
        let config = BubblePresentation.Configuration(now: farFuture, unreadAutoClear: .fifteenMinutes)

        // Unknown results: Claude, legacy Pi (nil result), DSH unknown, disconnected OpenCode/DSH.
        var claudeUnknown = AgentSession(id: "claude-unknown", agentKind: .claude, state: .done, source: .hook, updatedAt: at)
        claudeUnknown.notificationVersion = 1; claudeUnknown.turnEndedAt = at

        var piUnknown = completedUnread(.pi, id: "pi-unknown"); piUnknown.piTurnResult = nil

        var dshUnknown = completedUnread(.dsh, id: "dsh-unknown"); dshUnknown.dsh?.result = .unknown

        var opencodeDisconnected = completedUnread(.opencode, id: "oc-disc")
        opencodeDisconnected.opencodeDisconnectedAt = at

        var dshDisconnected = completedUnread(.dsh, id: "dsh-disc")
        dshDisconnected.dshDisconnectedAt = at

        // Failed & cancelled.
        var codexFailed = completedUnread(.codex, id: "codex-failed"); codexFailed.codexTurnResult = .failed
        var agyFailed = completedUnread(.antigravity, id: "agy-failed"); agyFailed.antigravityTurnResult = .failed
        var codexCancelled = completedUnread(.codex, id: "codex-cancelled"); codexCancelled.codexTurnResult = .cancelled

        // Running, waiting, pending approval, pending choice, pending DSH.
        var working = completedUnread(.codex, id: "working"); working.state = .working; working.codexTurnResult = nil; working.turnEndedAt = nil
        var waiting = completedUnread(.antigravity, id: "waiting"); waiting.state = .waiting; waiting.antigravityTurnResult = nil; waiting.turnEndedAt = nil
        var pendingApproval = completedUnread(.codex, id: "approval")
        pendingApproval.pendingApproval = .init(requestId: "req-1", toolName: "Bash", summary: "echo hi")
        var pendingChoice = completedUnread(.antigravity, id: "choice")
        pendingChoice.humanRequests = [.init(id: "q1", kind: .choice, createdAt: at)]
        var pendingDSH = completedUnread(.dsh, id: "dsh-pending")
        pendingDSH.dsh?.pending = [.init(id: "p1", kind: .permission)]

        // Legacy record missing reliable turnEndedAt, or inconsistent turnEndedAt < turnStartedAt.
        var missingEnd = completedUnread(.codex, id: "missing-end"); missingEnd.turnEndedAt = nil
        var invalidEnd = completedUnread(.codex, id: "invalid-end")
        invalidEnd.turnStartedAt = at; invalidEnd.turnEndedAt = at.addingTimeInterval(-10)

        let protected = [
            claudeUnknown, piUnknown, dshUnknown, opencodeDisconnected, dshDisconnected,
            codexFailed, agyFailed, working, waiting, pendingApproval, pendingChoice, pendingDSH,
            missingEnd, invalidEnd,
        ]
        for session in protected {
            XCTAssertNil(BubblePresentation.unreadSuccessDeadline(session, autoClear: .fifteenMinutes), session.id)
            XCTAssertEqual(BubblePresentation.visible([session], settings: config).map(\.id), [session.id], session.id)
        }
        // Cancelled is already not unread; unread auto-clear must not touch its deadline either.
        XCTAssertNil(BubblePresentation.unreadSuccessDeadline(codexCancelled, autoClear: .fifteenMinutes))
    }

    func testDayLimitHidesRestoredSuccessFailureAndUnknownAtSameDeadline() throws {
        let success = completedUnread(.codex)
        var failure = completedUnread(.opencode)
        failure.opencodeTurnResult = .failed
        // A metadata update must not renew the reminder.
        failure.updatedAt = at.addingTimeInterval(23 * 3600)
        var legacy = completedUnread(.pi)
        legacy.piTurnResult = nil
        legacy.turnEndedAt = nil

        let snapshot = try JSONEncoder().encode([success, failure, legacy])
        let restored = try JSONDecoder().decode([AgentSession].self, from: snapshot)
        let deadline = at.addingTimeInterval(24 * 3600)
        var settings = BubblePresentation.Configuration(now: deadline.addingTimeInterval(-0.001))
        XCTAssertEqual(BubblePresentation.visible(restored, settings: settings).map(\.id), restored.map(\.id))
        XCTAssertEqual(BubblePresentation.nextExpiryDeadline(restored, retention: .threeSeconds,
                                                             unreadAutoClear: nil, now: settings.now), deadline)

        settings.now = deadline
        XCTAssertTrue(BubblePresentation.visible(restored, settings: settings).isEmpty)
        XCTAssertTrue(restored.allSatisfy { $0.hasUnread && $0.readAt == nil })
    }

    func testDayLimitPreservesActiveAndPendingTasksAndExistingReadPreference() {
        var working = completedUnread(.codex, id: "working")
        working.state = .working
        var waiting = completedUnread(.antigravity, id: "waiting")
        waiting.state = .waiting
        var approval = completedUnread(.codex, id: "approval")
        approval.pendingApproval = .init(requestId: "req", toolName: "Bash", summary: "approve")
        var question = completedUnread(.antigravity, id: "question")
        question.humanRequests = [.init(id: "choice", kind: .choice, createdAt: at)]
        var dsh = completedUnread(.dsh)
        dsh.dsh?.pending = [.init(id: "reply", kind: .reply)]
        var read = completedUnread(.opencode)
        read.readThroughVersion = read.notificationVersion

        let sessions = [working, waiting, approval, question, dsh, read]
        let settings = BubblePresentation.Configuration(now: at.addingTimeInterval(2 * 86400),
                                                         readResultRetention: .forever)
        XCTAssertEqual(BubblePresentation.visible(sessions, settings: settings).map(\.id), sessions.map(\.id))
    }

    func testToggleAndDurationSwitchRecalculateImmediatelyAndRespectOriginalFilters() {
        let s = completedUnread(.codex, id: "s1", endedAt: at)
        let after20m = at.addingTimeInterval(20 * 60)

        // Off -> visible.
        XCTAssertEqual(BubblePresentation.visible([s], settings: .init(now: after20m, unreadAutoClear: nil)).count, 1)
        // Enable at 30m -> still visible.
        XCTAssertEqual(BubblePresentation.visible([s], settings: .init(now: after20m, unreadAutoClear: .thirtyMinutes)).count, 1)
        // Shorten to 15m -> hides immediately.
        XCTAssertTrue(BubblePresentation.visible([s], settings: .init(now: after20m, unreadAutoClear: .fifteenMinutes)).isEmpty)
        // Lengthen back to 30m -> reappears immediately.
        XCTAssertEqual(BubblePresentation.visible([s], settings: .init(now: after20m, unreadAutoClear: .thirtyMinutes)).count, 1)
        // Shorten to 15m, then turn off -> reappears immediately.
        XCTAssertTrue(BubblePresentation.visible([s], settings: .init(now: after20m, unreadAutoClear: .fifteenMinutes)).isEmpty)
        XCTAssertEqual(BubblePresentation.visible([s], settings: .init(now: after20m, unreadAutoClear: nil)).count, 1)
        // Still respects hiddenKinds when re-shown.
        XCTAssertTrue(BubblePresentation.visible([s], settings: .init(hiddenKinds: [.codex], now: after20m, unreadAutoClear: nil)).isEmpty)
    }

    @MainActor
    func testRestartRecalculatesFromPersistedTurnEndedAtAndSavedPreference() throws {
        let store = SessionStore()
        var start = AgentEvent(sessionId: "agy-restart", agentKind: .antigravity, eventName: "working", timestamp: at.addingTimeInterval(-20))
        start.antigravityNewInvocation = true
        _ = store.apply(start, now: start.timestamp)
        var done = AgentEvent(sessionId: "agy-restart", agentKind: .antigravity, eventName: "done", timestamp: at)
        done.turnResult = .completed
        let original = try XCTUnwrap(store.apply(done, now: at))
        XCTAssertEqual(original.turnEndedAt, at)

        let data = try JSONEncoder().encode(original)
        let restored = try JSONDecoder().decode(AgentSession.self, from: data)
        XCTAssertEqual(restored.turnEndedAt, at)
        XCTAssertTrue(restored.hasUnread)

        let suiteName = "agentpet.unread-autoclear.restart.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let saved = BubbleSettings(defaults: defaults)
        saved.unreadAutoClearEnabled = true
        saved.unreadAutoClearDuration = .fifteenMinutes

        let afterRestart = BubbleSettings(defaults: defaults)
        let beforeExpiry = BubblePresentation.Configuration(
            now: at.addingTimeInterval(14 * 60),
            unreadAutoClear: afterRestart.effectiveUnreadAutoClear
        )
        let afterExpiry = BubblePresentation.Configuration(
            now: at.addingTimeInterval(15 * 60),
            unreadAutoClear: afterRestart.effectiveUnreadAutoClear
        )
        XCTAssertEqual(BubblePresentation.visible([restored], settings: beforeExpiry).map(\.id), [restored.id])
        XCTAssertTrue(BubblePresentation.visible([restored], settings: afterExpiry).isEmpty)
        // Session record and unread status stay intact.
        XCTAssertTrue(restored.hasUnread)
        XCTAssertNil(restored.readAt)
        XCTAssertEqual(MenuContentView.listedSessions([restored]).map(\.id), [restored.id])
    }

    func testReadResultRetentionAndManualClearKeepIndependentSemantics() {
        var read = completedUnread(.codex, id: "read-item", endedAt: at)
        read.readThroughVersion = 1
        read.readAt = at.addingTimeInterval(10)
        read.readDisplayRevision = read.displayRevision ?? 0

        // Once read, unread auto-clear no longer governs it; readResultRetention does.
        XCTAssertNil(BubblePresentation.unreadSuccessDeadline(read, autoClear: .fifteenMinutes))
        XCTAssertEqual(BubblePresentation.readResultDeadline(read, retention: .fiveSeconds), at.addingTimeInterval(15))

        let config = BubblePresentation.Configuration(
            now: at.addingTimeInterval(14),
            readResultRetention: .fiveSeconds,
            unreadAutoClear: .fifteenMinutes
        )
        XCTAssertEqual(BubblePresentation.visible([read], settings: config).map(\.id), ["read-item"])

        // Manual clear still clears an unread item independently.
        let unread = completedUnread(.codex, id: "manual-item", endedAt: at)
        var dismissal = EndedTaskDismissalState()
        dismissal.dismiss([unread], now: at.addingTimeInterval(5))
        XCTAssertTrue(dismissal.visible([unread], now: at.addingTimeInterval(5)).isEmpty)
    }

    func testLateAndDuplicateSameTurnEventsDoNotResetSuccessCountdownAcrossAgents() throws {
        // 1. Antigravity: late tool hook or duplicate done after .completed must not reopen or reset turnEndedAt.
        let agyStore = SessionStore()
        var agyStart = AgentEvent(sessionId: "agy-late", agentKind: .antigravity, eventName: "working", timestamp: at)
        agyStart.antigravityNewInvocation = true
        _ = agyStore.apply(agyStart, now: at)
        var agyDone = AgentEvent(sessionId: "agy-late", agentKind: .antigravity, eventName: "done", timestamp: at.addingTimeInterval(10))
        agyDone.turnResult = .completed
        let completedAgy = try XCTUnwrap(agyStore.apply(agyDone, now: agyDone.timestamp))
        XCTAssertEqual(completedAgy.turnEndedAt, at.addingTimeInterval(10))

        let lateAgyTool = AgentEvent(sessionId: "agy-late", agentKind: .antigravity, eventName: "working", timestamp: at.addingTimeInterval(15))
        XCTAssertNil(agyStore.apply(lateAgyTool, now: lateAgyTool.timestamp))
        var dupAgyDone = AgentEvent(sessionId: "agy-late", agentKind: .antigravity, eventName: "done", timestamp: at.addingTimeInterval(20))
        dupAgyDone.turnResult = .completed
        XCTAssertNil(agyStore.apply(dupAgyDone, now: dupAgyDone.timestamp))
        XCTAssertEqual(agyStore.session(id: "agy-late")?.state, .done)
        XCTAssertEqual(agyStore.session(id: "agy-late")?.taskResult, .completed)
        XCTAssertEqual(agyStore.session(id: "agy-late")?.turnEndedAt, at.addingTimeInterval(10))

        // Genuine new invocation reopens cleanly.
        var nextAgy = AgentEvent(sessionId: "agy-late", agentKind: .antigravity, eventName: "working", timestamp: at.addingTimeInterval(25))
        nextAgy.antigravityNewInvocation = true
        let reopenedAgy = try XCTUnwrap(agyStore.apply(nextAgy, now: nextAgy.timestamp))
        XCTAssertEqual(reopenedAgy.state, .working)
        XCTAssertNil(reopenedAgy.turnEndedAt)

        // 2. Codex: duplicate lifecycle completion and late hooks cannot reset turnEndedAt.
        let codexStore = SessionStore()
        _ = codexStore.apply(AgentEvent(sessionId: "codex-late", agentKind: .codex, eventName: "UserPromptSubmit", timestamp: at), now: at)
        _ = codexStore.reconcileCodexLifecycle(id: "codex-late", event: .init(turnID: "t1", timestamp: at.addingTimeInterval(1), startedAt: at, result: nil))
        _ = codexStore.reconcileCodexLifecycle(id: "codex-late", event: .init(turnID: "t1", timestamp: at.addingTimeInterval(10), startedAt: at, result: .completed))
        XCTAssertNil(codexStore.reconcileCodexLifecycle(id: "codex-late", event: .init(turnID: "t1", timestamp: at.addingTimeInterval(40), startedAt: at, result: .completed)))
        XCTAssertNil(codexStore.apply(AgentEvent(sessionId: "codex-late", agentKind: .codex, eventName: "PostToolUse", timestamp: at.addingTimeInterval(50)), now: at.addingTimeInterval(50)))
        XCTAssertEqual(codexStore.session(id: "codex-late")?.turnEndedAt, at.addingTimeInterval(10))

        // 3. OpenCode: duplicate done and late working cannot reset turnEndedAt.
        let ocStore = SessionStore()
        var ocStart = AgentEvent(sessionId: "ses_late", agentKind: .opencode, eventName: "working", timestamp: at)
        ocStart.opencodeTurnID = "t1"; ocStart.opencodeNewTurn = true
        _ = ocStore.apply(ocStart, now: at)
        var ocDone = AgentEvent(sessionId: "ses_late", agentKind: .opencode, eventName: "done", timestamp: at.addingTimeInterval(10))
        ocDone.opencodeTurnID = "t1"; ocDone.turnResult = .completed
        _ = ocStore.apply(ocDone, now: ocDone.timestamp)
        var ocDup = ocDone; ocDup.timestamp = at.addingTimeInterval(30)
        XCTAssertNil(ocStore.apply(ocDup, now: ocDup.timestamp))
        var ocLateWork = AgentEvent(sessionId: "ses_late", agentKind: .opencode, eventName: "working", timestamp: at.addingTimeInterval(35))
        ocLateWork.opencodeTurnID = "t1"
        XCTAssertNil(ocStore.apply(ocLateWork, now: ocLateWork.timestamp))
        XCTAssertEqual(ocStore.session(id: "ses_late")?.turnEndedAt, at.addingTimeInterval(10))

        // 4. DSH: duplicate same-turn completed observation or late working cannot reset turnEndedAt.
        let dshStore = SessionStore()
        let hostID = UUID().uuidString
        let profileID = String(repeating: "b", count: 24)
        func dshEvent(rev: Int, phase: DSHObservation.Phase, result: DSHObservation.Result?, ended: Date?, ts: Date) -> AgentEvent {
            let obs = DSHObservation(schema: 1, profileID: profileID, hostID: hostID, hostStartedAt: at.addingTimeInterval(-100),
                nativeSessionID: "s1", revision: rev, nativeSeq: rev, turn: 1, phase: phase, result: result, pending: [],
                startedAt: at, endedAt: ended, baseline: false, heartbeat: false, gap: false, navigationSocket: nil)
            var e = AgentEvent(sessionId: obs.sessionKey, agentKind: .dsh, eventName: "dsh/observation", timestamp: ts)
            e.dsh = obs
            return e
        }
        let dshDone = dshEvent(rev: 1, phase: .done, result: .completed, ended: at.addingTimeInterval(10), ts: at.addingTimeInterval(10))
        _ = dshStore.apply(dshDone, now: dshDone.timestamp)
        let dshLateWork = dshEvent(rev: 2, phase: .working, result: nil, ended: nil, ts: at.addingTimeInterval(15))
        XCTAssertNil(dshStore.apply(dshLateWork, now: dshLateWork.timestamp))
        let dshDupDone = dshEvent(rev: 3, phase: .done, result: .completed, ended: at.addingTimeInterval(45), ts: at.addingTimeInterval(45))
        _ = dshStore.apply(dshDupDone, now: dshDupDone.timestamp)
        XCTAssertEqual(dshStore.session(id: dshDone.sessionId)?.turnEndedAt, at.addingTimeInterval(10))

        // 5. Pi: duplicate done after .completed cannot reset turnEndedAt or erase piTurnResult.
        let piStore = SessionStore()
        _ = piStore.apply(AgentEvent(sessionId: "pi-late", agentKind: .pi, eventName: "working", timestamp: at), now: at)
        var piDone = AgentEvent(sessionId: "pi-late", agentKind: .pi, eventName: "done", timestamp: at.addingTimeInterval(10))
        piDone.turnResult = .completed
        _ = piStore.apply(piDone, now: piDone.timestamp)
        var piDup = AgentEvent(sessionId: "pi-late", agentKind: .pi, eventName: "done", timestamp: at.addingTimeInterval(60))
        piDup.turnResult = .completed
        XCTAssertNil(piStore.apply(piDup, now: piDup.timestamp))
        XCTAssertEqual(piStore.session(id: "pi-late")?.turnEndedAt, at.addingTimeInterval(10))
        XCTAssertEqual(piStore.session(id: "pi-late")?.taskResult, .completed)
    }

    func testAntigravityRawJSONSameTurnReplayPreservesCompletedDeadlineAndAllowsNextTurn() throws {
        let store = SessionStore()
        func rawEvent(_ json: String, atOffset seconds: TimeInterval) throws -> AgentEvent {
            try XCTUnwrap(HookPayload.event(
                forAgent: .antigravity,
                stdin: Data(json.utf8),
                now: at.addingTimeInterval(seconds)
            ))
        }

        // Step 1 (t=0s): start invocation 3 with initialNumSteps 41.
        let start1 = try rawEvent(#"{"conversationId":"agy-replay","invocationNum":3,"initialNumSteps":41}"#, atOffset: 0)
        XCTAssertEqual(start1.antigravityInvocationNum, 3)
        XCTAssertEqual(start1.antigravityInitialNumSteps, 41)
        let running1 = try XCTUnwrap(store.apply(start1, now: start1.timestamp))
        XCTAssertEqual(running1.state, .working)
        XCTAssertEqual(BubblePresentation.Row(session: running1).stateLabel, "工作中")

        // Step 2 (t=10s): turn completes (no invocationNum in Stop payload).
        let done1 = try rawEvent(#"{"conversationId":"agy-replay","fullyIdle":true}"#, atOffset: 10)
        let completed1 = try XCTUnwrap(store.apply(done1, now: done1.timestamp))
        let originalEnd = at.addingTimeInterval(10)
        let originalDeadline = originalEnd.addingTimeInterval(UnreadAutoClearDuration.fifteenMinutes.seconds)
        XCTAssertEqual(completed1.state, .done)
        XCTAssertEqual(completed1.taskResult, .completed)
        XCTAssertEqual(completed1.turnEndedAt, originalEnd)
        XCTAssertTrue(completed1.hasUnread)
        XCTAssertEqual(BubblePresentation.Row(session: completed1).stateLabel, "已完成")
        XCTAssertEqual(BubblePresentation.unreadSuccessDeadline(completed1, autoClear: .fifteenMinutes), originalDeadline)

        // Step 3 (t=20s): exact replay of step 1 start payload -> rejected.
        let replayStart = try rawEvent(#"{"conversationId":"agy-replay","invocationNum":3,"initialNumSteps":41}"#, atOffset: 20)
        XCTAssertNil(store.apply(replayStart, now: replayStart.timestamp))
        let afterStep3 = try XCTUnwrap(store.session(id: "agy-replay"))
        XCTAssertEqual(afterStep3.state, .done)
        XCTAssertEqual(BubblePresentation.Row(session: afterStep3).stateLabel, "已完成")
        XCTAssertEqual(afterStep3.turnEndedAt, originalEnd)
        XCTAssertTrue(afterStep3.hasUnread)
        XCTAssertEqual(BubblePresentation.unreadSuccessDeadline(afterStep3, autoClear: .fifteenMinutes), originalDeadline)

        // Step 4 (t=30s): exact replay of step 2 completion payload -> rejected.
        let replayDone = try rawEvent(#"{"conversationId":"agy-replay","fullyIdle":true}"#, atOffset: 30)
        XCTAssertNil(store.apply(replayDone, now: replayDone.timestamp))
        let afterStep4 = try XCTUnwrap(store.session(id: "agy-replay"))
        XCTAssertEqual(afterStep4.state, .done)
        XCTAssertEqual(BubblePresentation.Row(session: afterStep4).stateLabel, "已完成")
        XCTAssertEqual(afterStep4.turnEndedAt, originalEnd)
        XCTAssertTrue(afterStep4.hasUnread)
        XCTAssertEqual(BubblePresentation.unreadSuccessDeadline(afterStep4, autoClear: .fifteenMinutes), originalDeadline)

        // Step 5 (t=40s): genuine next turn (invocationNum: 4) -> enters working normally.
        let nextStart = try rawEvent(#"{"conversationId":"agy-replay","invocationNum":4}"#, atOffset: 40)
        let running2 = try XCTUnwrap(store.apply(nextStart, now: nextStart.timestamp))
        XCTAssertEqual(running2.state, .working)
        XCTAssertEqual(BubblePresentation.Row(session: running2).stateLabel, "工作中")
        XCTAssertNil(running2.turnEndedAt)
        XCTAssertNil(running2.taskResult)
        XCTAssertNil(BubblePresentation.unreadSuccessDeadline(running2, autoClear: .fifteenMinutes))

        // Step 6 (t=55s): next turn completes -> uses new completion timestamp for auto-clear deadline.
        let nextDone = try rawEvent(#"{"conversationId":"agy-replay","fullyIdle":true}"#, atOffset: 55)
        let completed2 = try XCTUnwrap(store.apply(nextDone, now: nextDone.timestamp))
        let newEnd = at.addingTimeInterval(55)
        let newDeadline = newEnd.addingTimeInterval(UnreadAutoClearDuration.fifteenMinutes.seconds)
        XCTAssertEqual(completed2.state, .done)
        XCTAssertEqual(completed2.taskResult, .completed)
        XCTAssertEqual(completed2.turnEndedAt, newEnd)
        XCTAssertTrue(completed2.hasUnread)
        XCTAssertEqual(BubblePresentation.unreadSuccessDeadline(completed2, autoClear: .fifteenMinutes), newDeadline)
        // Replaying the older turn 1 start after turn 2 must still be rejected.
        let staleTurn1 = try rawEvent(#"{"conversationId":"agy-replay","invocationNum":3,"initialNumSteps":41}"#, atOffset: 65)
        XCTAssertNil(store.apply(staleTurn1, now: staleTurn1.timestamp))
        XCTAssertEqual(store.session(id: "agy-replay")?.turnEndedAt, newEnd)
    }

    func testAntigravityResumedSessionWithResetInvocationNumAndHigherStepsStartsNewTurn() throws {
        let store = SessionStore()
        func rawEvent(_ json: String, atOffset seconds: TimeInterval) throws -> AgentEvent {
            try XCTUnwrap(HookPayload.event(
                forAgent: .antigravity,
                stdin: Data(json.utf8),
                now: at.addingTimeInterval(seconds)
            ))
        }

        // Turn 1 starts at invocationNum 0, initialNumSteps 1 -> completes at t=10.
        _ = try XCTUnwrap(store.apply(try rawEvent(#"{"conversationId":"agy-resume","invocationNum":0,"initialNumSteps":1}"#, atOffset: 0), now: at))
        _ = try XCTUnwrap(store.apply(try rawEvent(#"{"conversationId":"agy-resume","fullyIdle":true}"#, atOffset: 10), now: at.addingTimeInterval(10)))

        // Exact replay of invocationNum 0 / initialNumSteps 1 -> rejected.
        XCTAssertNil(store.apply(try rawEvent(#"{"conversationId":"agy-resume","invocationNum":0,"initialNumSteps":1}"#, atOffset: 15), now: at.addingTimeInterval(15)))
        XCTAssertEqual(store.session(id: "agy-resume")?.state, .done)

        // Resumed CLI/Desktop process resets invocationNum to 0 but advances initialNumSteps to 4 -> accepted.
        let resumed = try XCTUnwrap(store.apply(try rawEvent(#"{"conversationId":"agy-resume","invocationNum":0,"initialNumSteps":4}"#, atOffset: 20), now: at.addingTimeInterval(20)))
        XCTAssertEqual(resumed.state, .working)
        XCTAssertNil(resumed.turnEndedAt)

        // Turn 2 ends with failure -> replaying Turn 2 start must stay failed.
        _ = try XCTUnwrap(store.apply(try rawEvent(#"{"conversationId":"agy-resume","terminationReason":"ERROR","fullyIdle":false}"#, atOffset: 30), now: at.addingTimeInterval(30)))
        XCTAssertNil(store.apply(try rawEvent(#"{"conversationId":"agy-resume","invocationNum":0,"initialNumSteps":4}"#, atOffset: 35), now: at.addingTimeInterval(35)))
        XCTAssertEqual(store.session(id: "agy-resume")?.taskResult, .failed)

        // Turn 3 after resume/new invocation advances steps -> resumes working cleanly.
        let recovered = try XCTUnwrap(store.apply(try rawEvent(#"{"conversationId":"agy-resume","invocationNum":0,"initialNumSteps":7}"#, atOffset: 40), now: at.addingTimeInterval(40)))
        XCTAssertEqual(recovered.state, .working)
        XCTAssertNil(recovered.taskResult)
    }

    func testAntigravityRestartPersistenceAndLegacySnapshotCompatibility() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-replay-persist-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let snapshotURL = dir.appendingPathComponent("codex-sessions-v1.json")

        func rawEvent(_ json: String, atOffset seconds: TimeInterval) throws -> AgentEvent {
            try XCTUnwrap(HookPayload.event(
                forAgent: .antigravity,
                stdin: Data(json.utf8),
                now: at.addingTimeInterval(seconds)
            ))
        }

        // 1. Save completed Antigravity session and restore into a new store (simulating restart).
        let firstStore = SessionStore()
        firstStore.persistenceURL = snapshotURL
        _ = try XCTUnwrap(firstStore.apply(try rawEvent(#"{"conversationId":"agy-persist","invocationNum":3,"initialNumSteps":41}"#, atOffset: 0), now: at))
        _ = try XCTUnwrap(firstStore.apply(try rawEvent(#"{"conversationId":"agy-persist","fullyIdle":true}"#, atOffset: 10), now: at.addingTimeInterval(10)))
        let completedSnapshotData = try Data(contentsOf: snapshotURL)

        let restarted = SessionStore()
        restarted.persistenceURL = snapshotURL
        restarted.restoreCodexSessions()
        let restoredSession = try XCTUnwrap(restarted.session(id: "agy-persist"))
        XCTAssertEqual(restoredSession.antigravityInvocationNum, 3)
        XCTAssertEqual(restoredSession.antigravityInitialNumSteps, 41)
        XCTAssertEqual(restoredSession.turnEndedAt, at.addingTimeInterval(10))

        // Replay after restart stays blocked; genuine next turn opens cleanly.
        XCTAssertNil(restarted.apply(try rawEvent(#"{"conversationId":"agy-persist","invocationNum":3,"initialNumSteps":41}"#, atOffset: 20), now: at.addingTimeInterval(20)))
        XCTAssertEqual(restarted.session(id: "agy-persist")?.state, .done)
        XCTAssertEqual(restarted.session(id: "agy-persist")?.turnEndedAt, at.addingTimeInterval(10))
        let nextAfterRestart = try XCTUnwrap(restarted.apply(try rawEvent(#"{"conversationId":"agy-persist","invocationNum":4}"#, atOffset: 30), now: at.addingTimeInterval(30)))
        XCTAssertEqual(nextAfterRestart.state, .working)

        // 2. Legacy snapshot missing the new optional fields (retaining only legacy antigravityStepFloor = 40).
        var rawSnapshot = try XCTUnwrap(JSONSerialization.jsonObject(with: completedSnapshotData) as? [String: Any])
        var rows = try XCTUnwrap(rawSnapshot["sessions"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        rows[0].removeValue(forKey: "antigravityInvocationNum")
        rows[0].removeValue(forKey: "antigravityInitialNumSteps")
        rawSnapshot["sessions"] = rows
        let legacyWithFloorURL = dir.appendingPathComponent("legacy-floor.json")
        try JSONSerialization.data(withJSONObject: rawSnapshot).write(to: legacyWithFloorURL)

        let legacyFloorStore = SessionStore()
        legacyFloorStore.persistenceURL = legacyWithFloorURL
        legacyFloorStore.restoreCodexSessions()
        let legacyFloorSession = try XCTUnwrap(legacyFloorStore.session(id: "agy-persist"))
        XCTAssertNil(legacyFloorSession.antigravityInvocationNum)
        XCTAssertNil(legacyFloorSession.antigravityInitialNumSteps)
        XCTAssertEqual(legacyFloorSession.antigravityStepFloor, 40)
        XCTAssertEqual(legacyFloorSession.turnEndedAt, at.addingTimeInterval(10))
        // Even without the new fields, legacy stepFloor=40 blocks replay of initialNumSteps=41.
        XCTAssertNil(legacyFloorStore.apply(try rawEvent(#"{"conversationId":"agy-persist","invocationNum":3,"initialNumSteps":41}"#, atOffset: 20), now: at.addingTimeInterval(20)))
        XCTAssertEqual(legacyFloorStore.session(id: "agy-persist")?.state, .done)
        // Genuine next turn (higher steps) opens cleanly.
        let legacyResumed = try XCTUnwrap(legacyFloorStore.apply(try rawEvent(#"{"conversationId":"agy-persist","invocationNum":4,"initialNumSteps":43}"#, atOffset: 30), now: at.addingTimeInterval(30)))
        XCTAssertEqual(legacyResumed.state, .working)

        // 3. Very old snapshot missing stepFloor and both new fields decodes cleanly and accepts next turn.
        rows[0].removeValue(forKey: "antigravityStepFloor")
        rawSnapshot["sessions"] = rows
        let oldestLegacyURL = dir.appendingPathComponent("legacy-oldest.json")
        try JSONSerialization.data(withJSONObject: rawSnapshot).write(to: oldestLegacyURL)

        let oldestStore = SessionStore()
        oldestStore.persistenceURL = oldestLegacyURL
        oldestStore.restoreCodexSessions()
        let oldestSession = try XCTUnwrap(oldestStore.session(id: "agy-persist"))
        XCTAssertNil(oldestSession.antigravityStepFloor)
        XCTAssertNil(oldestSession.antigravityInvocationNum)
        XCTAssertNil(oldestSession.antigravityInitialNumSteps)
        XCTAssertEqual(oldestSession.turnEndedAt, at.addingTimeInterval(10))
        let oldestNext = try XCTUnwrap(oldestStore.apply(try rawEvent(#"{"conversationId":"agy-persist","invocationNum":4}"#, atOffset: 30), now: at.addingTimeInterval(30)))
        XCTAssertEqual(oldestNext.state, .working)
    }

    func testTeamAggregatedBubbleDoesNotSwallowPendingRemindersWhenOneMemberSuccessExpires() throws {
        let now = at.addingTimeInterval(20 * 60) // 20 minutes after completion -> past 15m auto-clear
        let config = BubblePresentation.Configuration(now: now, unreadAutoClear: .fifteenMinutes)

        // 1. AO Team: leader's success timed out, worker has pending approval / AO attention reminder -> Team stays visible.
        func aoMember(_ id: String, role: AOHostRole, state: AgentState, activity: AOHostActivity = .idle) -> AgentSession {
            var s = AgentSession(id: id, agentKind: .codex, state: state, source: .hook, updatedAt: at)
            s.aoBinding = AOBinding(sessionID: id, projectID: "proj-1", agentKind: .codex,
                                    origin: .hookEnvironment, boundAt: at)
            s.aoObservation = AOHostObservation(
                sessionID: id, projectID: "proj-1", projectName: "Team AO",
                role: role, harness: "codex", displayName: id,
                status: activity == .idle ? "idle" : "working",
                activity: activity, activityAt: at, isTerminated: false,
                createdAt: at, updatedAt: at, observedAt: now.addingTimeInterval(-1),
                instanceID: "apprun-123456", available: true,
                orchestration: .init(teamID: "proj-1", teamName: "Team AO",
                                     role: role == .orchestrator ? .lead : .teammate)
            )
            return s
        }

        var aoLead = aoMember("ao-lead", role: .orchestrator, state: .done)
        aoLead.codexTurnResult = .completed; aoLead.notificationVersion = 1
        aoLead.turnStartedAt = at.addingTimeInterval(-20); aoLead.turnEndedAt = at

        // Quiet AO Team with only timed-out lead hides cleanly.
        XCTAssertTrue(BubblePresentation.groups([aoLead], settings: config).isEmpty)

        // Add worker with pending approval -> Team stays visible and keeps waiting state.
        var aoWaitingWorker = aoMember("ao-worker-wait", role: .worker, state: .waiting, activity: .waitingInput)
        aoWaitingWorker.pendingApproval = .init(requestId: "req-ao", toolName: "Bash", summary: "run")
        aoWaitingWorker.notificationVersion = 1
        let groupsWithApproval = BubblePresentation.groups([aoLead, aoWaitingWorker], settings: config)
        XCTAssertEqual(groupsWithApproval.count, 1)
        XCTAssertEqual(groupsWithApproval[0].team?.memberState, .waiting)

        // Add worker with unread AO attention receipt -> Team stays visible and retains receipt.
        var aoReminderWorker = aoMember("ao-worker-rem", role: .worker, state: .idle, activity: .idle)
        var waitingObs = try XCTUnwrap(aoReminderWorker.aoObservation)
        waitingObs.activity = .waitingInput
        aoReminderWorker.aoAttentionReceipts = [
            AOAttentionReceipt(observation: waitingObs, version: 1, readThroughVersion: 0,
                               readAt: nil, waitingAt: at, instanceID: "apprun-123456",
                               lastWasWaiting: true, latestUpdatedAt: at)
        ]
        let groupsWithReceipt = BubblePresentation.groups([aoLead, aoReminderWorker], settings: config)
        XCTAssertEqual(groupsWithReceipt.count, 1)
        XCTAssertEqual(groupsWithReceipt[0].team?.aoAttentionReceipts.filter(\.hasUnread).count, 1)

        // 2. AionUI Team: leader's success timed out, teammate has pending choice/approval -> Team stays visible.
        func aionMember(_ id: String, role: AionUiConversation.TeamRole, state: AgentState) -> AgentSession {
            var s = AgentSession(id: id, agentKind: .codex, state: state, source: .hook, updatedAt: at)
            s.aionUiConversation = .init(id: "chat-" + id, nativeSessionID: id, agentKind: .codex,
                                         teamID: "team-1", teamName: "Team Aion", teamRole: role)
            s.aionUiVerification = .init(conversationID: "chat-" + id, teamID: "team-1", teamRole: role,
                                         sessionCreatedAt: s.createdAt, verifiedAt: now,
                                         launchEpoch: AionUiVerificationLaunch.epoch)
            return s
        }
        var aionLead = aionMember("aion-lead", role: .lead, state: .done)
        aionLead.codexTurnResult = .completed; aionLead.notificationVersion = 1
        aionLead.turnStartedAt = at.addingTimeInterval(-20); aionLead.turnEndedAt = at

        // Alone -> timed-out leader hides cleanly.
        XCTAssertTrue(BubblePresentation.groups([aionLead], settings: config).isEmpty)

        // With teammate waiting for human choice -> Team bubble is NOT swallowed.
        var aionMate = aionMember("aion-mate", role: .teammate, state: .waiting)
        aionMate.humanRequests = [.init(id: "choice-1", kind: .choice, createdAt: at)]
        let aionGroups = BubblePresentation.groups([aionLead, aionMate], settings: config)
        XCTAssertEqual(aionGroups.count, 1)
        XCTAssertEqual(aionGroups[0].id, "team-team-1")
    }

    @MainActor
    func testRealTimerAutomaticallyRefreshesWithoutNewEventsAndFencesOldTurnCallback() {
        // Session finished 14m 59.8s ago -> expires in ~0.2s on real wall clock with NO new events.
        let now = Date()
        let almostExpired = completedUnread(.codex, id: "timer-item",
                                            endedAt: now.addingTimeInterval(-(UnreadAutoClearDuration.fifteenMinutes.seconds - 0.2)),
                                            startedAt: now.addingTimeInterval(-950))
        let deadline = BubblePresentation.nextExpiryDeadline([almostExpired], retention: .threeSeconds,
                                                             unreadAutoClear: .fifteenMinutes, now: now)
        XCTAssertNotNil(deadline)
        XCTAssertEqual(BubblePresentation.visible([almostExpired], settings: .init(now: now, unreadAutoClear: .fifteenMinutes)).count, 1)

        let scheduler = BubbleExpiryScheduler()
        let fired = expectation(description: "expiry timer fired without new hooks, mouse or settings changes")
        var visibleAfterFire: [AgentSession] = [almostExpired]
        scheduler.schedule(deadline: deadline, now: now) {
            visibleAfterFire = BubblePresentation.visible([almostExpired],
                settings: .init(now: Date(), unreadAutoClear: .fifteenMinutes))
            fired.fulfill()
        }
        wait(for: [fired], timeout: 2.0)
        XCTAssertTrue(visibleAfterFire.isEmpty, "Bubble must collapse automatically on expiry")

        // Verify an old turn's scheduled callback is fenced and cannot hide a newly started turn.
        let fenceScheduler = BubbleExpiryScheduler()
        var staleCallbackRan = false
        let t0 = Date()
        fenceScheduler.schedule(deadline: t0.addingTimeInterval(0.08), now: t0) {
            staleCallbackRan = true
        }
        // New turn starts before old turn's timer fires -> reschedules with nil deadline (working has no deadline).
        var newTurn = almostExpired
        newTurn.state = .working
        newTurn.codexTurnResult = nil
        newTurn.turnEndedAt = nil
        let nextDeadline = BubblePresentation.nextExpiryDeadline([newTurn], retention: .threeSeconds,
                                                                 unreadAutoClear: .fifteenMinutes, now: Date())
        XCTAssertNil(nextDeadline)
        fenceScheduler.schedule(deadline: nextDeadline, now: Date()) {}

        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        XCTAssertFalse(staleCallbackRan, "Superseded old-turn expiry callback must not fire")
        XCTAssertEqual(BubblePresentation.visible([newTurn], settings: .init(now: Date(), unreadAutoClear: .fifteenMinutes)).map(\.id), [newTurn.id])
    }

    func testAllFourLocalizationsIncludeUnreadAutoClearCopy() throws {
        let localizationsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Localizations")
        let requiredKeys = [
            "Auto-clear unread tasks",
            "Auto-clear after",
            "15 minutes",
            "30 minutes",
            "1 hour",
            "3 hours",
            "The shorter timer applies only to unread successes in the desktop bubble. All ended unread tasks disappear from task lists after 24 hours.",
        ]
        for locale in ["en", "vi", "zh-Hans", "zh-Hant"] {
            let path = localizationsDir.appendingPathComponent("\(locale).lproj/Localizable.strings")
            let dict = try XCTUnwrap(NSDictionary(contentsOf: path) as? [String: String], "Failed to parse \(locale)")
            for key in requiredKeys {
                let value = dict[key]
                XCTAssertNotNil(value, "\(locale) missing key \(key)")
                XCTAssertFalse(value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true, "\(locale) empty value for \(key)")
            }
        }
    }
}

@MainActor
final class UnreadAutoClearUITests: XCTestCase {
    override nonisolated func setUpWithError() throws { try TestIsolation.require() }

    private func mountOffscreen<V: View>(_ view: V, size: CGSize? = nil) -> (NSWindow, NSHostingView<V>) {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: view)
        let targetSize = size ?? host.fittingSize
        host.setFrameSize(targetSize)
        let window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -10_000, y: -10_000), size: targetSize),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        if let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: image)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        host.layoutSubtreeIfNeeded()
        return (window, host)
    }

    private func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    func testBubbleSettingsViewShowsDurationPickerOnlyWhenEnabled() throws {
        let suiteName = "agentpet.unread-autoclear.ui.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        func popUps(in host: NSView) -> [NSPopUpButton] {
            descendants(host).compactMap { $0 as? NSPopUpButton }
        }
        func commitDisplay(_ host: NSView) {
            host.layoutSubtreeIfNeeded()
            if let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: image)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            host.layoutSubtreeIfNeeded()
        }

        let isolated = BubbleSettings(defaults: defaults)
        let (window, host) = mountOffscreen(BubbleSettingsView(settings: isolated), size: CGSize(width: 520, height: 760))
        defer { window.close() }

        XCTAssertFalse(isolated.unreadAutoClearEnabled)
        let offPopUpIDs = Set(popUps(in: host).map(ObjectIdentifier.init))

        // Turn on -> 4-tier picker appears with 30 minutes selected by default.
        isolated.unreadAutoClearEnabled = true
        commitDisplay(host)
        let onPopUps = popUps(in: host)
        XCTAssertEqual(onPopUps.count, offPopUpIDs.count + 1)
        let addedPopUp = try XCTUnwrap(onPopUps.first { !offPopUpIDs.contains(ObjectIdentifier($0)) })
        XCTAssertEqual(addedPopUp.title, UnreadAutoClearDuration.thirtyMinutes.displayName)

        // Switch to 1 hour, toggle off, toggle back on -> remembers 1 hour.
        isolated.unreadAutoClearDuration = .oneHour
        commitDisplay(host)
        XCTAssertEqual(isolated.unreadAutoClearDuration, .oneHour)
        XCTAssertEqual(addedPopUp.title, UnreadAutoClearDuration.oneHour.displayName)

        isolated.unreadAutoClearEnabled = false
        commitDisplay(host)
        XCTAssertEqual(popUps(in: host).count, offPopUpIDs.count)

        isolated.unreadAutoClearEnabled = true
        commitDisplay(host)
        let reEnabledPopUps = popUps(in: host)
        XCTAssertEqual(reEnabledPopUps.count, offPopUpIDs.count + 1)
        let restoredPopUp = try XCTUnwrap(reEnabledPopUps.first { !offPopUpIDs.contains(ObjectIdentifier($0)) })
        XCTAssertEqual(restoredPopUp.title, UnreadAutoClearDuration.oneHour.displayName)
        XCTAssertEqual(isolated.unreadAutoClearDuration, .oneHour)
    }

    func testOffscreenBubbleAutoCollapsesOnRealTimerWithoutNewEvents() throws {
        let settings = BubbleSettings.shared
        let saved = (settings.unreadAutoClearEnabled, settings.unreadAutoClearDuration,
                     settings.hiddenKinds, settings.minStateFilter, settings.displayMode, settings.sessionGrouping)
        defer {
            settings.unreadAutoClearEnabled = saved.0
            settings.unreadAutoClearDuration = saved.1
            settings.hiddenKinds = saved.2
            settings.minStateFilter = saved.3
            settings.displayMode = saved.4
            settings.sessionGrouping = saved.5
        }
        settings.hiddenKinds = []
        settings.minStateFilter = .all
        settings.displayMode = .list
        settings.sessionGrouping = .allSessions
        settings.unreadAutoClearEnabled = true
        settings.unreadAutoClearDuration = .fifteenMinutes

        let finishedAt = Date()
        var session = AgentSession(id: "live-timer-bubble", agentKind: .codex, project: "/fixture/live",
                                   title: "Almost Expired", state: .done, message: "本轮已完成",
                                   source: .hook, updatedAt: finishedAt)
        session.codexTurnID = "turn-live"
        session.codexTurnResult = .completed
        session.notificationVersion = 1
        session.turnStartedAt = finishedAt.addingTimeInterval(-30)
        session.turnEndedAt = finishedAt

        let model = PetWindowModel(key: "live-timer-test", petID: "whale", mood: .done, sessions: [session])
        let (window, host) = mountOffscreen(PetMessagesView(model: model))
        defer { window.close() }
        XCTAssertTrue(PetMessagesView.hasContent(model))
        XCTAssertGreaterThan(host.fittingSize.height, 20)

        // Window creation and the initial render are outside the expiry budget.
        let now = Date()
        let recentEnd = now.addingTimeInterval(0.25 - settings.unreadAutoClearDuration.seconds)
        session.turnStartedAt = recentEnd.addingTimeInterval(-30)
        session.turnEndedAt = recentEnd
        model.sessions = [session]
        let scheduler = BubbleExpiryScheduler()
        let deadline = try XCTUnwrap(BubblePresentation.nextExpiryDeadline(
            [session], retention: settings.readResultRetention,
            unreadAutoClear: settings.effectiveUnreadAutoClear, now: now))
        let collapsed = expectation(description: "offscreen task bubble collapsed on real expiry timer")
        scheduler.schedule(deadline: deadline, now: Date()) {
            // Mirrors AppDaemon.refresh() pushing the same unchanged session array to PetWindowModel.
            model.sessions = [session]
            collapsed.fulfill()
        }
        wait(for: [collapsed], timeout: 2.0)
        XCTAssertTrue(NativeTestWait.until {
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height <= 1
        }, "The timer refresh must remove the bubble layout")
        XCTAssertFalse(PetMessagesView.hasContent(model), "Bubble must collapse automatically on expiry with no new hooks/mouse/settings")
        XCTAssertEqual(host.fittingSize.height, 0, accuracy: 1)
        // Session itself and unread status stay intact.
        XCTAssertTrue(session.hasUnread)
        XCTAssertEqual(MenuContentView.listedSessions([session]).map(\.id), [session.id])
    }

    func testOffscreenBubbleAutoClearsAndRestoresWhileMenuBarRetainsUnreadSession() {
        let settings = BubbleSettings.shared
        let saved = (settings.unreadAutoClearEnabled, settings.unreadAutoClearDuration,
                     settings.hiddenKinds, settings.minStateFilter, settings.displayMode, settings.sessionGrouping)
        defer {
            settings.unreadAutoClearEnabled = saved.0
            settings.unreadAutoClearDuration = saved.1
            settings.hiddenKinds = saved.2
            settings.minStateFilter = saved.3
            settings.displayMode = saved.4
            settings.sessionGrouping = saved.5
        }
        settings.hiddenKinds = []
        settings.minStateFilter = .all
        settings.displayMode = .list
        settings.sessionGrouping = .allSessions
        settings.unreadAutoClearEnabled = true
        settings.unreadAutoClearDuration = .fifteenMinutes

        let now = Date()
        var session = AgentSession(id: "menu-unread", agentKind: .codex, project: "/fixture/demo",
                                   title: "Completed Demo", state: .done, message: "本轮已完成",
                                   source: .hook, updatedAt: now.addingTimeInterval(-1200))
        session.codexTurnID = "turn-1"
        session.codexTurnResult = .completed
        session.notificationVersion = 1
        session.turnStartedAt = now.addingTimeInterval(-1230)
        session.turnEndedAt = now.addingTimeInterval(-1200) // 20m ago

        let model = PetWindowModel(key: "offscreen-test", petID: "whale", mood: .done, sessions: [session])
        let (bubbleWindow, bubbleHost) = mountOffscreen(PetMessagesView(model: model))
        defer { bubbleWindow.close() }
        XCTAssertFalse(PetMessagesView.hasContent(model), "20m-old unread success must be hidden under 15m auto-clear")
        XCTAssertEqual(bubbleHost.fittingSize.height, 0, accuracy: 1)

        // Lengthen to 30m -> desktop bubble immediately has content and non-zero rendered height again.
        settings.unreadAutoClearDuration = .thirtyMinutes
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        bubbleHost.layoutSubtreeIfNeeded()
        XCTAssertTrue(PetMessagesView.hasContent(model), "Lengthening to 30m must immediately restore the 20m-old bubble")
        XCTAssertGreaterThan(bubbleHost.fittingSize.height, 20)

        // Shorten back to 15m -> hidden from desktop bubble again.
        settings.unreadAutoClearDuration = .fifteenMinutes
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        bubbleHost.layoutSubtreeIfNeeded()
        XCTAssertFalse(PetMessagesView.hasContent(model))
        XCTAssertEqual(bubbleHost.fittingSize.height, 0, accuracy: 1)

        // The task remains listed as unread after its desktop bubble expires.
        XCTAssertTrue(session.hasUnread)
        XCTAssertNil(session.readAt)
        XCTAssertEqual(MenuContentView.listedSessions([session]).map(\.id), [session.id])
    }
}
