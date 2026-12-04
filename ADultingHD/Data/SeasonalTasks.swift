import Foundation

enum Hemisphere {
    case northern, southern

    /// Regions entirely or mostly south of the equator.
    private static let southernRegions: Set<String> = [
        "AR", "AO", "AU", "BO", "BR", "BW", "CL", "FJ", "LS", "MG", "MU", "MW",
        "MZ", "NA", "NZ", "PE", "PY", "SZ", "TO", "UY", "ZA", "ZM", "ZW",
    ]

    init(region: String?) {
        self = region.map { Self.southernRegions.contains($0.uppercased()) } == true ? .southern : .northern
    }
}

enum Season: String {
    case spring = "Spring"
    case summer = "Summer"
    case fall = "Fall"
    case winter = "Winter"

    /// The season on `date`. The southern hemisphere is six months off:
    /// December is summer in Australia.
    init(on date: Date, hemisphere: Hemisphere, calendar: Calendar) {
        var month = calendar.component(.month, from: date)
        if hemisphere == .southern { month = (month + 5) % 12 + 1 }
        switch month {
        case 3...5: self = .spring
        case 6...8: self = .summer
        case 9...11: self = .fall
        default: self = .winter
        }
    }

    /// Edge wrapper for views: today, in the device's region.
    static var current: Season {
        Season(on: Date(), hemisphere: Hemisphere(region: Locale.current.region?.identifier), calendar: .current)
    }

    var icon: String {
        switch self {
        case .spring: "leaf.fill"
        case .summer: "sun.max.fill"
        case .fall: "wind"
        case .winter: "snowflake"
        }
    }
}

struct SeasonalSuggestion: Identifiable {
    let id = UUID()
    let season: Season
    let name: String
    let description: String
    let suggestedRoom: String?
    let estimatedMinutes: Int
    let difficulty: Difficulty

    init(
        season: Season,
        name: String,
        description: String,
        suggestedRoom: String? = nil,
        estimatedMinutes: Int,
        difficulty: Difficulty
    ) {
        self.season = season
        self.name = name
        self.description = description
        self.suggestedRoom = suggestedRoom
        self.estimatedMinutes = estimatedMinutes
        self.difficulty = difficulty
    }

    func toTask() -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(),
            name: name,
            description: description,
            frequency: .yearly,
            estimatedMinutes: estimatedMinutes,
            difficulty: difficulty,
            supplies: [],
            isActive: true
        )
        task.room = suggestedRoom
        task.templateID = "seasonal:\(name)"
        return task
    }
}

let seasonalSuggestions: [SeasonalSuggestion] = [
    // Spring
    SeasonalSuggestion(season: .spring, name: "Deep Clean Windows", description: "Wash all windows inside and out after winter", suggestedRoom: "Living Room", estimatedMinutes: 60, difficulty: .hard),
    SeasonalSuggestion(season: .spring, name: "Service Air Conditioner", description: "Clean or replace AC filters, check refrigerant", estimatedMinutes: 30, difficulty: .medium),
    SeasonalSuggestion(season: .spring, name: "Power Wash Driveway", description: "Remove winter grime from driveway and walkways", suggestedRoom: "Outdoor", estimatedMinutes: 60, difficulty: .hard),
    SeasonalSuggestion(season: .spring, name: "Organize Garage (Spring)", description: "Post-winter garage cleanup and reorganization", suggestedRoom: "Garage", estimatedMinutes: 120, difficulty: .epic),
    SeasonalSuggestion(season: .spring, name: "Garden Prep", description: "Prep garden beds, plan plantings, start seeds", suggestedRoom: "Outdoor", estimatedMinutes: 90, difficulty: .medium),

    // Summer
    SeasonalSuggestion(season: .summer, name: "Clean Patio Furniture", description: "Wash and treat outdoor furniture for the season", suggestedRoom: "Outdoor", estimatedMinutes: 45, difficulty: .medium),
    SeasonalSuggestion(season: .summer, name: "Clean Grill", description: "Deep clean barbecue grill grates and interior", suggestedRoom: "Outdoor", estimatedMinutes: 30, difficulty: .medium),
    SeasonalSuggestion(season: .summer, name: "Check Deck/Patio for Damage", description: "Inspect and repair deck boards, stain if needed", suggestedRoom: "Outdoor", estimatedMinutes: 60, difficulty: .hard),
    SeasonalSuggestion(season: .summer, name: "Trim Hedges & Bushes", description: "Shape and trim overgrown hedges and bushes", suggestedRoom: "Outdoor", estimatedMinutes: 60, difficulty: .medium),

    // Fall
    SeasonalSuggestion(season: .fall, name: "Clean Gutters (Fall)", description: "Remove leaves and debris from gutters before winter", suggestedRoom: "Outdoor", estimatedMinutes: 60, difficulty: .epic),
    SeasonalSuggestion(season: .fall, name: "Winterize Outdoor Faucets", description: "Disconnect hoses, insulate outdoor spigots", suggestedRoom: "Outdoor", estimatedMinutes: 20, difficulty: .easy),
    SeasonalSuggestion(season: .fall, name: "Check Weather Stripping", description: "Inspect and replace worn weather stripping on doors/windows", estimatedMinutes: 30, difficulty: .medium),
    SeasonalSuggestion(season: .fall, name: "Test Heating System", description: "Run furnace/heat pump before cold weather arrives", estimatedMinutes: 15, difficulty: .easy),
    SeasonalSuggestion(season: .fall, name: "Rake Leaves", description: "Rake and bag fallen leaves from the yard", suggestedRoom: "Outdoor", estimatedMinutes: 60, difficulty: .medium),

    // Winter
    SeasonalSuggestion(season: .winter, name: "Deep Clean Closets", description: "Organize winter clothing, donate unused items", suggestedRoom: "Bedroom", estimatedMinutes: 60, difficulty: .medium),
    SeasonalSuggestion(season: .winter, name: "Clean Fireplace/Chimney", description: "Clear ash, inspect chimney, schedule cleaning if needed", suggestedRoom: "Living Room", estimatedMinutes: 30, difficulty: .medium),
    SeasonalSuggestion(season: .winter, name: "Insulate Pipes", description: "Check and insulate exposed water pipes to prevent freezing", estimatedMinutes: 30, difficulty: .medium),
    SeasonalSuggestion(season: .winter, name: "Organize Pantry (Year-End)", description: "Audit pantry, discard expired items, restock for new year", suggestedRoom: "Kitchen", estimatedMinutes: 30, difficulty: .easy),
]

extension Season {
    var suggestions: [SeasonalSuggestion] {
        seasonalSuggestions.filter { $0.season == self }
    }
}
