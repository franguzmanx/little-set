import Foundation
import CoreImage
import Testing
@testable import LiveSplat

struct StateLightingTests {
    @Test func nightPreservesExteriorAndAdaptsOnlyInterior() throws {
        let mix = StateMix()
        mix.fixtures = ["window", "lamp", "sky"].enumerated().map { i, name in
            .init(name: name, at: i, level: 1, mired: 250, baked: nil, sun: false, lit: true)
        }
        func decode(_ level: Double, glass: Double = 0.25) throws -> StateMix.Recipe {
            let states: [String: [String: [String: Double]]] = [
                "day": ["window": ["level": 1]],
                "blue hour": ["window": ["level": 0.04], "sky": ["level": 1]],
                "night": ["lamp": ["level": 1], "sky": ["level": level]]
            ]
            let json: [String: Any] = ["states": states, "seg_map": ["fractions": ["glass": glass]]]
            let recipes = mix.decodeRecipes(json, mean: [1, 0.2, 0.1], col: Array(repeating: [1,1,1], count: 3))
            return try #require(recipes?["night"])
        }
        let legacy = try decode(0.25)
        #expect(mix.recoverNightView)
        #expect(legacy.level == [0, 1, 1])
        let lit = mix.photoInterior(legacy, seen: LightSeen(lux: 300, roomK: 3100, side: 0, sunAlt: -12))
        #expect(lit.level == [0, 1.25, 1])
        #expect(lit.mired[1] > legacy.mired[1])
        #expect(lit.mired[2] == legacy.mired[2])
        let absent = mix.photoInterior(legacy, seen: LightSeen(lux: nil, roomK: nil, side: 0, sunAlt: -12))
        #expect(absent.level == legacy.level)
        #expect(try decode(1).level == legacy.level)
        #expect(!mix.recoverNightView)
        #expect(try decode(0.5).level[2] == 0.5)
        #expect(!mix.recoverNightView)
        #expect(try decode(0.25, glass: 0).level[2] == 0.25)
        #expect(!mix.recoverNightView)
    }

    @Test func nightDetailFilterBuilds() {
        let input = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        let view = RoomRealism.nightView(input, day: CIImage(color: .white), lamp: input,
                                         mask: nil, boost: 1, exposure: 1, daylight: 0, lampLevel: 1)
        #expect(view !== input)
        #expect(view.extent == input.extent)
    }

    // Authored recipe names from Oak Study, Reading Room and Green Den.
    private let oak = ["day", "overcast", "blue hour", "night", "hard sun left", "hard sun right"]
    private let reading = ["day", "overcast", "night"]
    private let den = ["day", "evening"]

    private func bench(lux: Double?, roomK: Double?, side: Double, sunAlt: Double) -> LightSeen {
        let mix = StateMix()
        mix.test["STATE_LUX"] = lux
        mix.test["STATE_K"] = roomK
        mix.test["STATE_SIDE"] = side
        mix.test["STATE_ALT"] = sunAlt
        _ = mix.seen(at: 0, solarAltitude: 0)
        for time in 1...10 { _ = mix.seen(at: Double(time), solarAltitude: 0) }
        return mix.seen(at: 10, solarAltitude: 0)
    }

    @Test func twilightScreenLightStaysDim() {
        for altitude in [-4.0, -1.0, -0.5] {
            let dark = bench(lux: 2, roomK: 6500, side: 0, sunAlt: altitude)
            #expect(StateRule.shares(dark, available: oak) == ["blue hour": 1])
        }
    }

    @Test func missingAmbientReadingsFollowTheClockInEachSet() {
        for (names, twilight, night) in [(oak, "blue hour", "night"), (reading, "night", "night"), (den, "evening", "evening")] {
            for (lux, kelvin): (Double?, Double?) in [(nil, nil), (12000, nil), (nil, 3000)] {
                for (altitude, expected): (Double, [String: Double]) in [
                    (35, ["day": 1]), (0, ["day": 0.5, twilight: 0.5]), (-3, [twilight: 1]), (-15, [night: 1])
                ] {
                    let seen = bench(lux: lux, roomK: kelvin, side: 0.9, sunAlt: altitude)
                    #expect(StateRule.shares(seen, available: names) == expected)
                }
            }
        }
    }

    @Test func measuredDaylightCanOutlastComputedSunset() {
        let bright = bench(lux: 600, roomK: 5500, side: 0, sunAlt: -9)
        #expect(StateRule.shares(bright, available: oak) == ["day": 1])
        var deepNight = bright
        deepNight.sunAlt = -15
        #expect(StateRule.shares(deepNight, available: oak) == ["night": 1])
    }

    @Test func morningAtTheLidSelectsAnAuthoredDayState() {
        let morning = bench(lux: 30, roomK: 5957, side: 0.47, sunAlt: 28)
        for (names, expected) in [(oak, "overcast"), (reading, "overcast"), (den, "day")] {
            #expect(StateRule.shares(morning, available: names) == [expected: 1])
        }
    }

    @Test func liveRoomSwitchKeepsEachRoomsDaytimeRecipe() {
        for (names, expected) in [(reading, "overcast"), (oak, "overcast"), (den, "day")] {
            for (lux, k, side) in [(30.0, 5578.0, 0.0), (31, 5573, 0.36), (31, 5573, 0.31)] {
                #expect(StateRule.shares(bench(lux: lux, roomK: k, side: side, sunAlt: 39),
                                         available: names) == [expected: 1])
            }
        }
    }

    @Test func clearSkyPeriodBoundsEvenExtremeRoomReadings() {
        for (names, dimDay, night) in [(oak, "overcast", "night"), (reading, "overcast", "night"), (den, "day", "evening")] {
            for kelvin in [3000.0, 5957] {
                let low = bench(lux: 5, roomK: kelvin, side: 0, sunAlt: 28)
                #expect(StateRule.shares(low, available: names) == [dimDay: 1])
            }
            let bright = bench(lux: 600, roomK: 6000, side: 0.47, sunAlt: -20)
            #expect(StateRule.shares(bright, available: names) == [night: 1])
        }
    }

    @Test func oneHourOfClockErrorBoundsBothSidesOfTheHorizon() {
        let dim = bench(lux: 2, roomK: 6500, side: 0, sunAlt: 15)
        #expect(StateRule.shares(dim, available: oak) == ["overcast": 1])
        let bright = bench(lux: 600, roomK: 5500, side: 0, sunAlt: -15)
        #expect(StateRule.shares(bright, available: oak) == ["night": 1])
        #expect(StateRule.shares(dim, available: ["evening", "overcast"]) == ["overcast": 1])
    }

    @Test func faceDirectionDoesNotChangeTheExteriorPeriod() {
        for side in [-0.47, -0.20, 0, 0.20, 0.47] {
            let seen = bench(lux: nil, roomK: nil, side: side, sunAlt: 28)
            #expect(StateRule.shares(seen, available: oak) == ["day": 1])
        }
    }

    @Test func selectsTheInstalledLamplightRecipeAfterDark() throws {
        let night = bench(lux: 4, roomK: 3400, side: 0, sunAlt: -15)
        let vote = try #require(StateRule.shares(night, available: oak).first { $0.value == 1 })
        #expect(StateRule.recipe(for: vote.key, available: ["day", "evening"]) == "evening")
        #expect(StateRule.recipe(for: vote.key, available: ["day", "night", "evening"]) == "night")
        #expect(StateRule.recipe(for: "blue hour", available: ["day", "night"]) == "night")
        #expect(StateRule.recipe(for: "overcast", available: ["day", "evening"]) == "day")
        #expect(StateRule.recipe(for: vote.key, available: ["day"]) == "day")
    }

    @Test func bakedAndWhitePlatesGiveTheSameSeatReading() throws {
        let mix = StateMix()
        let sourceK = 3500.0
        let source = PersonLight.gain(mired: 1e6 / sourceK)
        let reflectance: [CGFloat] = [0.37, 0.41, 0.35]
        func reading(baked: Double?, color: [CGFloat], level: CGFloat, targetK: Double) -> (Double, Double?) {
            mix.fixtures = [.init(name: "softbox", at: 0, level: level, mired: 1e6 / sourceK,
                                  baked: baked, sun: false, lit: true)]
            let y = 0.2126 * color[0] + 0.7152 * color[1] + 0.0722 * color[2]
            let recipe = StateMix.Recipe(level: [level], mired: [1e6 / targetK], cam: 1e6 / 5200)
            return mix.seatLight(recipe, mean: [y], col: [color.map { $0 / y }])
        }
        let bakedColor = zip(reflectance, source).map { $0 * $1 }
        for target in [sourceK, 4500, 6504] {
            let baked = reading(baked: sourceK, color: bakedColor, level: 0.8, targetK: target)
            let white = reading(baked: nil, color: reflectance, level: 0.8, targetK: target)
            let bakedK = try #require(baked.1)
            let whiteK = try #require(white.1)
            #expect(abs(baked.0 - white.0) < 1e-9)
            #expect(abs(bakedK - whiteK) < 1e-6)
        }
        let dark = reading(baked: sourceK, color: bakedColor, level: 0, targetK: sourceK)
        #expect(dark.0 == 0)
        #expect(dark.1 == nil)
    }
}
