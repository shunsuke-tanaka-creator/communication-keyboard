import Foundation
import XCTest
import MozcFlickShared

/// Synthetic data only. Never instantiate the extension controller, resolve
/// the App Group or attach an uploader. These tests are not an end-to-end
/// assertion about the system's private mode or about what a host app sees.
final class KeyboardResearchContractTests: XCTestCase {
    func testDisabledAndStoppedLoggerCannotOpenAnotherSession() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let logger = SessionLogger(directory: directory)
        var closed = [LoggedSession]()
        logger.onSessionClosed = { closed.append($0) }

        logger.log(type: "key", data: ["keyID": "before-enable"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        logger.enable()
        logger.log(type: "commit", data: ["text": "fixture-only"])
        logger.stop(reason: "keyboard_hidden")
        logger.log(type: "context", data: ["before": "after-stop"])
        logger.stop()

        XCTAssertEqual(closed.count, 1)
        let session = try XCTUnwrap(closed.first)
        XCTAssertEqual(session.closeReason, "keyboard_hidden")
        XCTAssertEqual(session.events.map(\.type), ["commit"])
        XCTAssertEqual(session.events.first?.data, ["text": "fixture-only"])
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "jsonl" }.count, 1)
    }

    func testAssessmentTagsOnlyAnswerIntervalsIncludingAnOpenInterval() {
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let events = (0...7).map { index in
            SessionEvent(time: NarrativeJSON.dateFormatter.string(from: start.addingTimeInterval(Double(index))),
                         type: "inputMode", data: ["mode": "fixture-\(index)"])
        }
        let tagged = ResearchSessionEvents.markAssessments(
            events, intervals: [(start.addingTimeInterval(2), start.addingTimeInterval(4))],
            activeStart: start.addingTimeInterval(6))
        XCTAssertEqual(tagged.map(\.time), events.map(\.time))
        XCTAssertEqual(tagged.map(\.type), events.map(\.type))
        XCTAssertEqual(tagged.map { $0.data["mode"] }, events.map { $0.data["mode"] })
        XCTAssertEqual(tagged.indices.filter { tagged[$0].data["purpose"] == "assessment" }, [2, 3, 4, 6, 7])
        XCTAssertTrue(events.allSatisfy { $0.data["purpose"] == nil }, "Do not alter local source records")
    }

    func testTypingFeaturesAreNumericOnlyAndResetBetweenSessions() throws {
        let metrics = TypingMetrics()
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        for offset in [0.0, 0.5, 4.0] { metrics.recordKeystroke(at: start.addingTimeInterval(offset)) }
        metrics.recordBackspace(at: start.addingTimeInterval(5))
        let values = metrics.snapshot(now: start.addingTimeInterval(6))
        let encoded = try JSONEncoder().encode(values)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set([
            "typing_speed_cpm", "backspace_rate", "mean_key_interval_ms", "session_duration_sec",
            "backspace_count", "total_typed_characters", "pause_count", "long_pause_duration_sec"
        ]))
        XCTAssertTrue(object.values.allSatisfy { $0 is NSNumber })
        XCTAssertEqual(values.totalTypedCharacters, 3)
        XCTAssertEqual(values.backspaceCount, 1)
        XCTAssertEqual(values.pauseCount, 1)
        metrics.reset()
        let empty = metrics.snapshot(now: start.addingTimeInterval(7))
        XCTAssertEqual(empty.totalTypedCharacters, 0)
        XCTAssertEqual(empty.backspaceCount, 0)
        XCTAssertNil(empty.typingSpeedCPM)
    }
}
