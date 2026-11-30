import CSQLite
import Foundation
import XCTest
@testable import AgentPetCore
@testable import agentpet

@MainActor
final class AntigravityInputObservationTests: XCTestCase {
    func testActiveChoiceUsesWALWhenHistoryAlreadyFillsObserverCapacity() throws {
        try TestIsolation.require()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let at = Date()
        let history = (0..<64).map { _ in
            AgentSession(id: UUID().uuidString.lowercased(), agentKind: .antigravity,
                         state: .idle, source: .hook, updatedAt: at)
        }
        let currentID = UUID().uuidString.lowercased()
        let store = SessionStore()
        let historiesByID = Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) })
        var changes: [HumanIntervention.Action] = []
        let coordinator = SessionObservationCoordinator(current: { store.session(id: $0) ?? historiesByID[$0] },
            receive: { _ in }, human: { id, kind, change, time in
                XCTAssertEqual(id, currentID)
                var event = AgentEvent(sessionId: id, agentKind: kind, eventName: "HumanInput", timestamp: time)
                event.humanIntervention = change
                store.apply(event, now: time)
                changes.append(change.action)
            }, agyInputPath: { root.appendingPathComponent($0 + ".db").path })
        defer { coordinator.stop() }
        coordinator.reconcile(history)

        let path = root.appendingPathComponent(currentID + ".db").path
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_open(path, &database), SQLITE_OK)
        func sql(_ statement: String) {
            XCTAssertEqual(sqlite3_exec(database, statement, nil, nil, nil), SQLITE_OK)
        }
        sql("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
        sql("CREATE TABLE steps(idx INTEGER PRIMARY KEY,step_type INTEGER,status INTEGER,metadata BLOB,step_payload BLOB)")
        let metadata = Data([0x62, 9]) + Data("execution".utf8)
            + Data([0x22, 0x0e, 0x12, 0x0c]) + Data("ask_question".utf8)
        let meta = metadata.map { String(format: "%02x", $0) }.joined()
        sql("INSERT INTO steps VALUES(2,132,9,X'\(meta)',X'0884012009')")
        XCTAssertEqual(AntigravityHumanInput.read(path: path)?.first?.kind, .choice)

        store.apply(AgentEvent(sessionId: currentID, agentKind: .antigravity, eventName: "working", timestamp: at), now: at)
        coordinator.reconcile(history + [try XCTUnwrap(store.session(id: currentID))])
        guard NativeTestWait.until({ changes == [.asked] }) else {
            return XCTFail("A current agy session must receive a choice when 64 older sessions are already watched")
        }
        XCTAssertEqual(store.session(id: currentID)?.indicator, .attention)

        sql("UPDATE steps SET status=3, step_payload=X'0884012003' WHERE idx=2")
        XCTAssertTrue(NativeTestWait.until { changes == [.asked, .resolved] })
        XCTAssertEqual(store.session(id: currentID)?.indicator, .running)
    }

    func testDesktopAndCLISessionsObserveSeparateDataRootsForChoicePermissionSpeechAndStop() throws {
        try TestIsolation.require()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cliHome = root.appendingPathComponent("antigravity-cli")
        let desktopHome = root.appendingPathComponent("antigravity")
        try FileManager.default.createDirectory(at: cliHome.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: desktopHome.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let desktopID = UUID().uuidString.lowercased()
        let cliID = UUID().uuidString.lowercased()
        let desktopDBPath = desktopHome.appendingPathComponent("conversations/\(desktopID).db").path
        let cliDBPath = cliHome.appendingPathComponent("conversations/\(cliID).db").path

        var desktopDB: OpaquePointer?; var cliDB: OpaquePointer?
        defer { if let desktopDB { sqlite3_close(desktopDB) }; if let cliDB { sqlite3_close(cliDB) } }
        XCTAssertEqual(sqlite3_open(desktopDBPath, &desktopDB), SQLITE_OK)
        XCTAssertEqual(sqlite3_open(cliDBPath, &cliDB), SQLITE_OK)
        func sql(_ db: OpaquePointer?, _ s: String) {
            XCTAssertEqual(sqlite3_exec(db, s, nil, nil, nil), SQLITE_OK)
        }
        func vint(_ input: UInt64) -> Data {
            var n = input; var d = Data()
            repeat { let b = UInt8(n & 127); n >>= 7; d.append(b | (n == 0 ? 0 : 128)) } while n != 0
            return d
        }
        func field(_ n: Int, _ data: Data) -> Data { vint(UInt64(n << 3 | 2)) + vint(UInt64(data.count)) + data }
        func scalar(_ n: Int, _ value: UInt64) -> Data { vint(UInt64(n << 3)) + vint(value) }
        func ts(_ date: Date) -> Data {
            let t = date.timeIntervalSince1970, s = floor(t)
            return scalar(1, UInt64(s)) + scalar(2, UInt64((t - s) * 1e9))
        }
        func hex(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
        for db in [desktopDB, cliDB] {
            sql(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
            sql(db, "CREATE TABLE steps(idx INTEGER PRIMARY KEY,step_type INTEGER,status INTEGER,metadata BLOB,step_payload BLOB)")
            sql(db, "CREATE TABLE executor_metadata(idx INTEGER PRIMARY KEY,data BLOB)")
            let exec = scalar(1, 4) + scalar(3, 0) + field(9, Data("exec-1".utf8))
            sql(db, "INSERT INTO executor_metadata VALUES(0,X'\(hex(exec))')")
        }

        let store = SessionStore()
        var desktopChanges: [(HumanIntervention.Action, HumanRequest.Kind?)] = []
        var cliChanges: [(HumanIntervention.Action, HumanRequest.Kind?)] = []
        var speechTexts: [(String, String)] = []
        let coordinator = SessionObservationCoordinator(
            current: { store.session(id: $0) },
            receive: { observation in _ = store.apply(observation) },
            human: { id, kind, change, time in
                var event = AgentEvent(sessionId: id, agentKind: kind, eventName: "HumanInput", timestamp: time)
                event.humanIntervention = change
                store.apply(event, now: time)
                if id == desktopID { desktopChanges.append((change.action, change.requests.first?.kind)) }
                if id == cliID { cliChanges.append((change.action, change.requests.first?.kind)) }
            },
            agyMessage: { id, message in speechTexts.append((id, message.text)) },
            agySessionDatabasePath: { session in
                AntigravityHumanInput.databasePath(for: session, cliHome: cliHome.path, desktopHome: desktopHome.path)
            }
        )
        defer { coordinator.stop() }
        coordinator.setMessagesEnabled(true)

        let t0 = Date()
        var desktopStart = AgentEvent(sessionId: desktopID, agentKind: .antigravity, eventName: "working", timestamp: t0)
        desktopStart.antigravityDesktop = true; desktopStart.antigravityNewInvocation = true; desktopStart.antigravityStepFloor = 1
        var cliStart = AgentEvent(sessionId: cliID, agentKind: .antigravity, eventName: "working", timestamp: t0)
        cliStart.antigravityDesktop = false; cliStart.antigravityNewInvocation = true; cliStart.antigravityStepFloor = 1
        store.apply(desktopStart, now: t0)
        store.apply(cliStart, now: t0)
        coordinator.reconcile(store.sessions)

        // 1. Desktop WAL choice (multi-select ask_question) reaches ONLY desktop session
        let askMeta = field(12, Data("exec-1".utf8)) + field(1, ts(t0)) + field(4, field(1, Data("c1".utf8)) + field(2, Data("ask_question".utf8)))
        let askReq = field(22, field(1, Data("Q".utf8)))
        let askPayload = scalar(1, 132) + scalar(4, 9) + field(56, askReq)
        sql(desktopDB, "INSERT OR REPLACE INTO steps VALUES(2,132,9,X'\(hex(askMeta))',X'\(hex(askPayload))')")
        XCTAssertTrue(NativeTestWait.until { desktopChanges.count == 1 })
        XCTAssertEqual(desktopChanges.first?.0, .asked)
        XCTAssertEqual(desktopChanges.first?.1, .choice)
        XCTAssertTrue(cliChanges.isEmpty)
        XCTAssertEqual(store.session(id: desktopID)?.indicator, .attention)

        // 2. Desktop skipped choice while RUNNING clears waiting without re-asking
        let skippedResp = field(147, field(1, askReq) + field(2, field(22, scalar(2, 1))))
        let skippedPayload = scalar(1, 132) + scalar(4, 2) + field(56, askReq) + skippedResp
        sql(desktopDB, "INSERT OR REPLACE INTO steps VALUES(2,132,2,X'\(hex(askMeta))',X'\(hex(skippedPayload))')")
        XCTAssertTrue(NativeTestWait.until { desktopChanges.count == 2 })
        XCTAssertEqual(desktopChanges[1].0, .resolved)
        XCTAssertEqual(store.session(id: desktopID)?.indicator, .running)

        // 3. Desktop WAL speech (PLANNER_RESPONSE) arrives on desktop session only
        let speechNow = Date()
        let speechMeta = field(12, Data("exec-1".utf8)) + field(1, ts(t0)) + field(6, ts(speechNow)) + field(7, ts(speechNow)) + field(8, ts(speechNow))
        let speechPayload = scalar(1, 15) + scalar(4, 3) + field(20, field(1, Data("桌面进度播报".utf8)) + field(3, Data("PRIVATE".utf8)))
        sql(desktopDB, "INSERT OR REPLACE INTO steps VALUES(3,15,3,X'\(hex(speechMeta))',X'\(hex(speechPayload))')")
        XCTAssertTrue(NativeTestWait.until { speechTexts.contains { $0.0 == desktopID && $0.1 == "桌面进度播报" } })

        // 4. CLI WAL permission reaches ONLY CLI session
        let permMeta = field(12, Data("exec-1".utf8)) + field(1, ts(t0)) + field(4, field(1, Data("c2".utf8)) + field(2, Data("run_command".utf8)))
        let permPayload = scalar(1, 132) + scalar(4, 9) + field(56, field(21, Data([8, 1])))
        sql(cliDB, "INSERT OR REPLACE INTO steps VALUES(2,132,9,X'\(hex(permMeta))',X'\(hex(permPayload))')")
        XCTAssertTrue(NativeTestWait.until { cliChanges.count == 1 })
        XCTAssertEqual(cliChanges.first?.1, .permission)

        // 5. Desktop permission waiting -> manual stop via WAL executor_metadata (reason=2) clears waiting & stops green, then next turn resumes blue
        sql(desktopDB, "INSERT OR REPLACE INTO steps VALUES(4,132,9,X'\(hex(permMeta))',X'\(hex(permPayload))')")
        XCTAssertTrue(NativeTestWait.until { desktopChanges.count == 3 })
        XCTAssertEqual(desktopChanges[2].1, .permission)
        XCTAssertEqual(store.session(id: desktopID)?.indicator, .attention)
        coordinator.reconcile(store.sessions)

        let cancelStepMeta = field(12, Data("exec-1".utf8)) + field(1, ts(Date()))
        sql(desktopDB, "INSERT OR REPLACE INTO steps VALUES(4,132,6,X'\(hex(cancelStepMeta))',X'0884012006')")
        let cancelExec = scalar(1, 2) + scalar(3, 4) + field(9, Data("exec-1".utf8))
        sql(desktopDB, "INSERT OR REPLACE INTO executor_metadata VALUES(1,X'\(hex(cancelExec))')")
        XCTAssertTrue(NativeTestWait.until { store.session(id: desktopID)?.taskResult == .cancelled })
        XCTAssertEqual(store.session(id: desktopID)?.indicator, .read)
        XCTAssertEqual(store.session(id: desktopID)?.humanRequests, [])

        var nextTurn = AgentEvent(sessionId: desktopID, agentKind: .antigravity, eventName: "working", timestamp: Date().addingTimeInterval(1))
        nextTurn.antigravityDesktop = true; nextTurn.antigravityNewInvocation = true; nextTurn.antigravityStepFloor = 5
        store.apply(nextTurn, now: nextTurn.timestamp)
        coordinator.reconcile(store.sessions)
        XCTAssertEqual(store.session(id: desktopID)?.state, .working)
        XCTAssertEqual(store.session(id: desktopID)?.indicator, .running)
    }

    func testLegacySessionUpgradingToDesktopSwitchesInputAndSpeechWatchersToDesktopRoot() throws {
        try TestIsolation.require()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cliHome = root.appendingPathComponent("antigravity-cli")
        let desktopHome = root.appendingPathComponent("antigravity")
        let id = UUID().uuidString.lowercased()
        let desktopLogs = desktopHome.appendingPathComponent("brain/\(id)/.system_generated/logs")
        try FileManager.default.createDirectory(at: cliHome.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: desktopHome.appendingPathComponent("conversations"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: desktopLogs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let desktopDBPath = desktopHome.appendingPathComponent("conversations/\(id).db").path
        var db: OpaquePointer?
        defer { if let db { sqlite3_close(db) } }
        XCTAssertEqual(sqlite3_open(desktopDBPath, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE steps(idx INTEGER PRIMARY KEY,step_type INTEGER,status INTEGER,metadata BLOB,step_payload BLOB)", nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE executor_metadata(idx INTEGER PRIMARY KEY,data BLOB)", nil, nil, nil), SQLITE_OK)

        let store = SessionStore()
        var asked = 0
        var speech: [String] = []
        let coordinator = SessionObservationCoordinator(
            current: { store.session(id: $0) },
            receive: { _ = store.apply($0) },
            human: { _, _, change, _ in if change.action == .asked { asked += 1 } },
            agyMessage: { _, message in speech.append(message.text) },
            agySessionDatabasePath: { session in
                AntigravityHumanInput.databasePath(for: session, cliHome: cliHome.path, desktopHome: desktopHome.path)
            }
        )
        defer { coordinator.stop() }
        coordinator.setMessagesEnabled(true)

        // Start as legacy session without antigravityDesktop provenance (watches CLI root initially)
        let t0 = Date()
        var legacy = AgentEvent(sessionId: id, agentKind: .antigravity, eventName: "working", timestamp: t0)
        legacy.antigravityNewInvocation = true; legacy.antigravityStepFloor = 0
        store.apply(legacy, now: t0)
        coordinator.reconcile(store.sessions)

        let meta = Data([0x62, 6]) + Data("exec-u".utf8) + Data([0x22, 0x0e, 0x12, 0x0c]) + Data("ask_question".utf8)
        let metaHex = meta.map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(sqlite3_exec(db, "INSERT INTO steps VALUES(1,132,9,X'\(metaHex)',X'0884012009')", nil, nil, nil), SQLITE_OK)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertEqual(asked, 0, "Legacy CLI watch must not read desktop DB before desktop provenance arrives")

        // Next hook brings desktop provenance -> watchers switch to desktop root and observe immediately
        let desktopAt = max(Date(), t0.addingTimeInterval(0.01))
        var desktopHook = AgentEvent(sessionId: id, agentKind: .antigravity, eventName: "working", timestamp: desktopAt)
        desktopHook.antigravityDesktop = true; desktopHook.antigravityStepFloor = 1
        store.apply(desktopHook, now: desktopHook.timestamp)
        coordinator.reconcile(store.sessions)
        XCTAssertTrue(NativeTestWait.until { asked == 1 })

        // Stop hook + desktop transcript_full.jsonl delivers final desktop speech
        let stopAt = max(Date(), desktopAt.addingTimeInterval(0.01))
        let transcript = desktopLogs.appendingPathComponent("transcript_full.jsonl")
        let row: [String: Any] = ["step_index": 2, "source": "MODEL", "type": "PLANNER_RESPONSE", "status": "DONE",
                                  "created_at": ISO8601DateFormatter().string(from: stopAt), "content": "桌面完成播报", "thinking": "PRIVATE"]
        var data = try JSONSerialization.data(withJSONObject: row); data.append(10)
        try data.write(to: transcript, options: .atomic)
        var stop = AgentEvent(sessionId: id, agentKind: .antigravity, eventName: "done", timestamp: stopAt)
        stop.antigravityDesktop = true; stop.turnResult = .completed
        store.apply(stop, now: stop.timestamp)
        coordinator.reconcile(store.sessions)
        XCTAssertTrue(NativeTestWait.until { speech == ["桌面完成播报"] })
    }
}
