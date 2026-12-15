import Foundation
import XCTest

final class MenuSemanalUITests: XCTestCase {
    func testSwipesChangeWeekWithoutStealingVerticalScroll() {
        let app = XCUIApplication()
        app.launch()
        let week = app.staticTexts["menu-week"]
        XCTAssertTrue(week.waitForExistence(timeout: 10))
        let initial = week.label
        let scroll = app.scrollViews.firstMatch
        let left = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.45))
        let right = scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.78, dy: 0.45))
        right.press(forDuration: 0.08, thenDragTo: left)
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", initial), object: week)
        wait(for: [changed], timeout: 5)
        let next = week.label
        XCTAssertNotEqual(next, initial)
        // Verify left means next, against the established previous button.
        let previous = app.buttons["Semana anterior"]
        let following = app.buttons["Semana siguiente"]
        waitUntilEnabled(previous)
        previous.tap()
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", initial), object: week)], timeout: 5)
        waitUntilEnabled(following)
        following.tap()
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", next), object: week)], timeout: 5)
        waitUntilEnabled(previous)
        left.press(forDuration: 0.08, thenDragTo: right)
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "label == %@", initial), object: week)], timeout: 5)
        waitUntilEnabled(previous)
        for _ in 0..<4 { scroll.swipeUp() }
        XCTAssertTrue(app.buttons["menu-slot-6-cena"].isHittable)
        for _ in 0..<4 { scroll.swipeDown() }
        XCTAssertEqual(week.label, initial)
    }

    private func waitUntilEnabled(_ element: XCUIElement) {
        wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == true AND enabled == true AND hittable == true"), object: element)], timeout: 5)
    }

    func testCancelAndCreateDishFromSelectedSlot() {
        let app = XCUIApplication()
        app.launch()
        let slot = app.buttons["menu-slot-0-comida"]
        XCTAssertTrue(slot.waitForExistence(timeout: 10))
        let initial = slot.label
        slot.tap()
        let create = app.buttons["crear-plato-desde-selector"]
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        let field = app.textFields["Nombre del plato"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        app.buttons["Cancelar"].tap()
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        app.buttons["Cerrar"].tap()
        XCTAssertTrue(slot.waitForExistence(timeout: 5))
        XCTAssertEqual(slot.label, initial)

        slot.tap()
        XCTAssertTrue(create.waitForExistence(timeout: 5))
        create.tap()
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        let dish = "Plato de prueba \(Int(Date().timeIntervalSince1970))"
        field.typeText(dish)
        app.buttons["Guardar"].tap()
        XCTAssertTrue(slot.waitForExistence(timeout: 8))
        XCTAssertTrue(slot.label.contains(dish) || slot.staticTexts[dish].exists)
        app.tabBars.buttons["Platos"].tap()
        let search = app.textFields["Buscar plato"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText(dish)
        XCTAssertTrue(app.staticTexts[dish].waitForExistence(timeout: 5))
    }
}
