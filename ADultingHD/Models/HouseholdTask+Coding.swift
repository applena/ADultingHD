import Foundation

extension HouseholdTask {
    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case description
        case category
        case room
        case frequency
        case scheduleFrequency
        case estimatedMinutes
        case difficulty
        case supplies
        case isActive
        case lastCompleted
        case createdAt
        case defaultAssigneeId
        case isPersonal
        case scheduledWeekdays
        case scheduledDayOfMonth
        case scheduledMonth
        case checklist
        case scheduledOverrideDate
        case scheduledOverrideDay
        case templateID
        case createdBy
    }

    /// Decode older task files that predate optional schedule, assignment,
    /// checklist, and personal-task fields. Synthesized Codable decoding would
    /// require every stored property key even when its declaration has a
    /// default value, which would make an app update discard the existing task
    /// list as unreadable.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        description = try container.decode(String.self, forKey: .description)
        if container.contains(.room) {
            room = Self.normalizedRoom(try container.decodeIfPresent(String.self, forKey: .room))
        } else {
            // Legacy JSON had only the closed TaskCategory field. Preserve an
            // unknown string as a custom room instead of rejecting the task.
            let legacyRoom = try container.decodeIfPresent(String.self, forKey: .category)
            room = Self.roomFromLegacyCategory(legacyRoom)
        }
        let preferredFrequency = try container.decodeIfPresent(String.self, forKey: .scheduleFrequency)
        let legacyFrequency = try container.decodeIfPresent(String.self, forKey: .frequency)
        frequency = preferredFrequency.flatMap(TaskFrequency.init(rawValue:))
            ?? legacyFrequency.flatMap(TaskFrequency.init(rawValue:))
            ?? .unscheduled
        estimatedMinutes = try container.decode(Int.self, forKey: .estimatedMinutes)
        difficulty = try container.decode(Difficulty.self, forKey: .difficulty)
        supplies = try container.decode([String].self, forKey: .supplies)
        isActive = try container.decode(Bool.self, forKey: .isActive)
        lastCompleted = try container.decodeIfPresent(Date.self, forKey: .lastCompleted)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        defaultAssigneeId = try container.decodeIfPresent(UUID.self, forKey: .defaultAssigneeId)
        isPersonal = try container.decodeIfPresent(Bool.self, forKey: .isPersonal) ?? false
        scheduledWeekdays = try container.decodeIfPresent([Int].self, forKey: .scheduledWeekdays) ?? []
        scheduledDayOfMonth = try container.decodeIfPresent(Int.self, forKey: .scheduledDayOfMonth)
        scheduledMonth = try container.decodeIfPresent(Int.self, forKey: .scheduledMonth)
        checklist = try container.decodeIfPresent([ChecklistItem].self, forKey: .checklist) ?? []
        if let day = try container.decodeIfPresent(String.self, forKey: .scheduledOverrideDay) {
            scheduledOverrideDate = CalendarDay.date(from: day)
        } else {
            // Older files hold a local-midnight instant; read it as a day in
            // this device's calendar once.
            scheduledOverrideDate = try container.decodeIfPresent(Date.self, forKey: .scheduledOverrideDate)
                .map { CalendarDay.normalized($0) }
        }
        templateID = try container.decodeIfPresent(String.self, forKey: .templateID)
        createdBy = try container.decodeIfPresent(UUID.self, forKey: .createdBy)
    }


    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(name, forKey: .name)
        try container.encode(description, forKey: .description)
        if let room = Self.normalizedRoom(room) {
            try container.encode(room, forKey: .room)
        } else {
            try container.encodeNil(forKey: .room)
        }
        // Dual-write new freeform/schedule fields with legacy-safe fallbacks
        // so older clients can continue decoding records during rollout.
        try container.encode(category.rawValue, forKey: .category)
        try container.encode(frequency.rawValue, forKey: .scheduleFrequency)
        try container.encode(
            frequency == .unscheduled ? TaskFrequency.weekly.rawValue : frequency.rawValue,
            forKey: .frequency
        )
        try container.encode(estimatedMinutes, forKey: .estimatedMinutes)
        try container.encode(difficulty, forKey: .difficulty)
        try container.encode(supplies, forKey: .supplies)
        try container.encode(isActive, forKey: .isActive)
        try container.encodeIfPresent(lastCompleted, forKey: .lastCompleted)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encodeIfPresent(defaultAssigneeId, forKey: .defaultAssigneeId)
        try container.encode(isPersonal, forKey: .isPersonal)
        try container.encode(scheduledWeekdays, forKey: .scheduledWeekdays)
        try container.encodeIfPresent(scheduledDayOfMonth, forKey: .scheduledDayOfMonth)
        try container.encodeIfPresent(scheduledMonth, forKey: .scheduledMonth)
        try container.encode(checklist, forKey: .checklist)
        // The day string is authoritative; the instant (noon of that day)
        // keeps older builds reading a date that survives a time-zone change.
        if let scheduledOverrideDate {
            try container.encode(CalendarDay.string(for: scheduledOverrideDate), forKey: .scheduledOverrideDay)
            try container.encode(CalendarDay.normalized(scheduledOverrideDate), forKey: .scheduledOverrideDate)
        }
        try container.encodeIfPresent(templateID, forKey: .templateID)
        try container.encodeIfPresent(createdBy, forKey: .createdBy)
    }
}

/// A one-time or rescheduled date is a calendar day the user picked, not an
/// instant: "due Dec 10" must stay Dec 10 after flying across time zones.
