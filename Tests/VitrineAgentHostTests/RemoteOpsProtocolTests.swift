import XCTest
@testable import VitrineAgentProtocol

/// Exec and file copy messages (0x50–0x58). The golden bytes here are also asserted by
/// guest/linux-agent/protocol's TestGoldenRemoteOps: change both together.
final class RemoteOpsProtocolTests: XCTestCase {
    func roundTrip(_ m: AgentMessage, file: StaticString = #filePath, line: UInt = #line) throws {
        var d = MessageDeframer()
        d.append(try AgentCodec.encode(m))
        XCTAssertEqual(try d.next(), m, file: file, line: line)
        XCTAssertNil(try d.next(), file: file, line: line)
    }

    func testRemoteOpsRoundTrip() throws {
        try roundTrip(.execRequest(ExecRequest(id: 1, command: "echo hi", timeoutSeconds: 600, maxOutputBytes: 262_144)))
        try roundTrip(.execResult(ExecResult(id: 1, exitCode: 3, stdout: Data("out".utf8), stderr: Data("err".utf8),
                                             stdoutTruncated: true, stderrTruncated: false, timedOut: false, error: nil)))
        try roundTrip(.execResult(ExecResult(id: 2, exitCode: nil, stdout: Data(), stderr: Data(),
                                             stdoutTruncated: false, stderrTruncated: false, timedOut: true, error: "killed")))
        try roundTrip(.filePush(FilePush(id: 3, path: "~/下載", name: "a b.txt", kind: .file, size: 12, mode: 0o644)))
        try roundTrip(.filePush(FilePush(id: 4, path: "/tmp", name: "dir", kind: .tar, size: -1, mode: nil)))
        try roundTrip(.filePull(FilePull(id: 5, path: "~/x")))
        try roundTrip(.fileHeader(FileHeader(id: 5, name: "x", kind: .tar, size: -1, mode: nil)))
        try roundTrip(.fileChunk(FileChunk(id: 5, seq: 0, last: false, data: Data(repeating: 7, count: 1000))))
        try roundTrip(.fileChunk(FileChunk(id: 5, seq: 1, last: true, data: Data())))
        try roundTrip(.fileAck(FileAck(id: 5, seq: 1)))
        try roundTrip(.fileResult(FileResult(id: 3, ok: false, error: "no such folder")))
        try roundTrip(.remoteCancel(RemoteCancel(id: 2)))
        try roundTrip(.fileResult(FileResult(id: 3, ok: true, error: nil, skipped: ["venv/bin/python3"])))
        // What a Go agent sends: the same JSON.
        XCTAssertEqual(try AgentCodec.decode(type: MessageType.fileResult.rawValue, payload: Data(#"{"id":3,"ok":true,"skipped":["a/b"]}"#.utf8)),
                       .fileResult(FileResult(id: 3, ok: true, error: nil, skipped: ["a/b"])))
    }

    func testFileChunkWireFormat() throws {
        let wire = try AgentCodec.encode(.fileChunk(FileChunk(id: 7, seq: 2, last: true, data: Data([0xAA, 0xBB]))))
        XCTAssertEqual([UInt8](wire), [0x0C, 0, 0, 0, 0x55, 7, 0, 0, 0, 2, 0, 0, 0, 1, 0xAA, 0xBB])
    }

    func testFileChunkRejectsOversize() throws {
        var payload = Data()
        payload.appendLE(UInt32(1)); payload.appendLE(UInt32(0)); payload.append(0)
        payload.append(Data(count: FileChunk.maxData + 1))
        XCTAssertThrowsError(try AgentCodec.decode(type: MessageType.fileChunk.rawValue, payload: payload))
        XCTAssertThrowsError(try AgentCodec.decode(type: MessageType.fileChunk.rawValue, payload: Data([1, 0, 0])))
    }

    func testRemoteOpsGoldenJSON() throws {
        let req = try AgentCodec.encode(.execRequest(ExecRequest(id: 1, command: "echo hi", timeoutSeconds: 600, maxOutputBytes: 262_144)))
        XCTAssertEqual(String(decoding: req.dropFirst(5), as: UTF8.self),
                       #"{"command":"echo hi","id":1,"maxOutputBytes":262144,"timeoutSeconds":600}"#)
        let res = try AgentCodec.encode(.execResult(ExecResult(id: 1, exitCode: 0, stdout: Data("hi\n".utf8), stderr: Data(),
                                                               stdoutTruncated: false, stderrTruncated: false, timedOut: false, error: nil)))
        XCTAssertEqual(String(decoding: res.dropFirst(5), as: UTF8.self),
                       #"{"exitCode":0,"id":1,"stderr":"","stderrTruncated":false,"stdout":"aGkK","stdoutTruncated":false,"timedOut":false}"#)
        // What a Go agent sends for a refused request (absent optionals, empty output).
        let refused = try AgentCodec.decode(type: MessageType.execResult.rawValue, payload: Data(
            #"{"error":"not available over this transport","id":9,"stderr":"","stderrTruncated":false,"stdout":"","stdoutTruncated":false,"timedOut":false}"#.utf8))
        XCTAssertEqual(refused, .execResult(ExecResult(id: 9, exitCode: nil, stdout: Data(), stderr: Data(), stdoutTruncated: false,
                                                       stderrTruncated: false, timedOut: false, error: "not available over this transport")))
        let push = try AgentCodec.encode(.filePush(FilePush(id: 3, path: "/tmp", name: "a", kind: .file, size: 2, mode: 420)))
        XCTAssertEqual(String(decoding: push.dropFirst(5), as: UTF8.self),
                       #"{"id":3,"kind":"file","mode":420,"name":"a","path":"\/tmp","size":2}"#)
    }

    func testJobMessages() throws {
        // The same bytes as in TestGoldenRemoteOps of the Go agent.
        let golden: [(AgentMessage, String)] = [
            (.jobRequest(JobRequest(id: 3, action: JobRequest.read, job: "0a1b2c3d", offset: 5, maxBytes: 65536, waitSeconds: 10)),
             #"{"action":"read","id":3,"job":"0a1b2c3d","maxBytes":65536,"offset":5,"waitSeconds":10}"#),
            (.jobRequest(JobRequest(id: 4, action: JobRequest.start, job: "0a1b2c3d", command: "make")),
             #"{"action":"start","command":"make","id":4,"job":"0a1b2c3d","maxBytes":0,"waitSeconds":0}"#),
            (.jobRequest(JobRequest(id: 5, action: JobRequest.start, job: "0a1b2c3d", terminal: true, cols: 80, rows: 24)),
             #"{"action":"start","cols":80,"id":5,"job":"0a1b2c3d","maxBytes":0,"rows":24,"terminal":true,"waitSeconds":0}"#),
            (.jobRequest(JobRequest(id: 6, action: JobRequest.write, job: "0a1b2c3d", input: Data("ls\r".utf8))),
             #"{"action":"write","id":6,"input":"bHMN","job":"0a1b2c3d","maxBytes":0,"waitSeconds":0}"#),
            (.jobResult(JobResult(id: 7, jobs: [JobInfo(job: "0a1b2c3d", command: "", state: JobInfo.running, started: 1, terminal: true)],
                                  terminalState: Data("\u{1B}=".utf8))),
             #"{"id":7,"jobs":[{"command":"","job":"0a1b2c3d","started":1,"state":"running","terminal":true}],"offset":0,"output":"","outputSize":0,"outputTruncated":false,"terminalState":"Gz0="}"#),
            (.jobResult(JobResult(id: 3, jobs: [JobInfo(job: "0a1b2c3d", command: "make", state: JobInfo.ended, started: 100, ended: 160, exitCode: 2)],
                                  offset: 5, output: Data("hi\n".utf8), outputSize: 8)),
             #"{"id":3,"jobs":[{"command":"make","ended":160,"exitCode":2,"job":"0a1b2c3d","started":100,"state":"ended"}],"offset":5,"output":"aGkK","outputSize":8,"outputTruncated":false}"#),
        ]
        for (message, json) in golden {
            try roundTrip(message)
            XCTAssertEqual(String(decoding: try AgentCodec.encode(message).dropFirst(5), as: UTF8.self), json)
        }
    }
}
