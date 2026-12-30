import XCTest
@testable import VitrineVZ

/// Quitting suspends every VM. A VM that can't be suspended, or doesn't shut down in time, is only
/// shut down or forced off after the user agreed, and the user can keep Vitrine open instead.
@MainActor
final class QuitSequenceTests: XCTestCase {
    final class FakeVM: QuitTarget {
        let name: String
        var shutsDownOnQuit = false
        var isDisposable = false
        var needsShutDownInGuest = false
        var suspendBlocker: String?
        var suspendError: Error?
        var shutsDown = true
        var events: [String] = []
        init(_ name: String) { self.name = name }
        func suspend() async throws {
            events.append("suspend")
            if let suspendError { throw suspendError }
        }
        func shutDown(timeout: TimeInterval) async -> Bool { events.append("shutDown"); return shutsDown }
        func forceStop() async { events.append("forceStop") }
        func note(_ line: String) { events.append("note") }
    }
    struct Failure: LocalizedError { var errorDescription: String? { "disk full" } }

    func testSuspendsWithoutAsking() async {
        let a = FakeVM("a")
        var asked = 0
        let quit = await QuitSequence.run([a]) { _ in asked += 1; return true }
        XCTAssertTrue(quit)
        XCTAssertEqual(asked, 0)
        XCTAssertEqual(a.events, ["suspend"])
    }

    func testFailedSuspendAsksBeforeShuttingDown() async {
        let a = FakeVM("a"), b = FakeVM("b")
        a.suspendError = Failure()
        var questions: [QuitQuestion] = []
        let quit = await QuitSequence.run([a, b]) { questions.append($0); return true }
        XCTAssertTrue(quit)
        XCTAssertEqual(questions, [.suspendFailed([.init(name: "a", reason: "disk full")])])
        XCTAssertEqual(a.events, ["suspend", "shutDown"])
        XCTAssertEqual(b.events, ["suspend"])
    }

    /// An old Mac can't be asked to shut down: the only question is whether to force it off, without waiting for anything.
    func testAnOldMacThatCantBeSuspendedIsOnlyForcedOffAfterAsking() async {
        let old = FakeVM("old"), other = FakeVM("other")
        old.needsShutDownInGuest = true
        old.suspendError = Failure()
        other.suspendError = Failure()
        var questions: [QuitQuestion] = []
        var quit = await QuitSequence.run([old, other]) { questions.append($0); return false }
        XCTAssertFalse(quit)
        XCTAssertEqual(questions, [.onlyForceLeft([.init(name: "old", reason: "disk full")])])
        XCTAssertEqual(old.events, ["suspend"])
        XCTAssertEqual(other.events, ["suspend"], "nothing is shut down before the answer")

        old.events = []; other.events = []; questions = []
        quit = await QuitSequence.run([old, other]) { questions.append($0); return true }
        XCTAssertTrue(quit)
        XCTAssertEqual(questions.count, 2)
        XCTAssertEqual(old.events, ["suspend", "note", "forceStop"])
        XCTAssertEqual(other.events, ["suspend", "shutDown"])

        // The other question answered with no: the old Mac stays on too.
        old.events = []
        quit = await QuitSequence.run([old, other]) { if case .onlyForceLeft = $0 { true } else { false } }
        XCTAssertFalse(quit)
        XCTAssertEqual(old.events, ["suspend"])
    }

    func testAKnownBlockerOfAnOldMacIsAskedAboutBeforeAnythingElse() async {
        let old = FakeVM("old"), other = FakeVM("other")
        old.needsShutDownInGuest = true
        old.suspendBlocker = "a drive"
        other.shutsDownOnQuit = true
        other.suspendBlocker = "a drive"
        var questions: [QuitQuestion] = []
        var quit = await QuitSequence.run([other, old]) { questions.append($0); return false }
        XCTAssertFalse(quit)
        XCTAssertEqual(questions, [.onlyForceLeft([.init(name: "old", reason: "a drive")])])
        XCTAssertEqual(old.events + other.events, [], "nothing happened yet")

        quit = await QuitSequence.run([other, old]) { _ in true }
        XCTAssertTrue(quit)
        XCTAssertEqual(old.events, ["note", "forceStop"])
        XCTAssertEqual(other.events, ["shutDown"])
    }

    func testKeepingVitrineOpenLeavesTheVMRunning() async {
        let a = FakeVM("a")
        a.suspendError = Failure()
        let quit = await QuitSequence.run([a]) { _ in false }
        XCTAssertFalse(quit)
        XCTAssertEqual(a.events, ["suspend"])
    }

    func testForcesOffOnlyAfterAskingAgain() async {
        let a = FakeVM("a")
        a.suspendError = Failure()
        a.shutsDown = false
        var questions: [QuitQuestion] = []
        var quit = await QuitSequence.run([a]) { questions.append($0); return true }
        XCTAssertTrue(quit)
        XCTAssertEqual(questions.last, .didNotShutDown(["a"]))
        XCTAssertEqual(a.events, ["suspend", "shutDown", "note", "forceStop"])

        let b = FakeVM("b")
        b.suspendError = Failure()
        b.shutsDown = false
        quit = await QuitSequence.run([b]) { if case .didNotShutDown = $0 { return false }; return true }
        XCTAssertFalse(quit)
        XCTAssertFalse(b.events.contains("forceStop"))
    }

    func testPlannedShutdownsAskOnlyWhenTheyHang() async {
        let drive = FakeVM("drive"), scratch = FakeVM("scratch")
        drive.shutsDownOnQuit = true
        drive.shutsDown = false
        scratch.shutsDownOnQuit = true
        scratch.isDisposable = true
        scratch.shutsDown = false
        var questions: [QuitQuestion] = []
        let quit = await QuitSequence.run([drive, scratch]) { questions.append($0); return true }
        XCTAssertTrue(quit)
        // A disposable VM loses nothing when forced off: no question for it.
        XCTAssertEqual(questions, [.didNotShutDown(["drive"])])
        XCTAssertEqual(drive.events, ["shutDown", "note", "forceStop"])
        XCTAssertEqual(scratch.events, ["shutDown", "note", "forceStop"])
    }
}
