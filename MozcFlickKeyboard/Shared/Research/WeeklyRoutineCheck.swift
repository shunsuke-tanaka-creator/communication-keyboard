import Foundation

/// A response describes the participant's recollection or intention. It must not
/// become a timestamped observation, a task label or evidence for next week's prompt.
public enum WeeklyRoutineLookup {
    case current(PendingQuestion)
    case withdrawn
    case unavailable
}

public enum WeeklyRoutineCheck {
    public static let choices: Set<String> = ["routine_done", "routine_later_today",
                                              "routine_not_today", "routine_skip"]

    public static func isOpen(_ q: PendingQuestion, participantID: String, now: Date) -> Bool {
        let cal = ResearchClock.calendar
        return q.kind == .weeklyRoutineCheck && q.context.externalTrigger == "server-v2"
            && q.participantID == participantID && TaskCategoryTarget.validOwner(participantID)
            && !q.id.isEmpty && !q.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !q.allowFreeText && q.options.count == choices.count
            && Set(q.options.map(\.value)) == choices
            && q.options.allSatisfy { !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && q.detectedAt <= now && cal.isDate(q.detectedAt, inSameDayAs: now)
            && (q.expiresAt.map { now < $0 } ?? false) && (8..<22).contains(cal.component(.hour, from: now))
    }

    public static func answer(_ value: String, for q: PendingQuestion, participantID: String, now: Date) -> NarrativeEvent? {
        guard isOpen(q, participantID: participantID, now: now), choices.contains(value) else { return nil }
        return NarrativeEvent.make(from: q, answer: QuestionAnswer(label: value),
                                   typing: nil, answeredAt: now, source: "keyboard")
    }
}
