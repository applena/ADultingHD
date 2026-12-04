import Foundation

/// A suggested task template that users can add to their task list.
struct CatalogTask: Identifiable {
    let id = UUID()
    let name: String
    let description: String
    let suggestedRoom: String?
    let suggestedFrequency: TaskFrequency
    let estimatedMinutes: Int
    let difficulty: Difficulty
    let supplies: [String]

    init(
        name: String,
        description: String,
        suggestedRoom: String? = nil,
        suggestedFrequency: TaskFrequency,
        estimatedMinutes: Int,
        difficulty: Difficulty,
        supplies: [String]
    ) {
        self.name = name
        self.description = description
        self.suggestedRoom = suggestedRoom
        self.suggestedFrequency = suggestedFrequency
        self.estimatedMinutes = estimatedMinutes
        self.difficulty = difficulty
        self.supplies = supplies
    }

    func toHouseholdTask() -> HouseholdTask {
        var task = HouseholdTask(
            id: UUID(),
            name: name,
            description: description,
            frequency: suggestedFrequency,
            estimatedMinutes: estimatedMinutes,
            difficulty: difficulty,
            supplies: supplies,
            isActive: true
        )
        task.room = suggestedRoom
        task.templateID = "catalog:\(name)"
        return task.withDefaultSchedule()
    }
}

/// Creates a lightweight custom task from the onboarding search composer.
/// Users can refine its schedule and details from the task editor later.
func makeOnboardingCustomTask(named name: String) -> HouseholdTask? {
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else { return nil }

    return HouseholdTask(
        id: UUID(),
        name: trimmedName,
        description: "",
        frequency: .unscheduled,
        estimatedMinutes: 15,
        difficulty: .medium,
        supplies: [],
        isActive: true
    ).withDefaultSchedule()
}

private let onboardingRecommendationNamesByLocation: [HomeLocation: [String]] = [
    .entryway: ["Tidy the entryway", "Clean the front door", "Sort shoes and bags"],
    .livingRoom: ["Tidy up living room", "Vacuum living room floor", "Dust shelves and surfaces"],
    .kitchen: ["Wash dishes", "Wipe kitchen counters", "Scrub the kitchen sink"],
    .bathroom: ["Wipe bathroom sink and mirror", "Scrub the toilet", "Swap out bathroom towels"],
    .bedroom: ["Make the bed", "Change bed sheets", "Dust bedroom surfaces"],
    .laundryRoom: ["Do a load of laundry", "Fold and put away clean laundry", "Wash towels and linens"],
    .office: ["Clear the desk", "Organize cables and chargers", "Sort paperwork"],
    .garage: ["Sweep garage floor", "Organize garage tools", "Check garage door safety"],
    .outsideArea: ["Sweep patio or balcony", "Water plants", "Mow or edge the lawn"],
    .diningRoom: ["Wipe the dining table"],
    .basement: ["Tidy the basement"],
    .playroom: ["Reset the playroom"],
    .nursery: ["Tidy the nursery"],
    .guestRoom: ["Refresh the guest room"],
    .storage: ["Organize one storage area"],
]

/// Returns a small, deterministic set of catalog tasks for the spaces a user
/// selected on the home map. The locations only filter this lookup: the
/// returned values are still independent `CatalogTask` records that become
/// top-level `HouseholdTask` values when selected.
func onboardingRecommendedCatalogTasks(for locations: Set<HomeLocation>) -> [CatalogTask] {
    guard !locations.isEmpty else { return [] }

    var selectedNames = Set<String>()
    var recommendations: [CatalogTask] = []

    for location in HomeLocation.allCases where locations.contains(location) {
        let preferredNames = onboardingRecommendationNamesByLocation[location] ?? []
        let locationTasks = taskCatalog.filter { task in
            guard let suggestedRoom = task.suggestedRoom else { return false }
            return location.matches(taskRoom: suggestedRoom)
        }
        let preferred = preferredNames.compactMap { preferredName in
            locationTasks.first { $0.name == preferredName }
        }
        let fallback = locationTasks.filter { !preferredNames.contains($0.name) }

        for task in (preferred + fallback).prefix(3) where selectedNames.insert(task.name).inserted {
            recommendations.append(task)
        }
    }

    // Whole-home tasks are useful regardless of which spaces were selected,
    // but stay bounded so a location selection remains meaningful.
    for task in taskCatalog.filter({ $0.suggestedRoom == nil }).prefix(3)
        where selectedNames.insert(task.name).inserted {
        recommendations.append(task)
    }

    return recommendations
}

// ~70 cleaning and maintenance tasks for someone setting up their first home.

let taskCatalog: [CatalogTask] = [

    // MARK: - Kitchen (10)

    CatalogTask(
        name: "Wash dishes",
        description: "Hand-wash or load the dishwasher and clear the sink.",
        suggestedRoom: "Kitchen", suggestedFrequency: .daily, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Dish soap", "Sponge"]
    ),
    CatalogTask(
        name: "Wipe kitchen counters",
        description: "Spray and wipe all counter surfaces; put items back in place.",
        suggestedRoom: "Kitchen", suggestedFrequency: .daily, estimatedMinutes: 5, difficulty: .easy,
        supplies: ["All-purpose cleaner", "Microfiber cloth"]
    ),
    CatalogTask(
        name: "Clean stovetop",
        description: "Wipe burners, drip pans, and surrounding area to remove grease splatter.",
        suggestedRoom: "Kitchen", suggestedFrequency: .weekly, estimatedMinutes: 15, difficulty: .medium,
        supplies: ["Degreaser", "Scrub brush", "Paper towels"]
    ),
    CatalogTask(
        name: "Clean microwave inside and out",
        description: "Steam with vinegar water, then wipe interior walls, turntable, and door.",
        suggestedRoom: "Kitchen", suggestedFrequency: .biweekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["White vinegar", "Microfiber cloth"]
    ),
    CatalogTask(
        name: "Clean out the fridge",
        description: "Toss expired food, wipe down shelves and drawers, restock neatly.",
        suggestedRoom: "Kitchen", suggestedFrequency: .biweekly, estimatedMinutes: 20, difficulty: .medium,
        supplies: ["Baking soda", "Sponge", "Trash bag"]
    ),
    CatalogTask(
        name: "Scrub the kitchen sink",
        description: "Scrub basin with baking soda, polish the faucet, clean the drain screen.",
        suggestedRoom: "Kitchen", suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Baking soda", "Dish soap", "Sponge"]
    ),
    CatalogTask(
        name: "Sweep and mop kitchen floor",
        description: "Sweep up crumbs then mop the whole kitchen floor.",
        suggestedRoom: "Kitchen", suggestedFrequency: .weekly, estimatedMinutes: 15, difficulty: .medium,
        supplies: ["Broom", "Mop", "Floor cleaner"]
    ),
    CatalogTask(
        name: "Empty and clean trash can",
        description: "Take out the kitchen trash bag and wipe down the inside of the bin.",
        suggestedRoom: "Kitchen", suggestedFrequency: .weekly, estimatedMinutes: 5, difficulty: .easy,
        supplies: ["Trash bags", "Disinfecting spray"]
    ),
    CatalogTask(
        name: "Clean oven",
        description: "Deep-clean oven interior, racks, and door glass — important for deposit.",
        suggestedRoom: "Kitchen", suggestedFrequency: .quarterly, estimatedMinutes: 45, difficulty: .hard,
        supplies: ["Oven cleaner", "Rubber gloves", "Scrub pad"]
    ),
    CatalogTask(
        name: "Wipe cabinet fronts and handles",
        description: "Remove grease and fingerprints from cabinet doors and drawer pulls.",
        suggestedRoom: "Kitchen", suggestedFrequency: .monthly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["All-purpose cleaner", "Microfiber cloth"]
    ),

    // MARK: - Bathroom (8)

    CatalogTask(
        name: "Wipe bathroom sink and mirror",
        description: "Spray and wipe the sink, faucet, counter, and mirror.",
        suggestedRoom: "Bathroom", suggestedFrequency: .twiceWeekly, estimatedMinutes: 5, difficulty: .easy,
        supplies: ["Glass cleaner", "Bathroom cleaner", "Paper towels"]
    ),
    CatalogTask(
        name: "Scrub the toilet",
        description: "Clean bowl with brush, wipe seat, lid, base, and handle.",
        suggestedRoom: "Bathroom", suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .medium,
        supplies: ["Toilet cleaner", "Toilet brush", "Rubber gloves"]
    ),
    CatalogTask(
        name: "Clean shower and tub",
        description: "Scrub walls, tub floor, fixtures, and glass door or curtain.",
        suggestedRoom: "Bathroom", suggestedFrequency: .weekly, estimatedMinutes: 20, difficulty: .medium,
        supplies: ["Shower cleaner", "Scrub brush", "Squeegee"]
    ),
    CatalogTask(
        name: "Wash shower curtain liner",
        description: "Toss the liner in the wash or replace it to prevent mildew.",
        suggestedRoom: "Bathroom", suggestedFrequency: .monthly, estimatedMinutes: 5, difficulty: .easy,
        supplies: ["Laundry detergent"]
    ),
    CatalogTask(
        name: "Sweep and mop bathroom floor",
        description: "Sweep hair and dust, then mop the bathroom floor.",
        suggestedRoom: "Bathroom", suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Broom", "Mop", "Floor cleaner"]
    ),
    CatalogTask(
        name: "Swap out bathroom towels",
        description: "Replace used towels and hand towels with fresh ones.",
        suggestedRoom: "Bathroom", suggestedFrequency: .twiceWeekly, estimatedMinutes: 3, difficulty: .easy,
        supplies: []
    ),
    CatalogTask(
        name: "Scrub bathroom grout and tile",
        description: "Deep-clean grout lines in shower and floor tile to prevent mold.",
        suggestedRoom: "Bathroom", suggestedFrequency: .monthly, estimatedMinutes: 30, difficulty: .hard,
        supplies: ["Grout cleaner", "Stiff brush", "Rubber gloves"]
    ),
    CatalogTask(
        name: "Clean exhaust fan cover",
        description: "Remove the vent cover, rinse off dust, and let dry before replacing.",
        suggestedRoom: "Bathroom", suggestedFrequency: .quarterly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Dish soap"]
    ),

    // MARK: - Bedroom (6)

    CatalogTask(
        name: "Make the bed",
        description: "Straighten sheets, fluff pillows, and pull up the comforter.",
        suggestedRoom: "Bedroom", suggestedFrequency: .daily, estimatedMinutes: 3, difficulty: .easy,
        supplies: []
    ),
    CatalogTask(
        name: "Change bed sheets",
        description: "Strip sheets and pillowcases, put on a fresh set.",
        suggestedRoom: "Bedroom", suggestedFrequency: .weekly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Fresh sheets", "Pillowcases"]
    ),
    CatalogTask(
        name: "Dust bedroom surfaces",
        description: "Dust nightstands, dresser tops, shelves, and windowsills.",
        suggestedRoom: "Bedroom", suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Dusting cloth"]
    ),
    CatalogTask(
        name: "Vacuum or sweep bedroom floor",
        description: "Vacuum carpet (or sweep hard floor), under the bed, and along baseboards.",
        suggestedRoom: "Bedroom", suggestedFrequency: .weekly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Vacuum cleaner"]
    ),
    CatalogTask(
        name: "Organize closet",
        description: "Return stray clothes to hangers, sort shoes, declutter the shelf.",
        suggestedRoom: "Bedroom", suggestedFrequency: .monthly, estimatedMinutes: 20, difficulty: .medium,
        supplies: []
    ),
    CatalogTask(
        name: "Flip or rotate mattress",
        description: "Rotate 180 degrees (or flip if double-sided) for even wear.",
        suggestedRoom: "Bedroom", suggestedFrequency: .quarterly, estimatedMinutes: 10, difficulty: .medium,
        supplies: []
    ),

    // MARK: - Living Room (7)

    CatalogTask(
        name: "Tidy up living room",
        description: "Put remotes, blankets, and items back in place; straighten cushions.",
        suggestedRoom: "Living Room", suggestedFrequency: .daily, estimatedMinutes: 5, difficulty: .easy,
        supplies: []
    ),
    CatalogTask(
        name: "Dust shelves and surfaces",
        description: "Dust TV stand, bookshelves, coffee table, and lamp bases.",
        suggestedRoom: "Living Room", suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Dusting cloth"]
    ),
    CatalogTask(
        name: "Vacuum living room floor",
        description: "Vacuum carpet or rugs, along baseboards, and under furniture edges.",
        suggestedRoom: "Living Room", suggestedFrequency: .weekly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Vacuum cleaner"]
    ),
    CatalogTask(
        name: "Wipe TV and electronics",
        description: "Gently clean TV screen, game consoles, and remotes.",
        suggestedRoom: "Living Room", suggestedFrequency: .biweekly, estimatedMinutes: 5, difficulty: .easy,
        supplies: ["Screen cleaner", "Microfiber cloth"]
    ),
    CatalogTask(
        name: "Vacuum couch and cushions",
        description: "Pull off cushions, vacuum crumbs and pet hair, replace cushions.",
        suggestedRoom: "Living Room", suggestedFrequency: .biweekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Vacuum cleaner"]
    ),
    CatalogTask(
        name: "Clean interior windows",
        description: "Spray and wipe all window glass from inside; wipe sills and tracks.",
        suggestedRoom: "Living Room", suggestedFrequency: .monthly, estimatedMinutes: 20, difficulty: .medium,
        supplies: ["Glass cleaner", "Microfiber cloth"]
    ),
    CatalogTask(
        name: "Wipe baseboards",
        description: "Wipe dust and scuffs off baseboards around the room.",
        suggestedRoom: "Living Room", suggestedFrequency: .monthly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Damp cloth"]
    ),

    // MARK: - Laundry (5)

    CatalogTask(
        name: "Do a load of laundry",
        description: "Sort, wash, dry, and put away one load of clothes.",
        suggestedRoom: "Laundry", suggestedFrequency: .twiceWeekly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Laundry detergent"]
    ),
    CatalogTask(
        name: "Wash towels and linens",
        description: "Gather all used bath and kitchen towels and run a hot wash.",
        suggestedRoom: "Laundry", suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Laundry detergent"]
    ),
    CatalogTask(
        name: "Fold and put away clean laundry",
        description: "Fold the clean pile and return everything to drawers and closets.",
        suggestedRoom: "Laundry", suggestedFrequency: .twiceWeekly, estimatedMinutes: 15, difficulty: .easy,
        supplies: []
    ),
    CatalogTask(
        name: "Clean washing machine",
        description: "Run an empty hot cycle with cleaner; wipe the door seal and tray.",
        suggestedRoom: "Laundry", suggestedFrequency: .monthly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Washing machine cleaner", "Microfiber cloth"]
    ),
    CatalogTask(
        name: "Clean lint trap and dryer",
        description: "Remove lint from the trap, wipe the drum, check the vent hose.",
        suggestedRoom: "Laundry", suggestedFrequency: .monthly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Lint brush"]
    ),

    // MARK: - Entryway (3)

    CatalogTask(
        name: "Tidy the entryway",
        description: "Put shoes, bags, and everyday items back in their places by the door.",
        suggestedRoom: HomeLocation.entryway.taskRoom,
        suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: []
    ),
    CatalogTask(
        name: "Clean the front door",
        description: "Wipe the door, handle, frame, and any fingerprints around the entry.",
        suggestedRoom: HomeLocation.entryway.taskRoom,
        suggestedFrequency: .monthly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["All-purpose cleaner", "Microfiber cloth"]
    ),
    CatalogTask(
        name: "Sort shoes and bags",
        description: "Pair shoes and return bags, coats, and accessories to their storage spots.",
        suggestedRoom: HomeLocation.entryway.taskRoom,
        suggestedFrequency: .monthly, estimatedMinutes: 15, difficulty: .easy,
        supplies: []
    ),

    // MARK: - Office (3)

    CatalogTask(
        name: "Clear the desk",
        description: "Put away stray items, recycle scraps, and leave the work surface ready to use.",
        suggestedRoom: "Office", suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: []
    ),
    CatalogTask(
        name: "Organize cables and chargers",
        description: "Bundle loose cables and return chargers to a labeled, easy-to-find place.",
        suggestedRoom: "Office", suggestedFrequency: .monthly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Cable ties"]
    ),
    CatalogTask(
        name: "Sort paperwork",
        description: "Recycle outdated papers and file anything that needs to be kept.",
        suggestedRoom: "Office", suggestedFrequency: .monthly, estimatedMinutes: 20, difficulty: .medium,
        supplies: ["File folders"]
    ),

    // MARK: - Garage (3)

    CatalogTask(
        name: "Sweep garage floor",
        description: "Sweep dust and debris from the garage floor, corners, and parking area.",
        suggestedRoom: "Garage", suggestedFrequency: .monthly, estimatedMinutes: 20, difficulty: .medium,
        supplies: ["Broom", "Dustpan"]
    ),
    CatalogTask(
        name: "Organize garage tools",
        description: "Return tools to storage and make frequently used equipment easy to reach.",
        suggestedRoom: "Garage", suggestedFrequency: .monthly, estimatedMinutes: 25, difficulty: .medium,
        supplies: []
    ),
    CatalogTask(
        name: "Check garage door safety",
        description: "Test the auto-reverse feature and check that the door, tracks, and opener look secure.",
        suggestedRoom: "Garage", suggestedFrequency: .quarterly, estimatedMinutes: 10, difficulty: .medium,
        supplies: []
    ),

    // MARK: - Outside area (3)

    CatalogTask(
        name: "Sweep patio or balcony",
        description: "Sweep outdoor floors and clear leaves, dirt, and cobwebs from the edges.",
        suggestedRoom: "Outdoor", suggestedFrequency: .weekly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Broom"]
    ),
    CatalogTask(
        name: "Water plants",
        description: "Check soil and water indoor or outdoor plants as needed.",
        suggestedRoom: "Outdoor", suggestedFrequency: .twiceWeekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Watering can"]
    ),
    CatalogTask(
        name: "Mow or edge the lawn",
        description: "Mow grass or tidy the edges of the yard when your outdoor space needs it.",
        suggestedRoom: "Outdoor", suggestedFrequency: .weekly, estimatedMinutes: 30, difficulty: .hard,
        supplies: ["Lawn mower", "Edger"]
    ),

    // MARK: - Additional home spaces (6)

    CatalogTask(
        name: "Wipe the dining table",
        description: "Clear the table, wipe the surface, and return anything that belongs elsewhere.",
        suggestedRoom: HomeLocation.diningRoom.taskRoom,
        suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["All-purpose cleaner", "Microfiber cloth"]
    ),
    CatalogTask(
        name: "Tidy the basement",
        description: "Return loose items to their places and clear the main walking paths.",
        suggestedRoom: HomeLocation.basement.taskRoom,
        suggestedFrequency: .monthly, estimatedMinutes: 20, difficulty: .medium,
        supplies: []
    ),
    CatalogTask(
        name: "Reset the playroom",
        description: "Gather toys, books, and art supplies and return them to their homes.",
        suggestedRoom: HomeLocation.playroom.taskRoom,
        suggestedFrequency: .weekly, estimatedMinutes: 15, difficulty: .easy,
        supplies: []
    ),
    CatalogTask(
        name: "Tidy the nursery",
        description: "Put away clothes and supplies, clear surfaces, and empty the diaper pail if needed.",
        suggestedRoom: HomeLocation.nursery.taskRoom,
        suggestedFrequency: .weekly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Trash bags"]
    ),
    CatalogTask(
        name: "Refresh the guest room",
        description: "Dust surfaces, straighten the bed, and make the room ready for a visitor.",
        suggestedRoom: HomeLocation.guestRoom.taskRoom,
        suggestedFrequency: .monthly, estimatedMinutes: 20, difficulty: .easy,
        supplies: ["Microfiber cloth"]
    ),
    CatalogTask(
        name: "Organize one storage area",
        description: "Choose one shelf or bin, remove what no longer belongs, and group like items together.",
        suggestedRoom: HomeLocation.storage.taskRoom,
        suggestedFrequency: .monthly, estimatedMinutes: 20, difficulty: .medium,
        supplies: []
    ),

    // MARK: - General (14)

    CatalogTask(
        name: "Take out trash and recycling",
        description: "Empty all bins, replace bags, and bring trash and recycling out.",
        suggestedFrequency: .twiceWeekly, estimatedMinutes: 8, difficulty: .easy,
        supplies: ["Trash bags"]
    ),
    CatalogTask(
        name: "Vacuum the whole apartment",
        description: "Vacuum every room, hallways, and along all baseboards.",
        suggestedFrequency: .weekly, estimatedMinutes: 25, difficulty: .medium,
        supplies: ["Vacuum cleaner"]
    ),
    CatalogTask(
        name: "Mop all hard floors",
        description: "Mop kitchen, bathroom, and any other hard-surface floors.",
        suggestedFrequency: .weekly, estimatedMinutes: 20, difficulty: .medium,
        supplies: ["Mop", "Floor cleaner"]
    ),
    CatalogTask(
        name: "Dust ceiling fans and light fixtures",
        description: "Use an extendable duster to clean fan blades and fixture covers.",
        suggestedFrequency: .monthly, estimatedMinutes: 15, difficulty: .medium,
        supplies: ["Extendable duster"]
    ),
    CatalogTask(
        name: "Wipe light switches and door handles",
        description: "Disinfect every switch plate and door knob in the apartment.",
        suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Disinfecting wipes"]
    ),
    CatalogTask(
        name: "Clean entry area and front door",
        description: "Sweep the entryway, shake out the doormat, wipe the door.",
        suggestedFrequency: .weekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Broom", "All-purpose cleaner"]
    ),
    CatalogTask(
        name: "Clean mirrors throughout",
        description: "Spray and buff every mirror in the apartment.",
        suggestedFrequency: .biweekly, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["Glass cleaner", "Microfiber cloth"]
    ),
    CatalogTask(
        name: "Wipe all door frames and trim",
        description: "Damp-wipe the tops of door frames and any crown molding to remove dust.",
        suggestedFrequency: .monthly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Damp cloth"]
    ),
    CatalogTask(
        name: "Clean air vents and registers",
        description: "Remove vent covers, wash in soapy water, vacuum the duct opening.",
        suggestedFrequency: .quarterly, estimatedMinutes: 20, difficulty: .medium,
        supplies: ["Dish soap", "Vacuum cleaner"]
    ),
    CatalogTask(
        name: "Check and replace smoke detector batteries",
        description: "Press the test button on each detector; swap batteries if needed.",
        suggestedFrequency: .semiannually, estimatedMinutes: 10, difficulty: .easy,
        supplies: ["9V batteries"]
    ),
    CatalogTask(
        name: "Deep clean the whole apartment",
        description: "Full top-to-bottom clean of every room — great before guests or move-out.",
        suggestedFrequency: .monthly, estimatedMinutes: 120, difficulty: .epic,
        supplies: ["All-purpose cleaner", "Vacuum", "Mop", "Microfiber cloths", "Rubber gloves"]
    ),
    CatalogTask(
        name: "Declutter and donate",
        description: "Go through one area, bag up items to donate or toss, and clear the space.",
        suggestedFrequency: .monthly, estimatedMinutes: 30, difficulty: .medium,
        supplies: ["Trash bags", "Donation bag"]
    ),
    CatalogTask(
        name: "Clean inside cabinets and drawers",
        description: "Empty one cabinet or drawer, wipe inside, and reorganize contents.",
        suggestedFrequency: .quarterly, estimatedMinutes: 20, difficulty: .medium,
        supplies: ["All-purpose cleaner", "Shelf liner"]
    ),
    CatalogTask(
        name: "Spot-clean walls and scuff marks",
        description: "Magic-eraser scuffs, wipe fingerprints near switches — protects your deposit.",
        suggestedFrequency: .monthly, estimatedMinutes: 15, difficulty: .easy,
        supplies: ["Magic eraser", "Damp cloth"]
    ),
]
