import UIKit
import XCTest
@testable import Ghawazi

final class HomeSceneTests: XCTestCase {
    private let expected = [
        "NizwaFort", "SharqiyaSands", "WadiShab", "JabalAkhdar",
        "SurLighthouse", "DhofarKhareef", "MuscatHarbour"
    ]

    private func isolatedDefaults() throws -> UserDefaults {
        let suite = "HomeSceneTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testFreshProcessesVisitEverySceneOnceThenWrap() async throws {
        let defaults = try isolatedDefaults()
        var names: [String] = []
        for _ in 0...expected.count {
            let scene = HomeScene(defaults: defaults)
            scene.recordAppearance(isVisible: true)
            names.append(scene.name)
            XCTAssertEqual(defaults.string(forKey: HomeScene.defaultsKey), scene.name)
        }
        XCTAssertEqual(names, expected + ["NizwaFort"])
        XCTAssertEqual(Set(names.dropLast()).count, expected.count)
    }

    @MainActor
    func testOnlyFirstVisibleHomePersistsTheChoice() async throws {
        let defaults = try isolatedDefaults()
        HomeScene(defaults: defaults, isPreview: true).recordAppearance(isVisible: true)
        let scene = HomeScene(defaults: defaults)
        scene.recordAppearance(isVisible: false)
        XCTAssertNil(defaults.object(forKey: HomeScene.defaultsKey))

        scene.recordAppearance(isVisible: true)
        XCTAssertEqual(defaults.string(forKey: HomeScene.defaultsKey), "NizwaFort")
        // Removing the key makes a redundant write on reappearance observable.
        defaults.removeObject(forKey: HomeScene.defaultsKey)
        scene.recordAppearance(isVisible: false)
        scene.recordAppearance(isVisible: true)
        XCTAssertEqual(scene.name, "NizwaFort")
        XCTAssertNil(defaults.object(forKey: HomeScene.defaultsKey))
    }

    @MainActor
    func testUnknownSavedNameRestartsAtNizwa() async throws {
        let defaults = try isolatedDefaults()
        defaults.set("RetiredScene", forKey: HomeScene.defaultsKey)
        let scene = HomeScene(defaults: defaults)
        XCTAssertEqual(scene.name, "NizwaFort")
        scene.recordAppearance(isVisible: true)
        XCTAssertEqual(HomeScene(defaults: defaults).name, "SharqiyaSands")
    }

    @MainActor
    func testCatalogContainsDistinctDayAndNightArtwork() async throws {
        for name in expected {
            let day = try XCTUnwrap(UIImage(named: name, in: .main,
                compatibleWith: UITraitCollection(userInterfaceStyle: .light)), name)
            let night = try XCTUnwrap(UIImage(named: name, in: .main,
                compatibleWith: UITraitCollection(userInterfaceStyle: .dark)), name)
            XCTAssertEqual(day.size, night.size, name)
            XCTAssertNotEqual(try XCTUnwrap(day.pngData()), try XCTUnwrap(night.pngData()), name)
        }
    }
}
