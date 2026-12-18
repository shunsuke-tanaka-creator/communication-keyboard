import XCTest
@testable import MozcFlickShared

/// Fixed Tuesday at 16:00 JST. No App Group state, live API, model or personal log.
enum WeeklyFixture {
    static let owner = "weekly-fixture"
    static let wire = """
    {"id":"fixture-week-1","participantID":"weekly-fixture","kind":"weeklyRoutineCheck",
     "prompt":"火曜日によく記録している「研究報告」は、今日はどうですか？",
     "options":[{"label":"もうやった","value":"routine_done"},{"label":"これからやる","value":"routine_later_today"},
                {"label":"今日はしない","value":"routine_not_today"},{"label":"回答しない","value":"routine_skip"}],
     "allowFreeText":false,"eventType":"weekly_routine:2026-10-27","detectedAt":"2026-10-27T07:00:00.000Z",
     "snoozeCount":0,"expiresAt":"2026-10-27T08:00:00.000Z","weeklyRoutine":{"task_id":"task_lab","weeks":3,"usual_minute":600},
     "context":{"time_of_day":"afternoon","typing_active":false,"calendar_busy":false,"external_trigger":"server-v2"}}
    """
    static func q(_ body: String = wire) throws -> PendingQuestion {
        try NarrativeJSON.decoder.decode(PendingQuestion.self, from: Data(body.utf8))
    }
}

final class WeeklyRoutineTests: XCTestCase {
    func testRealFastAPIContractAndEncodeKeyboardAnswer() throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "weekly-routine-contract", withExtension: "json"))
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let q = try NarrativeJSON.decoder.decode(PendingQuestion.self,
                from: JSONSerialization.data(withJSONObject: XCTUnwrap(fixture["pending"])))
        let expected = try XCTUnwrap(fixture["answer"] as? [String: Any])
        var shown = q; shown.questionShownAt = q.detectedAt
        let event = try XCTUnwrap(WeeklyRoutineCheck.answer("routine_done", for: shown, participantID: q.participantID,
                                                            now: q.detectedAt.addingTimeInterval(1)))
        let data = try NarrativeJSON.encoder.encode(event)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["event_id","participant_id"] { XCTAssertEqual(body[key] as? String, expected[key] as? String) }
        for key in ["question","answer"] {
            XCTAssertEqual(body[key] as? [String:String], expected[key] as? [String:String])
        }
        XCTAssertNil(body["typing"]); XCTAssertNil(body["pmtt"])
        let artifact = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
        artifact.name = "weekly-routine-swift-answer.json"
        artifact.lifetime = .keepAlways
        add(artifact)
    }

    func testFourResponsesAreNarrativeOnlyNotTaskObservations() throws {
        let q = try WeeklyFixture.q()
        for option in q.options {
            let event = try XCTUnwrap(WeeklyRoutineCheck.answer(option.value, for: q, participantID: q.participantID, now: q.detectedAt))
            XCTAssertEqual(event.eventID, q.id)
            XCTAssertEqual(event.question.kind, .weeklyRoutineCheck)
            XCTAssertEqual(event.source, "keyboard")
            XCTAssertEqual(event.answer.label, option.value)
            XCTAssertNil(event.pmtt); XCTAssertNil(event.typing); XCTAssertNil(event.answer.freeText)
            XCTAssertNil(ResearchWorkflow.contextAnswer(q, value: option.value))
            XCTAssertNil(TaskCategoryTarget(confirmed: .init(question: q, isPreview: false),
                                           value: option.value, owner: q.participantID, now: q.detectedAt))
        }
        XCTAssertNil(WeeklyRoutineCheck.answer("task_lab", for: q, participantID: q.participantID, now: q.detectedAt))
    }

    func testStaleWrongOwnerSampleAndMalformedPayloadFailClosed() throws {
        let q = try WeeklyFixture.q()
        func open(_ other: PendingQuestion, _ date: Date? = nil, _ owner: String = WeeklyFixture.owner) -> Bool {
            WeeklyRoutineCheck.isOpen(other, participantID: owner, now: date ?? q.detectedAt)
        }
        XCTAssertTrue(open(q))
        XCTAssertFalse(open(q, q.detectedAt.addingTimeInterval(-1)))
        XCTAssertFalse(open(q, q.expiresAt))
        XCTAssertFalse(open(q, nil, "someone-else"))
        let sample = try WeeklyFixture.q(WeeklyFixture.wire.replacingOccurrences(of: WeeklyFixture.owner, with: "fixture-sample"))
        XCTAssertFalse(open(sample, nil, sample.participantID))
        for change in [("server-v2", "sample"), ("routine_skip","routine_done"), ("routine_done","unknown"),
                       ("false,\"eventType\"", "true,\"eventType\""), ("2026-10-27T08:00:00.000Z", "2026-10-26T08:00:00.000Z")] {
            XCTAssertFalse(open(try WeeklyFixture.q(WeeklyFixture.wire.replacingOccurrences(of: change.0, with: change.1))))
        }
        var long = q; long.expiresAt = q.detectedAt.addingTimeInterval(3 * 86400)
        XCTAssertFalse(open(long, q.detectedAt.addingTimeInterval(6 * 3600))) // 22 JST
        XCTAssertFalse(open(long, q.detectedAt.addingTimeInterval(86400)))
        var noExpiry = q; noExpiry.expiresAt = nil
        XCTAssertFalse(open(noExpiry))
    }

    func testRecheckIsReadOnlyAndRequiresTheExactOutstandingQuestion() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WeeklyURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = ResearchAPIClient(baseURL: "https://weekly.invalid", session: session)
        for (id, expected) in [("fixture-week-1","current"),("withdrawn","withdrawn"),
                               ("wrong&id","withdrawn"),("offline","unavailable")] {
            let ex = expectation(description: "exact ID: " + id)
            client.recheckWeeklyRoutine(participantID: WeeklyFixture.owner, questionID: id) { result in
                switch result {
                case .current(let q): XCTAssertEqual(expected,"current"); XCTAssertEqual(q.id,id)
                case .withdrawn: XCTAssertEqual(expected,"withdrawn")
                case .unavailable: XCTAssertEqual(expected,"unavailable")
                }
                ex.fulfill()
            }
            wait(for: [ex],timeout: 3)
        }
    }

    func testOnlyActualCapableKeyboardCanFetchWeeklyPrompt() {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [WeeklyURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let client = ResearchAPIClient(baseURL: "https://weekly.invalid", session: session)
        for (source, opt, expectWeekly) in [(ProposalDataSource.actual,true,true), (.actual,false,false),
                                             (.sample,true,false), (.combined,true,false)] {
            let ex = expectation(description: "surface \(source) \(opt)")
            client.fetchProposal(participantID: WeeklyFixture.owner, source: source, weeklyRoutine: opt) { candidate in
                XCTAssertEqual(candidate?.question.kind == .weeklyRoutineCheck, expectWeekly); ex.fulfill()
            }
            wait(for: [ex], timeout: 3)
        }
        let ex = expectation(description: "another participant")
        client.fetchPendingQuestion(participantID: "other-fixture", weeklyRoutine: true) { q in
            XCTAssertNil(q); ex.fulfill()
        }
        wait(for: [ex], timeout: 3)
    }
}

private final class WeeklyURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let isPreview = url.path.contains("proposal-preview")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let exact = items.first { $0.name == "weekly_question_id" }?.value
        let allowed = items.contains { $0.name == "weekly_routine" && $0.value == "true" }
        if let exact {
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(items.count, 2)
            XCTAssertTrue(allowed)
            XCTAssertEqual(url.path, "/api/questions/pending/" + WeeklyFixture.owner)
            if exact == "offline" {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return
            }
        }
        if isPreview { XCTAssertFalse(allowed) }
        let status = exact == "withdrawn" || (!isPreview && !allowed) ? 204 : 200
        let body = isPreview ? """
        {"preview":true,"participant":"weekly-fixture","data_mode":"sample","contains_sample":true,"at":"2026-10-27","gates":{},"question":\(WeeklyFixture.wire)}
        """ : WeeklyFixture.wire
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: status,
                             httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        if status == 200 { client?.urlProtocol(self, didLoad: Data(body.utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}
