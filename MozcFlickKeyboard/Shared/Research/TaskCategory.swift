import Foundation
import CryptoKit

/// The server exposes only confirmed IDs and descriptions, not the underlying log.
public struct ConfirmedTaskList: Decodable {
    private struct Item: Decodable {
        let id: String
        let description: String
        let activity: String?
    }
    private let participantID: String
    private let tasks: [Item]

    public func targets(for owner: String) -> [TaskCategoryTarget]? {
        guard owner == participantID, TaskCategoryTarget.validOwner(owner) else { return nil }
        var seen: Set<String> = []
        return tasks.compactMap { item in
            guard seen.insert(item.id).inserted else { return nil }
            return TaskCategoryTarget(owner: owner, key: item.id, title: item.description,
                                      activity: item.activity)
        }
    }
}

/// A category is metadata on a *specific* task. It is neither an activityCheck
/// answer nor a reason to rename, merge or re-segment place/task observations.
public struct TaskCategoryTarget {
    public let participantID: String
    public let classID: String
    public let title: String
    public let activity: String?
    public let questionID: String?
    private let expiresAt: Date?

    /// Same non-identifying display token as the server. Never used as a key.
    public var displayTag: String { Self.displayTag(for: classID) }
    public static func displayTag(for classID: String) -> String {
        "#" + SHA256.hash(data: Data(classID.utf8)).prefix(3).map { String(format: "%02X", $0) }.joined()
    }

    public static let clear = "unclassified"
    private static let choices = Set(ResearchActivityCatalog.categories.flatMap { $0.activities.map(\.value) })

    public static func validOwner(_ id: String) -> Bool {
        !id.hasSuffix("-sample") && id.range(of: #"\A[A-Za-z0-9_-]{1,100}\z"#, options: .regularExpression) != nil
    }

    fileprivate init?(owner: String, key: String, title: String, activity: String?,
                      questionID: String? = nil, expiresAt: Date? = nil) {
        guard Self.validOwner(owner),
              key.range(of: #"\Atask_[A-Za-z0-9_-]{1,100}\z"#, options: .regularExpression) != nil,
              !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              activity.map({ Self.choices.contains($0) }) ?? true else { return nil }
        self.participantID = owner
        self.classID = key
        self.title = title
        self.activity = activity
        self.questionID = questionID
        self.expiresAt = expiresAt
    }

    /// Call only after both stores have accepted the identity answer. Never infer
    /// an ID from display text, candidate order or the currently predicted task.
    public init?(confirmed candidate: ProposalCandidate, value: String, owner: String, now: Date = Date()) {
        let q = candidate.question
        guard !candidate.isPreview, q.kind == .taskCheck, q.context.externalTrigger == "server-v2",
              q.participantID == owner, !q.id.isEmpty, q.id.count <= 186,
              q.detectedAt <= now, let expires = q.expiresAt, expires > now,
              q.unclassifiedTaskIDs?.contains(value) == true,
              let option = q.options.first(where: { $0.value == value }) else { return nil }
        self.init(owner: owner, key: value, title: option.label, activity: nil, questionID: q.id, expiresAt: expires)
    }

    public func event(activity code: String, owner: String, at: Date = Date()) -> ResearchWorkflowEvent? {
        guard participantID == owner, expiresAt.map({ at < $0 }) ?? true,
              Self.choices.contains(code) || (code == Self.clear && questionID == nil && activity != nil)
        else { return nil }
        var payload: [String: ResearchValue] = ["class_id": .string(classID), "activity": .string(code)]
        if let questionID { payload["question_id"] = .string(questionID) }
        let id = questionID.map { "task-category-" + $0 } ?? UUID().uuidString
        return ResearchWorkflowEvent(kind: "task_category", payload: payload, at: at,
                                     id: id, participantID: owner)
    }

    @discardableResult
    public func save(activity code: String, server: String) -> Bool {
        let state = NarrativeState()
        guard state.narrativeEnabled, state.proposalDataSource == .actual,
              let event = event(activity: code, owner: state.participantID) else { return false }
        return ResearchWorkflow.enqueue(event, boundTo: server)
    }
}

public extension PendingQuestion {
    /// The app and keyboard observe the same request. Check again on selection,
    /// since either UI may have answered while the other was still open.
    func isStaleTaskCheck(in state: NarrativeState, now: Date = Date()) -> Bool {
        guard kind == .taskCheck else { return false }
        return !state.narrativeEnabled || state.proposalDataSource != .actual
            || participantID != state.participantID || state.hasAnsweredRequest(id)
            || (expiresAt.map { $0 <= now } ?? false)
    }
}
