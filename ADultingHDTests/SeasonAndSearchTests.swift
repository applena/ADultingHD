import XCTest
@testable import ADultingHD

final class SeasonAndSearchTests: XCTestCase {
    private let utc = TestFixtures.utc

    private func month(_ m: Int) -> Date {
        utc.date(from: DateComponents(year: 2026, month: m, day: 15))!
    }

    func testNorthernSeasons() {
        XCTAssertEqual(Season(on: month(1), hemisphere: .northern, calendar: utc), .winter)
        XCTAssertEqual(Season(on: month(7), hemisphere: .northern, calendar: utc), .summer)
    }

    func testSouthernHemisphereGetsWinterInJuneThroughAugust() {
        for m in 6...8 {
            XCTAssertEqual(Season(on: month(m), hemisphere: .southern, calendar: utc), .winter, "month \(m)")
        }
        XCTAssertEqual(Season(on: month(12), hemisphere: .southern, calendar: utc), .summer)
        XCTAssertEqual(Season(on: month(4), hemisphere: .southern, calendar: utc), .fall)
        XCTAssertEqual(Season(on: month(10), hemisphere: .southern, calendar: utc), .spring)
    }

    func testHemisphereFromRegion() {
        XCTAssertEqual(Hemisphere(region: "AU"), .southern)
        XCTAssertEqual(Hemisphere(region: "nz"), .southern)
        XCTAssertEqual(Hemisphere(region: "US"), .northern)
        XCTAssertEqual(Hemisphere(region: nil), .northern)
    }

    /// A Turkish locale lowercases "I" to "ı"; search must not.
    func testSearchIgnoresTheDeviceLocale() {
        XCTAssertTrue("Wash dishes".matchesSearch("DISH"))
        XCTAssertTrue("Wipe kitchen counters".matchesSearch("KITCHEN"))
        XCTAssertTrue("Crème brûlée pan".matchesSearch("creme"))
        XCTAssertFalse("Vacuum".matchesSearch("dish"))
        XCTAssertTrue("Anything".matchesSearch("  "))
        XCTAssertEqual("  Wash DISHES ".nameKey, "wash dishes")
    }

    func testSuggestionsCoverEverySeason() {
        XCTAssertEqual(Set(seasonalSuggestions.map(\.season)), [.spring, .summer, .fall, .winter])
    }

    func testSuggestionBecomesAYearlyTask() {
        let suggestion = seasonalSuggestions[0]
        let task = suggestion.toTask()
        XCTAssertEqual(task.name, suggestion.name)
        XCTAssertEqual(task.description, suggestion.description)
        XCTAssertEqual(task.room, suggestion.suggestedRoom)
        XCTAssertEqual(task.difficulty, suggestion.difficulty)
        XCTAssertTrue(task.isActive)
        XCTAssertEqual(task.frequency, .yearly)
    }
}
