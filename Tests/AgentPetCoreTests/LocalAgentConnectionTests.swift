import XCTest
import Darwin
@testable import AgentPetCore

final class LocalAgentConnectionTests: XCTestCase {
    private func fixture(_ body: String) throws -> (URL, String) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ap-connection-fixture-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let executable = root.appendingPathComponent("client")
        try Data(("#!/usr/bin/env python3\n" + body).utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        return (root, executable.path)
    }

    func testCorrelatedHandshakeAndEphemeralPiState() throws {
        for kind: AgentKind in [.codex, .pi, .opencode] {
            let (root, executable) = try fixture("""
            import sys,json,os,pathlib
            if '--version' in sys.argv:
                print('opencode v2.1.3');sys.exit(0)
            assert os.environ['CFFIXED_USER_HOME'] != '\(NSHomeDirectory())'
            pathlib.Path(__file__).with_suffix('.root').write_text(os.getcwd())
            assert 'OPENAI_API_KEY' not in os.environ
            assert pathlib.Path(os.environ['CODEX_HOME']).resolve().is_relative_to(pathlib.Path.cwd())
            if 'api' in sys.argv:
                assert '--standalone' in sys.argv and sys.argv[-1] == '/api/info'
                print(json.dumps({'version':'2.1.3','pid':os.getpid()}));sys.exit(0)
            req=json.loads(sys.stdin.readline())
            assert not any(x in json.dumps(req) for x in ['turn/start','session/new','prompt'])
            print(json.dumps({'id':'wrong','result':{'userAgent':'wrong'}}),flush=True)
            if req.get('type')=='get_state':
                assert '--no-session' in sys.argv and '--no-extensions' in sys.argv
                out={'id':req['id'],'type':'response','command':'get_state','success':True,'data':{'isStreaming':False,'messageCount':0}}
            elif 'app-server' in sys.argv:
                out={'id':req['id'],'result':{'userAgent':'codex/fixture'}}
            else:
                out={'id':req['id'],'result':{'protocolVersion':1,'agentInfo':{'name':'dsh'}}}
            print(json.dumps(out),flush=True)
            if 'app-server' in sys.argv: assert json.loads(sys.stdin.readline())['method']=='initialized'
            sys.stdin.read()
            """)
            defer { try? FileManager.default.removeItem(at: root) }
            let service = LocalAgentConnectionTest(environment: ["PATH": "/usr/bin:/bin:/opt/homebrew/bin", "OPENAI_API_KEY": "must-not-inherit"], executableOverrides: [kind: executable])
            let result = service.run(kind, requestID: "test-id", cancellation: .init())
            XCTAssertEqual(result.status, .connected, "\(kind): \(result)")
            XCTAssertTrue(result.evidence.contains("test-id"))
            let temporaryRoot = try String(contentsOf: root.appendingPathComponent("client.root"), encoding: .utf8)
            XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryRoot))
        }
    }

    func testOpenCodeV1UsesACPWithoutCreatingASession() throws {
        let (root, executable) = try fixture("""
        import sys,json
        if '--version' in sys.argv: print('1.19.0');sys.exit(0)
        assert sys.argv[1:] == ['acp']
        r=json.loads(sys.stdin.readline())
        assert r['method']=='initialize'
        print(json.dumps({'id':r['id'],'result':{'protocolVersion':1,'agentInfo':{'name':'opencode'}}}),flush=True)
        sys.stdin.read()
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = LocalAgentConnectionTest(executableOverrides: [.opencode: executable]).run(.opencode, requestID: "v1", cancellation: .init())
        XCTAssertEqual(result.status, .connected)
        XCTAssertTrue(result.evidence.contains("ACP initialize"))
    }

    func testAgyUsesOnlyIsolatedACPInitialize() throws {
        let (root, executable) = try fixture("""
        import json,os,pathlib,sys
        cwd=pathlib.Path.cwd()
        assert pathlib.Path(os.environ['HOME']).resolve() == cwd
        assert pathlib.Path(os.environ['CFFIXED_USER_HOME']).resolve() == cwd
        assert 'GEMINI_API_KEY' not in os.environ
        if sys.argv[1:] == ['--version']: print('1.5.0');sys.exit(0)
        assert sys.argv[1:6] == ['acp','--stdio','--disable-telemetry','--include-default-customizations=false','--gemini-dir']
        assert pathlib.Path(sys.argv[6]).resolve() == cwd/'.gemini'
        assert len(sys.argv)==9 and sys.argv[7]=='--log-file'
        assert pathlib.Path(sys.argv[8]).resolve() == cwd/'agy-acp.log'
        pathlib.Path(__file__).with_suffix('.root').write_text(str(cwd))
        request=json.loads(sys.stdin.readline())
        assert request['jsonrpc']=='2.0' and request['method']=='initialize'
        assert request['params']['protocolVersion']==1
        response={'jsonrpc':'2.0','id':'other','result':{'protocolVersion':1,'agentInfo':{'name':'Antigravity ACP Server'}}}
        print(json.dumps(response),flush=True)
        response['id']=request['id']
        print(json.dumps(response),flush=True)
        pathlib.Path(__file__).with_suffix('.stdin').write_text(sys.stdin.read())
        """)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = LocalAgentConnectionTest(environment: ["HOME": root.path, "GEMINI_API_KEY": "must-not-inherit"],
                                               executableOverrides: [.antigravity: executable])
        let result = service.run(.antigravity, requestID: "agy-test-id", cancellation: .init())
        XCTAssertEqual(result.status, .connected, "\(result)")
        XCTAssertTrue(result.evidence.contains("ACP initialize · 1.5.0"))
        XCTAssertTrue(result.evidence.contains("agy-test-id"))
        let temporaryRoot = try String(contentsOf: root.appendingPathComponent("client.root"), encoding: .utf8)
        XCTAssertFalse(FileManager.default.fileExists(atPath: temporaryRoot))
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("client.stdin"), encoding: .utf8), "")
    }

    func testAgyOldOrUnrecognizedVersionDoesNotStartACP() throws {
        for version in ["1.4.12", "1.5.0-beta.1", "agy made-up"] {
            let (root, executable) = try fixture("""
            import pathlib,sys
            if sys.argv[1:] == ['--version']: print('\(version)');sys.exit(0)
            pathlib.Path(__file__).with_suffix('.acp').touch()
            """)
            defer { try? FileManager.default.removeItem(at: root) }
            let result = LocalAgentConnectionTest(executableOverrides: [.antigravity: executable])
                .run(.antigravity, requestID: "agy", cancellation: .init())
            XCTAssertEqual(result.status, .unsupported, "\(version): \(result)")
            XCTAssertEqual(result.message, "connection.agyUnsupported")
            XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("client.acp").path))
        }
    }

    func testAgyRejectsWrongIDProtocolVersionOrMissingAgentIdentity() throws {
        for (id, rpcVersion, version, agentInfo) in [
            ("other", "2.0", "1", "{'name':'Antigravity'}"),
            ("agy", "1.0", "1", "{'name':'Antigravity'}"),
            ("agy", "2.0", "2", "{'name':'Antigravity'}"),
            ("agy", "2.0", "True", "{'name':'Antigravity'}"),
            ("agy", "2.0", "1", "{}"),
        ] {
            let (root, executable) = try fixture("""
            import json,sys
            if sys.argv[1:] == ['--version']: print('1.5.17');sys.exit(0)
            sys.stdin.readline()
            print(json.dumps({'jsonrpc':'\(rpcVersion)','id':'\(id)','result':{'protocolVersion':\(version),'agentInfo':\(agentInfo)}}),flush=True)
            """)
            defer { try? FileManager.default.removeItem(at: root) }
            let result = LocalAgentConnectionTest(executableOverrides: [.antigravity: executable])
                .run(.antigravity, requestID: "agy", cancellation: .init())
            XCTAssertEqual(result.status, .failed, "\(result)")
        }
    }

    func testWrongIDVersionOnlyAndMalformedOutputNeverPass() throws {
        for output in ["{'id':'other','result':{'userAgent':'codex'}}", "{'version':'0.163.0'}", "{'id':'test','result':{}}"] {
            let (root, executable) = try fixture("import json\nprint(json.dumps(\(output)),flush=True)\n")
            defer { try? FileManager.default.removeItem(at: root) }
            let result = LocalAgentConnectionTest(executableOverrides: [.codex: executable], timeout: 1)
                .run(.codex, requestID: "test", cancellation: .init())
            XCTAssertEqual(result.status, .failed)
        }
    }

    func testAuthenticationProtocolErrorAndUnavailableAreExplicit() throws {
        for (body, key) in [
            ("import json,sys\nr=json.loads(sys.stdin.readline())\nprint(json.dumps({'id':r['id'],'error':{'code':401,'message':'auth_required'}}),flush=True)\n", "connection.authentication"),
            ("import json,sys\nr=json.loads(sys.stdin.readline())\nprint(json.dumps({'id':r['id'],'error':{'code':-32601,'message':'method missing'}}),flush=True)\n", "connection.rejected"),
            ("import sys\nsys.stderr.write('unauthorized')\nsys.exit(1)\n", "connection.authentication"),
            ("import sys\nsys.exit(2)\n", "connection.unreachable")
        ] {
            let (root, executable) = try fixture(body)
            defer { try? FileManager.default.removeItem(at: root) }
            let result = LocalAgentConnectionTest(executableOverrides: [.codex: executable]).run(.codex, requestID: "test", cancellation: .init())
            XCTAssertEqual(result.status, .failed)
            XCTAssertEqual(result.message, key)
        }
        XCTAssertEqual(LocalAgentConnectionTest(executableOverrides: [.pi: "/does/not/exist"]).run(.pi, requestID: "x", cancellation: .init()).message, "connection.startFailed")
    }

    func testTimeoutAndCancellationReapOwnedDescendants() throws {
        for cancel in [false, true] {
            let (root, executable) = try fixture("""
            import subprocess,time,pathlib,sys
            child=subprocess.Popen(['/bin/sleep','60'])
            pathlib.Path(__file__).with_suffix('.pid').write_text(str(child.pid))
            time.sleep(60)
            """)
            defer { try? FileManager.default.removeItem(at: root) }
            let cancellation = LocalAgentTestCancellation()
            if cancel { DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { cancellation.cancel() } }
            let began = Date()
            let result = LocalAgentConnectionTest(executableOverrides: [.codex: executable], timeout: cancel ? 5 : 0.4)
                .run(.codex, requestID: "test", cancellation: cancellation)
            XCTAssertEqual(result.status, cancel ? .cancelled : .timedOut)
            XCTAssertLessThan(Date().timeIntervalSince(began), 2)
            let child = try XCTUnwrap(Int32(String(contentsOf: root.appendingPathComponent("client.pid"), encoding: .utf8)))
            let deadline = Date().addingTimeInterval(1)
            while kill(child, 0) == 0 && Date() < deadline { usleep(10_000) }
            XCTAssertEqual(kill(child, 0), -1, "The temporary child must not survive cancellation/timeout")
        }
    }

    func testUnsupportedClientsDoNotStartAnyProcess() {
        for kind: AgentKind in [.claude, .dsh] {
            let result = LocalAgentConnectionTest(executableOverrides: [kind: "/does/not/exist"]).run(kind, requestID: "test", cancellation: .init())
            XCTAssertEqual(result.status, .unsupported)
        }
    }

    func testOutputFloodIsBoundedAndUnsupportedVersionDoesNotHandshake() throws {
        let (root, executable) = try fixture("import sys\nsys.stdout.write('x'*300000)\nsys.stdout.flush()\n")
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(LocalAgentConnectionTest(executableOverrides: [.codex: executable]).run(.codex, requestID: "x", cancellation: .init()).message, "connection.outputLimit")
        let (versionRoot, versionCLI) = try fixture("print('opencode v3.0.0')\n")
        defer { try? FileManager.default.removeItem(at: versionRoot) }
        XCTAssertEqual(LocalAgentConnectionTest(executableOverrides: [.opencode: versionCLI]).run(.opencode, requestID: "x", cancellation: .init()).message, "connection.versionUnsupported")
    }

    /// Opt-in real interfaces: no prompt, real profile, hook or persistent session.
    func testInstalledNativeInterfacesWithoutInference() throws {
        guard ProcessInfo.processInfo.environment["AGENTPET_NATIVE_CONNECTION_TEST"] == "1" else {
            throw XCTSkip("Opt in to installed CLI interface checks")
        }
        for kind: AgentKind in [.codex, .opencode, .pi] {
            let result = LocalAgentConnectionTest(timeout: 20).run(kind, requestID: UUID().uuidString, cancellation: .init())
            print("NATIVE \(kind.rawValue): \(result.status) \(result.message) \(result.evidence)")
            XCTAssertEqual(result.status, .connected, "\(kind): \(result)")
        }
    }

    func testInstalledAgyWithoutInference() throws {
        guard ProcessInfo.processInfo.environment["AGENTPET_NATIVE_CONNECTION_TEST"] == "1" else {
            throw XCTSkip("Opt in to installed CLI interface checks")
        }
        let service = LocalAgentConnectionTest(home: ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory(), timeout: 20)
        let result = service.run(.antigravity, requestID: UUID().uuidString, cancellation: .init())
        print("NATIVE agy: \(result.status) \(result.message) \(result.evidence)")
        XCTAssertEqual(result.status, .connected, "\(result)")
    }
}
