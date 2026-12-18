import Foundation

/// Four nominal emotions. Deliberately has no conversion to fatigue or the mood 1...5 scale.
public enum WeatherMood: String, Codable, CaseIterable {
    case happy, normal, sad, angry
    public var label: String {
        switch self {
        case .happy: return "☀️ 晴れ・うれしい"
        case .normal: return "☁️ くもり・ふつう"
        case .sad: return "🌧️ 雨・悲しい"
        case .angry: return "⛈️ 雷・いらだち"
        }
    }
}

public enum ResearchValue: Codable {
    case string(String), number(Double), bool(Bool)
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let x = try? c.decode(Bool.self) { self = .bool(x) }
        else if let x = try? c.decode(Double.self) { self = .number(x) }
        else { self = .string(try c.decode(String.self)) }
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self { case .string(let x): try c.encode(x); case .number(let x): try c.encode(x); case .bool(let x): try c.encode(x) }
    }
}

public struct ResearchWorkflowEvent: Codable {
    public let schema_version: String
    public let event_id: String
    public let participant_id: String
    public let occurred_at: Date
    public let kind: String
    public let payload: [String: ResearchValue]
    public init(kind: String, payload: [String: ResearchValue], at: Date = Date(),
                id: String = UUID().uuidString, participantID: String? = nil) {
        self.schema_version = "research-v2"
        self.kind = kind; self.payload = payload; self.occurred_at = at; self.event_id = id
        self.participant_id = participantID ?? NarrativeState().participantID
    }
}

public struct WorkflowPreferences: Codable {
    public var locationEnabled = false // Legacy preference retained solely for upgrade cleanup.
    public var notificationsEnabled = false
    public var interventionsEnabled = true
    public var dailyLimit = 4
    public var interventionLimit = 2
    public var gapMinutes = 60
    public init() {}
    public static var current: WorkflowPreferences {
        get {
            guard let data = UserDefaults(suiteName: AppConfig.appGroupID)?.data(forKey: "research.workflow.preferences"),
                  let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
            return value
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            UserDefaults(suiteName: AppConfig.appGroupID)?.set(data, forKey: "research.workflow.preferences")
        }
    }
}

/// All event writes are durable before transmission; answers survive process termination/offline use.
public enum ResearchWorkflow {
    @discardableResult
    public static func emit(kind: String, payload: [String: ResearchValue], at: Date = Date(), id: String = UUID().uuidString) -> Bool {
        guard kind != "place_visit" else { return false }
        let e = ResearchWorkflowEvent(kind: kind, payload: payload, at: at, id: id)
        return enqueue(e)
    }
    /// The selected task and its owner travel together even across a settings change.
    static func enqueue(_ e: ResearchWorkflowEvent, boundTo server: String? = nil) -> Bool {
        let state = NarrativeState()
        let base = state.backendBaseURL
        guard state.participantID == e.participant_id, server == nil || server == base else { return false }
        let box = ResearchEventOutbox()
        let saved = box.enqueue(e, route: "api/research/\(e.participant_id)/events",
                                id: e.event_id, boundTo: server)
        if saved { box.flush(baseURL: base) }
        return saved
    }
    @discardableResult
    public static func questionState(_ q: PendingQuestion, _ value: String) -> Bool {
        if q.kind == .weeklyRoutineCheck {
            let event = ResearchWorkflowEvent(kind: "question_state",
                payload: ["question_id": .string(q.id), "state": .string(value)], participantID: q.participantID)
            return enqueue(event, boundTo: NarrativeState().backendBaseURL)
        }
        return emit(kind: "question_state", payload: ["question_id": .string(q.id), "state": .string(value)])
    }
    public static func syncPreferences() {
        let p = WorkflowPreferences.current
        emit(kind: "preferences", payload: ["questions_enabled": .bool(NarrativeState().narrativeEnabled),
            "interventions_enabled": .bool(p.interventionsEnabled), "daily_limit": .number(Double(p.dailyLimit)),
            "intervention_limit": .number(Double(p.interventionLimit)), "gap_minutes": .number(Double(p.gapMinutes))])
    }
    /// The answer labels the observation at question issuance, not a potentially delayed reply.
    public static func contextAnswer(_ q: PendingQuestion, value: String) -> [String: ResearchValue]? {
        guard q.kind == .placeCheck || q.kind == .taskCheck,
              q.options.contains(where: { $0.value == value }) else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return ["axis": .string(q.kind == .placeCheck ? "place" : "task"),
                "class_id": .string(value), "question_id": .string(q.id),
                "start": .string(formatter.string(from: q.detectedAt.addingTimeInterval(-300))),
                "end": .string(formatter.string(from: q.detectedAt))]
    }
    /// Specialized annotations are separate from model labels and generic narrative answers.
    @discardableResult
    public static func annotate(_ q: PendingQuestion, value: String) -> Bool {
        var saved = true
        let id = "answer-annotation-" + q.id
        if q.kind == .placeCheck || q.kind == .taskCheck {
            guard let body = contextAnswer(q, value: value) else { return false }
            let event = ResearchWorkflowEvent(kind: "context_label", payload: body,
                                              id: "context-answer-" + q.id, participantID: q.participantID)
            let server = q.kind == .taskCheck && q.unclassifiedTaskIDs != nil ? NarrativeState().backendBaseURL : nil
            saved = enqueue(event, boundTo: server)
        } else if q.kind == .weatherMood || q.kind == .morningMood {
            var body: [String: ResearchValue] = ["weather": .string(value)]
            if q.context.externalTrigger == "server-v2" { body["question_id"] = .string(q.id) }
            saved = emit(kind: "weather_mood", payload: body, id: id)
        } else if q.kind == .typingReason {
            saved = emit(kind: "typing_reason", payload: ["question_id": .string(q.id), "reason": .string(value)], id: id)
        } else if q.kind == .supportOutcome {
            let parts = value.split(separator: ":").map(String.init)
            guard parts.count == 3, let related = q.relatedID else { return false }
            let executed = parts[2] != "not_executed"
            saved = emit(kind: "intervention_outcome", payload: ["question_id": .string(related),
                "action": .string(parts[1]), "executed": .bool(executed),
                "helpfulness": .string(executed ? parts[2] : "unknown")], id: id)
        }
        guard saved else { return false }
        if value == "stop" {
            guard questionState(q, "stop") else { return false }
            var p = WorkflowPreferences.current; p.interventionsEnabled = false; WorkflowPreferences.current = p
        } else if value == "declined" { return questionState(q, "declined") }
        return true
    }
}

public extension PendingQuestion {
    var isAdaptiveSupport: Bool {
        guard context.externalTrigger == "server-v2" else { return false }
        return (kind == .currentState && (eventType.hasPrefix("support_pre:") || eventType.hasPrefix("support_post:")))
            || (kind == .breakCheck && eventType.hasPrefix("support_discovery:"))
            || (kind == .supportOutcome && eventType.hasPrefix("support_outcome:"))
    }
    var isAdaptiveSupportFollowup: Bool {
        isAdaptiveSupport && !eventType.hasPrefix("support_pre:")
    }
    var adaptiveAssessmentTitle: String? {
        guard isAdaptiveSupport, kind == .currentState else { return nil }
        return eventType.hasPrefix("support_pre:") ? "休憩前の状態" : "休憩後の状態"
    }
}

public enum ResearchPresentation {
    struct Display: Codable {
        let id: String
        let at: Date
        let intervention: Bool
        // Scheduling is not the same as showing the actionable keyboard UI.
        // Missing on old, already-counted displays: do not replay those.
        var notificationOnly: Bool? = nil

        func canContinueInKeyboard(_ q: PendingQuestion) -> Bool {
            notificationOnly == true && id == q.id && q.context.externalTrigger == "server-v2"
                && (q.kind == .weeklyRoutineCheck || (q.kind == .taskCheck && q.unclassifiedTaskIDs != nil))
        }
    }
    private static var displays: [Display] {
        get {
            guard let data = UserDefaults(suiteName: AppConfig.appGroupID)?.data(forKey: "research.displays"),
                  let values = try? JSONDecoder().decode([Display].self, from: data) else { return [] }
            return values.filter { Date().timeIntervalSince($0.at) < 7 * 86400 }
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { UserDefaults(suiteName: AppConfig.appGroupID)?.set(data, forKey: "research.displays") }
        }
    }
    public static func canShow(_ q: PendingQuestion, now: Date = Date()) -> Bool {
        canShow(q, now: now, allowingRedisplay: false)
    }
    /// 追加: 呼び出し側が直前の未回答currentStateと確認した場合だけ、既存表示の続きとして再表示を許す。
    public static func canShow(_ q: PendingQuestion, now: Date, allowingRedisplay: Bool,
                               continuingScheduledTask: Bool = false) -> Bool {
        let p = WorkflowPreferences.current
        guard NarrativeState().narrativeEnabled, q.expiresAt.map({ $0 > now }) ?? true else { return false }
        guard (q.kind != .breakCheck && !q.isAdaptiveSupport) || p.interventionsEnabled else { return false }
        let today = displays.filter { ResearchClock.calendar.isDate($0.at, inSameDayAs: now) }
        if continuingScheduledTask, today.contains(where: { $0.canContinueInKeyboard(q) }) { return true }
        if allowingRedisplay, q.kind == .currentState || q.kind == .weeklyRoutineCheck, today.contains(where: { $0.id == q.id }) { return true }
        guard !today.contains(where: { $0.id == q.id }), today.count < p.dailyLimit else { return false }
        if q.kind == .breakCheck && today.filter({ $0.intervention }).count >= p.interventionLimit { return false }
        if q.isAdaptiveSupportFollowup { return true }
        return today.last.map { now.timeIntervalSince($0.at) >= Double(p.gapMinutes) * 60 } ?? true
    }
    static func recording(_ q: PendingQuestion, in existing: [Display], now: Date, notificationOnly: Bool) -> [Display] {
        var list = existing
        if let i = list.firstIndex(where: { $0.id == q.id }) {
            guard !notificationOnly, list[i].notificationOnly == true else { return existing }
            list[i].notificationOnly = false
        } else {
            list.append(Display(id: q.id, at: now, intervention: q.kind == .breakCheck,
                                notificationOnly: notificationOnly))
        }
        return list
    }

    public static func record(_ q: PendingQuestion, now: Date = Date(), notificationOnly: Bool = false) {
        displays = recording(q, in: displays, now: now, notificationOnly: notificationOnly)
    }
}

/// Shared parent/keyboard assessment contract. Missing items stay missing, never zero-filled.
public enum StateAssessment {
    public static let keys = ["mood", "fatigue", "stress", "concentration", "sleepiness"]
    public static let names = ["気分", "疲労", "ストレス", "集中度", "眠気"]
    public static func prompt(index: Int, daily: Bool) -> String {
        return "\(daily ? "今日全体" : "今")の\(names[index])は？（\(index + 1)/5）"
    }
    public static func options(index: Int) -> [QuestionOption] {
        let endpoints = index == 0 ? ("とても悪い", "とても良い") : index == 3 ? ("とても低い", "とても高い") : ("まったくない", "とても強い")
        return (1...5).map { n in QuestionOption(label: "\(n)\(n == 1 ? "：" + endpoints.0 : n == 5 ? "：" + endpoints.1 : "")", value: "scale:\(keys[index]):\(n)") }
            + [QuestionOption(label: "この項目をスキップ", value: "scale:\(keys[index]):skip")]
    }
}
