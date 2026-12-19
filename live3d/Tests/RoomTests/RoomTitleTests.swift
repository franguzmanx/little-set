import XCTest
import LittleSetAccount
@testable import LiveSplat

final class RoomTitleTests: XCTestCase {
    func testVisualFeaturesDetermineTitleAndPromptLanguage() {
        let prompt = "Quiero que salga ese fondo que está detrás pero estoy en una casa que tiene un ventanal alto de madera, bien rústico, estilo como colonial pero de lujo"
        XCTAssertEqual(RoomTitle.suggest(prompt: prompt, language: .en), "Ventanal colonial")
        XCTAssertEqual(RoomTitle.suggest(prompt: "Could you make it look like a modern kitchen with a wide island?", language: .es), "Modern Kitchen")
        XCTAssertEqual(RoomTitle.suggest(prompt: "Quiero una oficina moderna", language: .en), "Oficina moderna")
        XCTAssertEqual(RoomTitle.suggest(prompt: "a cedar study", language: .es), "Cedar Study")
    }

    func testExcludedFeaturesAreNotNamed() {
        XCTAssertEqual(RoomTitle.suggest(prompt: "oficina sin ventanas con una biblioteca", language: .en), "Oficina con biblioteca")
        XCTAssertEqual(RoomTitle.suggest(prompt: "una puerta no una ventana", language: .en), "Puerta")
        XCTAssertEqual(RoomTitle.suggest(prompt: "a home office without windows", language: .es), "Office")
    }

    func testNamesForThemedRoomsAndGardens() {
        XCTAssertEqual(RoomTitle.suggest(prompt: "Crea una habitación espacial", language: .en), "Habitación espacial")
        XCTAssertEqual(RoomTitle.suggest(prompt: "Quiero un jardín japonés con bambú", language: .en), "Jardín japonés")
    }

    func testUnspecifiedFeaturesHaveALocalizedFallback() {
        XCTAssertEqual(RoomTitle.suggest(prompt: "Quiero que sea tal como está", language: .en), "Mi cuarto")
        XCTAssertEqual(RoomTitle.suggest(prompt: "", variant: "study", language: .en), "Call Study")
        XCTAssertEqual(RoomTitle.suggest(prompt: "", language: .es), "Mi cuarto")
    }
}
