import XCTest
@testable import ADultingHD

@MainActor
final class CompleteTaskSheetTests: XCTestCase {
    private func makeTask(personal: Bool) -> HouseholdTask {
        var task = HouseholdTask(id: UUID(), name: "Dishes", description: "", room: nil, frequency: .daily,
                                 estimatedMinutes: 10, difficulty: .easy, supplies: [], isActive: true)
        task.isPersonal = personal
        return task
    }

    func testSharedHouseholdChoreShowsHousemateNotesFooter() {
        let shared = Household.newJoined(name: "Home", members: [], zoneName: ZoneName.household,
                                         ownerUserRecordName: "owner")
        XCTAssertTrue(CompleteTaskSheet.notesAreVisibleToHousemates(makeTask(personal: false), in: shared))
    }

    func testPersonalChoreInSharedHouseholdHidesFooter() {
        let shared = Household.newJoined(name: "Home", members: [], zoneName: ZoneName.household,
                                         ownerUserRecordName: "owner")
        XCTAssertFalse(CompleteTaskSheet.notesAreVisibleToHousemates(makeTask(personal: true), in: shared))
    }

    func testUnsharedHouseholdHidesFooter() {
        let local = Household.newLocal(name: "Solo", members: [])
        XCTAssertFalse(CompleteTaskSheet.notesAreVisibleToHousemates(makeTask(personal: false), in: local))
    }
}
