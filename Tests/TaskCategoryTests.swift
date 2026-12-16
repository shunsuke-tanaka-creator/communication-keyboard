import XCTest
@testable import MozcFlickShared

enum TaskCategoryFixture {
    static let owner = "keyboard-test"
    // Mirrors a real server taskCheck, with synthetic identities and timestamps.
    static func question(_ kind: QuestionKind = .taskCheck) throws -> PendingQuestion {
        let json = """
        {
          "id":"test-q1","participantID":"keyboard-test","kind":"\(kind.rawValue)",
          "prompt":"今のタスクはどれですか？",
          "options":[
            {"label":"前回と同じ作業","value":"task_XXXX"},
            {"label":"デスクワーク（#ABCDEF）","value":"task_named"},
            {"label":"新しいタスク","value":"task_YYYY"},
            {"label":"わからない","value":"unknown"}
          ],
          "unclassifiedTaskIDs":["task_XXXX","task_YYYY"],
          "allowFreeText":false,"eventType":"context:task",
          "detectedAt":"2026-11-18T12:00:00.000+09:00","questionShownAt":null,"snoozeCount":0,
          "expiresAt":"2026-11-18T12:30:00.000+09:00",
          "context":{"time_of_day":"afternoon","typing_active":false,"calendar_busy":false,
                     "external_trigger":"server-v2"}
        }
        """
        return try NarrativeJSON.decoder.decode(PendingQuestion.self, from: Data(json.utf8))
    }

    /// GET responses exported from the Python discovery HTTP test fixture.
    static func server(_ key: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: TaskCategoryTests.self)
            .url(forResource: "task-categories", withExtension: "json"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return try JSONSerialization.data(withJSONObject: XCTUnwrap(fixture[key]))
    }

    static func list() throws -> ConfirmedTaskList {
        let json = """
        {"participantID":"keyboard-test","tasks":[
            {"id":"task_XXXX","description":"デスクワーク（#123456）","activity":"desk_work"},
            {"id":"task_YYYY","description":"デスクワーク（#654321）","activity":"desk_work"},
            {"id":"task_ZZZZ","description":"前回 11月17日 12時","activity":null}]}
        """
        return try JSONDecoder().decode(ConfirmedTaskList.self, from: Data(json.utf8))
    }
}

final class TaskCategoryTests: XCTestCase {
    private let owner = TaskCategoryFixture.owner

    func testOnlyConfirmedUnclassifiedIdentitiesFromThisParticipantAndCurrentQuestion() throws {
        var q = try TaskCategoryFixture.question()
        func target(_ value: String, preview: Bool = false) -> TaskCategoryTarget? {
            TaskCategoryTarget(confirmed: ProposalCandidate(question: q, isPreview: preview),
                               value: value, owner: owner, now: q.detectedAt)
        }
        XCTAssertEqual(target("task_XXXX")?.classID, "task_XXXX")
        XCTAssertNil(TaskCategoryTarget(confirmed: ProposalCandidate(question: q, isPreview: false),
                                        value: "task_XXXX", owner: owner, now: q.detectedAt.addingTimeInterval(-1)))
        XCTAssertEqual(target("task_YYYY")?.classID, "task_YYYY")
        XCTAssertNil(target("task_named"))
        XCTAssertNil(target("unknown"))
        XCTAssertNil(target("task_XXXX", preview: true))
        XCTAssertNil(TaskCategoryTarget(confirmed: ProposalCandidate(question: q, isPreview: false),
                                        value: "task_XXXX", owner: "other", now: q.detectedAt))
        XCTAssertNil(TaskCategoryTarget(confirmed: ProposalCandidate(question: q, isPreview: false),
                                        value: "task_XXXX", owner: owner, now: try XCTUnwrap(q.expiresAt)))
        q.unclassifiedTaskIDs = ["unknown", "task_unoffered"]
        XCTAssertNil(target("unknown"))
        XCTAssertNil(target("task_unoffered"))
        q.unclassifiedTaskIDs = nil
        q = try NarrativeJSON.decoder.decode(PendingQuestion.self, from: NarrativeJSON.encoder.encode(q))
        XCTAssertNotNil(ResearchWorkflow.contextAnswer(q, value: "task_XXXX"))
        XCTAssertNil(target("task_XXXX"))  // old server
        for kind in [QuestionKind.placeCheck, .currentState, .activityCheck] {
            q = try TaskCategoryFixture.question(kind)
            XCTAssertNil(target("task_XXXX"))
        }
        XCTAssertFalse(TaskCategoryTarget.validOwner("reader-sample"))
        XCTAssertFalse(TaskCategoryTarget.validOwner("../other"))
    }

    func testFixedCatalogPayloadAndIndependentTaskIDs() throws {
        let q = try TaskCategoryFixture.question()
        let candidate = ProposalCandidate(question: q, isPreview: false)
        let codes = ResearchActivityCatalog.categories.flatMap { $0.activities.map(\.value) }
        XCTAssertEqual(Set(codes).count, 24)
        XCTAssertEqual(ResearchActivityCatalog.categories.count, 7)
        for key in ["task_XXXX", "task_YYYY"] {
            let target = try XCTUnwrap(TaskCategoryTarget(confirmed: candidate, value: key, owner: owner,
                                                          now: q.detectedAt))
            for code in codes {
                let event = try XCTUnwrap(target.event(activity: code, owner: owner, at: q.detectedAt))
                XCTAssertEqual(event.kind, "task_category")
                XCTAssertEqual(event.participant_id, owner)
                XCTAssertEqual(event.event_id, "task-category-" + q.id)
                let payload = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(event.payload))
                XCTAssertEqual(payload, ["class_id": key, "activity": code, "question_id": q.id])
            }
            XCTAssertNil(target.event(activity: "desk_work", owner: "other", at: q.detectedAt))
            XCTAssertNil(target.event(activity: "desk_work", owner: owner, at: q.detectedAt.addingTimeInterval(1800)))
            for code in ["", "category:work", "unknown", "unclassified", ResearchActivityCatalog.otherFreeTextValue] {
                XCTAssertNil(target.event(activity: code, owner: owner, at: q.detectedAt))
            }
        }
    }

    func testManualListSupportsCorrectionClearAndDeferralWithoutMerging() throws {
        let list = try TaskCategoryFixture.list()
        let items = try XCTUnwrap(list.targets(for: owner))
        XCTAssertEqual(items.map(\.classID), ["task_XXXX", "task_YYYY", "task_ZZZZ"])
        XCTAssertEqual(items.compactMap(\.activity), ["desk_work", "desk_work"])
        XCTAssertNil(list.targets(for: "other"))
        let correction = try XCTUnwrap(items[1].event(activity: "study", owner: owner))
        let removal = try XCTUnwrap(items[1].event(activity: TaskCategoryTarget.clear, owner: owner))
        XCTAssertNotEqual(correction.event_id, removal.event_id)
        let payload = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(correction.payload))
        XCTAssertEqual(payload, ["class_id": "task_YYYY", "activity": "study"])
        XCTAssertNil(items[2].event(activity: TaskCategoryTarget.clear, owner: owner))
        XCTAssertNotNil(items[2].event(activity: "study", owner: owner))
    }

    func testRequestSchedulingCanContinueOnceWithoutAnotherBudgetSlot() throws {
        let q = try TaskCategoryFixture.question()
        let scheduled = ResearchPresentation.recording(q, in: [], now: q.detectedAt, notificationOnly: true)
        XCTAssertTrue(scheduled[0].canContinueInKeyboard(q))
        XCTAssertFalse(scheduled[0].canContinueInKeyboard(try TaskCategoryFixture.question(.placeCheck)))
        let shown = ResearchPresentation.recording(q, in: scheduled, now: q.detectedAt.addingTimeInterval(5),
                                                    notificationOnly: false)
        XCTAssertEqual(shown.count, 1)
        XCTAssertEqual(shown[0].at, q.detectedAt)
        XCTAssertFalse(shown[0].canContinueInKeyboard(q))
        let race = ResearchPresentation.recording(q, in: shown, now: q.detectedAt, notificationOnly: true)
        XCTAssertFalse(race[0].canContinueInKeyboard(q))

        let suite = "tests.task-categories." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = NarrativeState(defaults: defaults)
        state.narrativeEnabled = true
        state.participantID = owner
        XCTAssertFalse(q.isStaleTaskCheck(in: state, now: q.detectedAt))
        state.proposalDataSource = .combined
        XCTAssertTrue(q.isStaleTaskCheck(in: state, now: q.detectedAt))
        state.proposalDataSource = .actual
        state.markAnsweredRequest(q.id)
        XCTAssertTrue(q.isStaleTaskCheck(in: state, now: q.detectedAt))
    }

    func testOfflineAnswerAndCategoryPersistSeparatelyIncludingRetry() throws {
        struct Entry: Decodable { let route: String; let body: Data }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        // Server-generated task ID for our fixed synthetic observation time.
        let key = "task_42f85471af110869"
        let q = try NarrativeJSON.decoder.decode(PendingQuestion.self, from: TaskCategoryFixture.server("question"))
        XCTAssertEqual(q.unclassifiedTaskIDs, [key])
        let target = try XCTUnwrap(TaskCategoryTarget(confirmed: ProposalCandidate(question: q, isPreview: false),
                                                      value: key, owner: owner, now: q.detectedAt))
        let answer = try XCTUnwrap(ResearchWorkflow.contextAnswer(q, value: target.classID))
        let idEvent = ResearchWorkflowEvent(kind: "context_label", payload: answer, at: q.detectedAt,
                                            id: "context-answer-" + q.id, participantID: owner)
        let category = try XCTUnwrap(target.event(activity: "desk_work", owner: owner, at: q.detectedAt))
        let route = "api/research/\(owner)/events"
        for event in [idEvent, category, category] {
            XCTAssertTrue(ResearchEventOutbox(directory: dir).enqueue(event, route: route, id: event.event_id))
        }
        XCTAssertEqual(ResearchEventOutbox(directory: dir).pendingCount, 2)
        let entries = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).map {
            try JSONDecoder().decode(Entry.self, from: Data(contentsOf: $0))
        }
        XCTAssertTrue(entries.allSatisfy { $0.route == route })
        let events = try entries.map { try NarrativeJSON.decoder.decode(ResearchWorkflowEvent.self, from: $0.body) }
        XCTAssertEqual(Set(events.map(\.kind)), ["context_label", "task_category"])
        // Synthetic, category-first fixture for the server contract test.
        let wire = try NarrativeJSON.encoder.encode([category, idEvent])
        let attachment = XCTAttachment(string: String(decoding: wire, as: UTF8.self))
        attachment.name = "keyboard-task-wire"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}


/// No sockets and no shared URL session: all responses come from synthetic files.
private final class TaskCategoryURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let client else { return }
        var status = 200
        var data = Data()
        do {
            switch (url.host, request.httpMethod, url.path) {
            case ("test.invalid", "GET", "/api/questions/pending/keyboard-test"):
                data = try TaskCategoryFixture.server("question")
            case ("test.invalid", "GET", "/api/research/keyboard-test/task-categories"),
                 ("test.invalid", "GET", "/api/research/another/task-categories"):
                data = try TaskCategoryFixture.server("list")
            case ("test.invalid", "POST", "/api/research/keyboard-test/events"):
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                status = request.value(forHTTPHeaderField: "Test-Offline") == "yes" ? 503 : 200
            default:
                XCTFail("Incorrect route or server for task metadata")
                status = 404
            }
        } catch {
            client.urlProtocol(self, didFailWithError: error)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocol(self, didLoad: data)
        client.urlProtocolDidFinishLoading(self)
    }
}

extension TaskCategoryTests {
    func testServerQuestionAndHistoryResponsesAndCatalogMatchSwift() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TaskCategoryURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = ResearchAPIClient(baseURL: "https://test.invalid", session: session)
        let groups = ResearchActivityCatalog.categories.flatMap(\.activities)
        let catalog = try JSONDecoder().decode([String: String].self, from: TaskCategoryFixture.server("catalog"))
        XCTAssertEqual(catalog, Dictionary(uniqueKeysWithValues: groups.map { ($0.value, $0.label) }))
        let first = expectation(description: "Keyboard proposal")
        let second = expectation(description: "Manual classification from the keyboard")
        let third = expectation(description: "Cross-participant list rejected")
        client.fetchProposal(participantID: owner, source: .actual) { proposal in
            defer { first.fulfill() }
            guard let proposal else { XCTFail("Question missing"); return }
            let q = proposal.question
            let target = TaskCategoryTarget(confirmed: proposal, value: "task_42f85471af110869",
                                            owner: self.owner, now: q.detectedAt)
            XCTAssertEqual(target?.displayTag, "#5A2222")
            XCTAssertEqual(target?.questionID, q.id)
        }
        client.fetchTaskCategories(participantID: owner) { tasks in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertEqual(tasks?.first?.activity, "desk_work")
            XCTAssertEqual(tasks?.first?.classID, "task_42f85471af110869")
            XCTAssertTrue(tasks?.first?.title.contains("（#5A2222）") == true)
            second.fulfill()
        }
        client.fetchTaskCategories(participantID: "another") { tasks in
            XCTAssertNil(tasks)
            third.fulfill()
        }
        wait(for: [first, second, third], timeout: 5)
    }

    func testMatchingQuestionIDsOnDifferentServersCannotOverwritePendingAnswers() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let box = ResearchEventOutbox(directory: dir)
        let question = try TaskCategoryFixture.question()
        let candidate = ProposalCandidate(question: question, isPreview: false)
        let target = try XCTUnwrap(TaskCategoryTarget(confirmed: candidate, value: "task_YYYY",
                                                       owner: owner, now: question.detectedAt))
        let route = "api/research/\(owner)/events"
        for (server, code) in [("https://one.invalid", "study"), ("https://two.invalid", "desk_work"),
                               ("https://one.invalid/", "study")] {
            let event = try XCTUnwrap(target.event(activity: code, owner: owner, at: question.detectedAt))
            XCTAssertTrue(box.enqueue(event, route: route, id: event.event_id, boundTo: server))
        }
        XCTAssertEqual(box.pendingCount, 2)
        XCTAssertEqual(ResearchEventOutbox(directory: dir).pendingCount, 2)
    }

    func testOfflineQueueRetriesAtTheOriginalServerOnly() throws {
        let base = "https://test.invalid"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let item = try XCTUnwrap(try TaskCategoryFixture.list().targets(for: owner)?.first)
        let event = try XCTUnwrap(item.event(activity: "study", owner: owner))
        let route = "api/research/\(owner)/events"
        XCTAssertTrue(ResearchEventOutbox(directory: dir).enqueue(event, route: route, id: event.event_id,
                                                                boundTo: base))
        func flush(_ url: String, offline: Bool, success: Bool) {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [TaskCategoryURLProtocol.self]
            if offline { config.httpAdditionalHeaders = ["Test-Offline": "yes"] }
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            let box = ResearchEventOutbox(directory: dir, session: session)
            let delivered = expectation(description: "Upload attempt")
            box.flush(baseURL: url) { ok in
                XCTAssertEqual(ok, success)
                delivered.fulfill()
            }
            wait(for: [delivered], timeout: 5)
            XCTAssertEqual(box.pendingCount, success ? 0 : 1)
        }
        flush(base, offline: true, success: false)
        flush("https://another.invalid", offline: false, success: false)
        flush(base + "/", offline: false, success: true)
    }
}
