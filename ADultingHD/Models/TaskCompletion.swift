import Foundation

// MARK: - Task Completion

struct TaskCompletion: Codable, Identifiable {
    /// Legacy completions without a profile belong to the device user.
    func isBy(_ profileID: UUID) -> Bool {
        profileId == nil || profileId == profileID
    }

    /// When looking up a known task in this household, include its legacy
    /// completions without recorded household provenance.
    func matchesHouseholdOrLegacy(_ householdID: UUID) -> Bool {
        householdId == nil || householdId == householdID
    }

    let id: UUID
    let taskId: UUID
    let taskName: String
    let completedAt: Date
    let xpEarned: Int
    let streakBonus: Int
    let notes: String?
    var profileId: UUID?  // nil = legacy data; set to completing member's profile id

    /// Local workspace provenance, assigned at completion or when reading its
    /// CloudKit zone. Never infer membership from a catalog task UUID: the same
    /// chore can exist in several homes. This field does not need a CK schema change.
    var householdId: UUID? = nil

    /// Daily/weekly/monthly consistency bonus XP this completion happened to
    /// trigger, keyed by period name ("daily"/"weekly"/"monthly") — see
    /// `RewardEngine.periodBonuses`. nil for legacy data or a completion that
    /// triggered no period bonus. It is also the "already awarded" record:
    /// a period is paid once per user, to the first completion that earns
    /// it, so undoing that completion lets the period be earned again.
    var periodBonuses: [String: Int]?

    /// The one-time due date cleared by this completion, retained so undo can
    /// restore an unscheduled task to the exact planning state it had before.
    var oneTimeDueDate: Date? = nil

    /// A completion of a personal task, set when it is recorded (or when its
    /// task is made personal). It never goes to a CloudKit zone, so this
    /// field needs no CK schema change; iCloud Documents carries it to the
    /// user's other devices.
    var isPersonal = false

    static let maxXPEarned = 100_000
    static let maxStreakBonus = 10_000
    static let maxPeriodBonus = 10_000

    /// XP this completion contributed, including any streak bonus. Excludes
    /// `periodBonuses` (those are added straight to `profile.totalXP`, not
    /// attributed to a single task) — the canonical sum wherever a single
    /// completion's XP is displayed or totaled.
    var totalXP: Int {
        xpEarned.clamped(to: 0...Self.maxXPEarned)
            .saturatingAdding(streakBonus.clamped(to: 0...Self.maxStreakBonus))
    }
    /// The consistency bonuses this completion earned.
    var periodBonusTotal: Int {
        periodBonuses?.values.reduce(0) { $0.saturatingAdding($1.clamped(to: 0...Self.maxPeriodBonus)) } ?? 0
    }

    static func sanitizedPeriodBonuses(_ bonuses: [String: Int]?) -> [String: Int]? {
        bonuses?.mapValues { $0.clamped(to: 0...maxPeriodBonus) }
    }

    func sanitized() -> TaskCompletion {
        TaskCompletion(
            id: id,
            taskId: taskId,
            taskName: taskName,
            completedAt: completedAt,
            xpEarned: xpEarned.clamped(to: 0...Self.maxXPEarned),
            streakBonus: streakBonus.clamped(to: 0...Self.maxStreakBonus),
            notes: notes,
            profileId: profileId,
            householdId: householdId,
            periodBonuses: Self.sanitizedPeriodBonuses(periodBonuses),
            oneTimeDueDate: oneTimeDueDate,
            isPersonal: isPersonal
        )
    }

    /// `completions` with those of `taskIDs` marked personal. With a
    /// `householdID`, only that household's (and unattributed legacy) ones;
    /// the same catalog task id can belong to several homes.
    static func markingPersonal(
        _ completions: [TaskCompletion], taskIDs: Set<UUID>, in householdID: UUID? = nil
    ) -> [TaskCompletion] {
        guard !taskIDs.isEmpty else { return completions }
        return completions.map { completion in
            guard !completion.isPersonal, taskIDs.contains(completion.taskId),
                  householdID == nil || completion.householdId == nil || completion.householdId == householdID
            else { return completion }
            return completion.asPersonal
        }
    }

    var asPersonal: TaskCompletion {
        var marked = self
        marked.isPersonal = true
        return marked
    }
}

// MARK: - Tolerant decoding
//
// Synthesized decoding fails on any missing key, and a profile that fails to
// decode takes households.json with it. Only identity fields are required;
// everything else falls back to its default. See "Changing persisted models"
// in CLAUDE.md.

extension TaskCompletion {
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        taskId = try c.decode(UUID.self, forKey: .taskId)
        completedAt = try c.decode(Date.self, forKey: .completedAt)
        taskName = try c.decodeIfPresent(String.self, forKey: .taskName) ?? ""
        xpEarned = try c.decodeIfPresent(Int.self, forKey: .xpEarned) ?? 0
        streakBonus = try c.decodeIfPresent(Int.self, forKey: .streakBonus) ?? 0
        notes = try c.decodeIfPresent(String.self, forKey: .notes)
        profileId = try c.decodeIfPresent(UUID.self, forKey: .profileId)
        householdId = try c.decodeIfPresent(UUID.self, forKey: .householdId)
        periodBonuses = try c.decodeIfPresent([String: Int].self, forKey: .periodBonuses)
        oneTimeDueDate = try c.decodeIfPresent(Date.self, forKey: .oneTimeDueDate)
        isPersonal = try c.decodeIfPresent(Bool.self, forKey: .isPersonal) ?? false
    }
}
