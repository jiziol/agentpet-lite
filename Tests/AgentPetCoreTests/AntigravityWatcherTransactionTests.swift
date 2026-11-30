import Foundation
import XCTest
@testable import AgentPetCore
import CSQLite

private final class Probe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [UInt64] = []
    let ready = DispatchSemaphore(value: 0)
    func add() { lock.lock(); values.append(DispatchTime.now().uptimeNanoseconds); lock.unlock(); ready.signal() }
    func latest() -> UInt64 { lock.lock(); defer { lock.unlock() }; return values.last! }
    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
}
private final class InterventionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var changes: [HumanIntervention] = []
    let ready = DispatchSemaphore(value: 0)
    func add(_ change: HumanIntervention) {
        lock.lock(); changes.append(change); lock.unlock()
        ready.signal()
    }
    var values: [HumanIntervention] {
        lock.lock(); defer { lock.unlock() }
        return changes
    }
}
private final class CancellationProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [AntigravityHumanInput.Cancellation] = []
    let ready = DispatchSemaphore(value: 0)
    func add(_ value: AntigravityHumanInput.Cancellation) {
        lock.lock(); records.append(value); lock.unlock()
        ready.signal()
    }
    var last: AntigravityHumanInput.Cancellation? {
        lock.lock(); defer { lock.unlock() }
        return records.last
    }
}
private func varint(_ input: UInt64) -> Data {
    var n = input; var out = Data()
    repeat {
        let byte = UInt8(n & 127); n >>= 7
        out.append(byte | (n == 0 ? 0 : 128))
    } while n != 0
    return out
}
private func field(_ n: Int, _ data: Data) -> Data { varint(UInt64(n << 3 | 2)) + varint(UInt64(data.count)) + data }
private func hex(_ data: Data) -> String { data.map { String(format:"%02x", $0) }.joined() }
private func sql(_ db: OpaquePointer?, _ text: String) { precondition(sqlite3_exec(db, text, nil, nil, nil) == SQLITE_OK, "fixture SQL") }
private func fixture(_ path: String, cancelled: Bool) -> OpaquePointer? {
    var db: OpaquePointer?; precondition(sqlite3_open(path,&db) == SQLITE_OK)
    let meta = field(12,Data("latency-probe".utf8)) + field(1,Data([8,100]))
    let payload = Data([8,1,32,3])
    sql(db,"CREATE TABLE steps(idx INTEGER PRIMARY KEY,step_type INTEGER,status INTEGER,metadata BLOB,step_payload BLOB)")
    sql(db,"INSERT INTO steps VALUES(0,1,3,X'\(hex(meta))',X'\(hex(payload))')")
    sql(db,"CREATE TABLE executor_metadata(idx INTEGER PRIMARY KEY,data BLOB)")
    setReason(db,cancelled:cancelled)
    return db
}
private func setReason(_ db: OpaquePointer?, cancelled: Bool) {
    let data=Data([8, cancelled ? 2:4]) + field(9,Data("latency-probe".utf8))
    sql(db,"INSERT OR REPLACE INTO executor_metadata VALUES(0,X'\(hex(data))')")
}
private func enableWAL(_ db: OpaquePointer?) {
    sql(db, "PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0")
}
private func setChoice(_ db: OpaquePointer?, status: UInt8) {
    let call = field(1, Data("tool-call".utf8)) + field(2, Data("ask_question".utf8))
    let metadata = field(12, Data("latency-probe".utf8)) + field(4, call)
    let payload = Data([8, 0x84, 0x01, 32, status])
    sql(db, "INSERT OR REPLACE INTO steps VALUES(1,132,\(status),X'\(hex(metadata))',X'\(hex(payload))')")
}
private func watcher(_ path: String, _ probe: Probe) -> AntigravityHumanInputWatcher {
    let value=AntigravityHumanInputWatcher(cancellationHandler:{ _,_ in probe.add() },handler:{ _,_,_ in })
    value.watch(sessionID:"own-fixture",path:path,latestHookAt:Date(timeIntervalSince1970:101),stepFloor:0)
    return value
}
final class AntigravityWatcherTransactionTests: XCTestCase {
    private func withFixture(_ body: (String, OpaquePointer?) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("transaction.db").path
        let db = fixture(path, cancelled: false)
        defer { sqlite3_close(db) }
        try body(path, db)
    }

    func testActiveTransactionIsIgnoredThenCommitIsObservedOnce() throws {
        try withFixture { path, db in
            sql(db, "BEGIN IMMEDIATE"); setReason(db, cancelled: true)
            let p = Probe(); let w = watcher(path, p)
            XCTAssertEqual(p.ready.wait(timeout: .now() + 0.12), .timedOut)
            XCTAssertNil(AntigravityHumanInput.readSnapshot(path: path))
            sql(db, "COMMIT")
            XCTAssertEqual(p.ready.wait(timeout: .now() + 2), .success)
            for _ in 0..<5 { sql(db, "BEGIN IMMEDIATE"); setReason(db, cancelled: true); sql(db, "COMMIT") }
            XCTAssertEqual(p.ready.wait(timeout: .now() + 0.2), .timedOut)
            XCTAssertEqual(p.count, 1)
            w.retain(sessionIDs: [])
        }
    }

    func testRolledBackCancellationIsNeverReported() throws {
        try withFixture { path, db in
            sql(db, "BEGIN IMMEDIATE"); setReason(db, cancelled: true)
            let p = Probe(); let w = watcher(path, p)
            XCTAssertEqual(p.ready.wait(timeout: .now() + 0.12), .timedOut)
            sql(db, "ROLLBACK")
            XCTAssertEqual(p.ready.wait(timeout: .now() + 0.3), .timedOut)
            XCTAssertNil(AntigravityHumanInput.readSnapshot(path: path)?.cancellation)
            setReason(db, cancelled: true)
            XCTAssertEqual(p.ready.wait(timeout: .now() + 2), .success)
            w.retain(sessionIDs: [])
        }
    }

    func testRemovedSessionCannotDeliverQueuedRetry() throws {
        try withFixture { path, db in
            sql(db, "BEGIN IMMEDIATE"); setReason(db, cancelled: true)
            let p = Probe(); let w = watcher(path, p)
            XCTAssertEqual(p.ready.wait(timeout: .now() + 0.12), .timedOut)
            w.retain(sessionIDs: [])
            sql(db, "COMMIT")
            XCTAssertEqual(p.ready.wait(timeout: .now() + 0.3), .timedOut)
            XCTAssertEqual(p.count, 0)
        }
    }

    func testWALReaderSeesCommittedChoiceWithoutTouchingNativeFiles() throws {
        try withFixture { path, db in
            enableWAL(db)
            let main = URL(fileURLWithPath: path)
            let base = try Data(contentsOf: main)
            setChoice(db, status: 9)
            XCTAssertEqual(try Data(contentsOf: main), base, "choice exists only in the WAL")
            let files = ["", "-wal", "-shm"].map { URL(fileURLWithPath: path + $0) }
            let beforeRead = try files.map { try Data(contentsOf: $0) }
            XCTAssertEqual(AntigravityHumanInput.read(path: path)?.first?.kind, .choice)
            XCTAssertEqual(try files.map { try Data(contentsOf: $0) }, beforeRead)

            sql(db, "BEGIN IMMEDIATE")
            setChoice(db, status: 3)
            XCTAssertEqual(AntigravityHumanInput.read(path: path, trackedIndices: [1])?.first?.kind, .choice)
            sql(db, "ROLLBACK")
            XCTAssertEqual(AntigravityHumanInput.read(path: path)?.first?.kind, .choice)
            setChoice(db, status: 3)
            XCTAssertEqual(AntigravityHumanInput.read(path: path, trackedIndices: [1])?.first?.terminal, true)
            sql(db, "PRAGMA wal_checkpoint(TRUNCATE)")
            XCTAssertEqual(AntigravityHumanInput.read(path: path, trackedIndices: [1])?.first?.terminal, true)
        }
    }

    func testWALEventsResolveChoiceAndReattachAfterSidecarRemoval() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("observed.db").path
        var db = fixture(path, cancelled: false)
        defer { if let db { sqlite3_close(db) } }
        let probe = InterventionProbe()
        let watch = AntigravityHumanInputWatcher { _, change, _ in probe.add(change) }
        defer { watch.retain(sessionIDs: []) }
        watch.watch(sessionID: "wal-fixture", path: path)
        enableWAL(db)

        setChoice(db, status: 9)
        XCTAssertEqual(probe.ready.wait(timeout: .now() + 2), .success)
        setChoice(db, status: 9)
        XCTAssertEqual(probe.ready.wait(timeout: .now() + 0.15), .timedOut)
        setChoice(db, status: 3)
        XCTAssertEqual(probe.ready.wait(timeout: .now() + 2), .success)

        // SQLite builds may persist sidecars after close. Switching storage
        // modes checkpoints the fixture and guarantees a real removal event.
        sql(db, "PRAGMA journal_mode=DELETE")
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)
        db = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: path + "-wal"))
        XCTAssertEqual(sqlite3_open(path, &db), SQLITE_OK)
        enableWAL(db)
        setChoice(db, status: 9)
        XCTAssertEqual(probe.ready.wait(timeout: .now() + 2), .success)
        setChoice(db, status: 3)
        XCTAssertEqual(probe.ready.wait(timeout: .now() + 2), .success)
        let changes = probe.values
        XCTAssertEqual(changes.map(\.action), [.asked, .resolved, .asked, .resolved])
        XCTAssertEqual(Set(changes.flatMap(\.requests).map(\.id)).count, 1)
    }

    func testDamagedWALHeaderDoesNotFallBackToOlderChoiceState() throws {
        try withFixture { path, db in
            enableWAL(db)
            setChoice(db, status: 9)
            let copy = path + ".copy"
            try FileManager.default.copyItem(atPath: path, toPath: copy)
            let rawWAL = try Data(contentsOf: URL(fileURLWithPath: path + "-wal"))
            var damaged = rawWAL
            damaged[24] ^= 0x01
            let sidecar = URL(fileURLWithPath: copy + "-wal")
            try damaged.write(to: sidecar)
            XCTAssertNil(AntigravityHumanInput.read(path: copy))
            try rawWAL.write(to: sidecar)
            XCTAssertEqual(AntigravityHumanInput.read(path: copy)?.first?.kind, .choice)
        }
    }

    func testWALPermissionApproveDenyAndAbnormalTerminationSemantics() throws {
        try withFixture { path, db in
            enableWAL(db)
            let call = field(1, Data("cmd-call".utf8)) + field(2, Data("run_command".utf8))
            let metadata = field(12, Data("latency-probe".utf8)) + field(4, call)
            func putPermission(status: UInt8, requestField: UInt8?, completedCount: Int = 0) {
                var payload = Data([8, 0x84, 0x01, 32, status])
                if let req = requestField {
                    payload += field(56, field(Int(req), Data([10, 3, 99, 109, 100])))
                }
                for _ in 0..<completedCount {
                    payload += field(147, field(2, Data([8, 1])))
                }
                sql(db, "INSERT OR REPLACE INTO steps VALUES(2,132,\(status),X'\(hex(metadata))',X'\(hex(payload))')")
            }

            let probe = InterventionProbe()
            let termProbe = CancellationProbe()
            let watch = AntigravityHumanInputWatcher(cancellationHandler: { _, value in
                termProbe.add(value)
            }) { _, change, _ in probe.add(change) }
            defer { watch.retain(sessionIDs: []) }
            watch.watch(sessionID: "perm-wal", path: path, latestHookAt: Date(timeIntervalSince1970: 90), stepFloor: 0)

            // 1. Permission waiting (status=9, requested_interaction field 21) -> .permission
            putPermission(status: 9, requestField: 21)
            XCTAssertEqual(probe.ready.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(probe.values.last?.action, .asked)
            XCTAssertEqual(probe.values.last?.requests.first?.kind, .permission)

            // 2. Approved and running (status=2, requested_interaction cleared even before completed_interactions) -> resolves immediately
            putPermission(status: 2, requestField: nil, completedCount: 0)
            XCTAssertEqual(probe.ready.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(probe.values.last?.action, .resolved)

            // 3. Second permission (approval_interaction field 23) denied (status=6 CANCELED) -> resolves cleanly
            putPermission(status: 9, requestField: 23, completedCount: 1)
            XCTAssertEqual(probe.ready.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(probe.values.last?.action, .asked)
            putPermission(status: 6, requestField: nil, completedCount: 1)
            XCTAssertEqual(probe.ready.wait(timeout: .now() + 2), .success)
            XCTAssertEqual(probe.values.last?.action, .resolved)

            // 4. Abnormal termination via WAL executor_metadata (reason=1 ERROR, last_step_idx=2)
            let stepMeta = field(12, Data("latency-probe".utf8)) + field(1, Data([8, 120]))
            sql(db, "INSERT OR REPLACE INTO steps VALUES(2,132,7,X'\(hex(stepMeta))',X'0884012007')")
            let execData = Data([8, 1, 24, 2]) + field(9, Data("latency-probe".utf8))
            sql(db, "INSERT OR REPLACE INTO executor_metadata VALUES(1,X'\(hex(execData))')")
            XCTAssertEqual(termProbe.ready.wait(timeout: .now() + 2), .success)
            let failed = termProbe.last
            XCTAssertEqual(failed?.turnResult, .failed)
            XCTAssertEqual(failed?.lastStepIndex, 2)

            let store = SessionStore()
            let t0 = Date(timeIntervalSince1970: 90)
            var work = AgentEvent(sessionId: "perm-wal", agentKind: .antigravity, eventName: "working", timestamp: t0)
            work.antigravityNewInvocation = true; work.antigravityStepFloor = 0
            store.apply(work, now: t0)
            var asked = AgentEvent(sessionId: "perm-wal", agentKind: .antigravity, eventName: "HumanInput", timestamp: t0.addingTimeInterval(1))
            asked.humanIntervention = HumanIntervention(action: .asked, requests: [HumanRequest(id: "agy:2:latency-probe:0:permission", kind: .permission, createdAt: asked.timestamp)])
            store.apply(asked, now: asked.timestamp)
            XCTAssertEqual(store.session(id: "perm-wal")?.indicator, .attention)
            let ended = try XCTUnwrap(store.reconcileAntigravityCancellation(id: "perm-wal", cancellation: try XCTUnwrap(failed)))
            XCTAssertEqual(ended.state, .done)
            XCTAssertEqual(ended.antigravityTurnResult, .failed)
            XCTAssertEqual(ended.message, "任务结束，发生错误")
            XCTAssertEqual(ended.humanRequests, [])
            XCTAssertEqual(ended.indicator, .unread)

            let lateToolAt = ended.updatedAt.addingTimeInterval(1)
            let lateTool = AgentEvent(sessionId: "perm-wal", agentKind: .antigravity, eventName: "working", timestamp: lateToolAt)
            XCTAssertNil(store.apply(lateTool, now: lateToolAt))
            let lateStopAt = lateToolAt.addingTimeInterval(1)
            var lateStop = AgentEvent(sessionId: "perm-wal", agentKind: .antigravity, eventName: "done", timestamp: lateStopAt)
            lateStop.turnResult = .completed
            XCTAssertNil(store.apply(lateStop, now: lateStopAt))
            XCTAssertEqual(store.session(id: "perm-wal")?.antigravityTurnResult, .failed)

            // 5. Next turn starts cleanly after abnormal termination
            var next = AgentEvent(sessionId: "perm-wal", agentKind: .antigravity, eventName: "working", timestamp: lateStopAt.addingTimeInterval(1))
            next.antigravityNewInvocation = true; next.antigravityStepFloor = 3
            let resumed = try XCTUnwrap(store.apply(next, now: next.timestamp))
            XCTAssertEqual(resumed.state, .working)
            XCTAssertEqual(resumed.indicator, .running)
            XCTAssertNil(resumed.antigravityTurnResult)
        }
    }
}
