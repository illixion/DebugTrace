import Foundation
import Testing
@testable import DebugTrace

/// The store is process-wide, so every test uses its own keys.
@Suite struct TunablesTests {
    @Test func readRegistersAndReturnsTheDefault() {
        #expect(DebugTunables.number("t1.peakNits", 600, range: 100...2000, step: 10) == 600)
        let entry = DebugTunables.entries.first { $0.key == "t1.peakNits" }
        #expect(entry?.label == "Peak nits")
        #expect(entry?.group == "t1")
        #expect(entry?.maximum == 2000)
        #expect(entry?.tuned == false)
    }

    @Test func setClampsAndCoercesThenResetRestores() throws {
        _ = DebugTunables.number("t2.gain", 1.0, range: 0...2)
        #expect(try DebugTunables.set("t2.gain", .string("5")).value == .double(2))
        #expect(DebugTunables.number("t2.gain", 1.0, range: 0...2) == 2)
        _ = DebugTunables.integer("t2.count", 3, range: 1...10)
        #expect(try DebugTunables.set("t2.count", .double(4.6)).value == .int(5))
        _ = DebugTunables.boolean("t2.on", false)
        #expect(try DebugTunables.set("t2.on", .string("on")).value == .bool(true))
        try DebugTunables.reset("t2.gain")
        #expect(DebugTunables.number("t2.gain", 1.0, range: 0...2) == 1)
    }

    @Test func choicesRejectUnknownValues() {
        _ = DebugTunables.choice("t3.mode", "pq", choices: ["pq", "hlg"])
        #expect(throws: DebugError.self) { try DebugTunables.set("t3.mode", .string("sdr")) }
        #expect(throws: DebugError.self) { try DebugTunables.set("t3.missing", .int(1)) }
    }

    @Test func aChangedRangeKeepsTheTunedValueClamped() throws {
        _ = DebugTunables.number("t4.x", 5, range: 0...10)
        try DebugTunables.set("t4.x", .double(9))
        #expect(DebugTunables.number("t4.x", 5, range: 0...8) == 8)
    }

    @MainActor @Test func endpointsListAndTune() async throws {
        _ = DebugTunables.number("t5.peak", 600, range: 100...2000)
        let surface = DebugSurface()
        let list = try await surface.call("_tunables").get().json
        let row = list?.arrayValue?.first { $0["key"] == .string("t5.peak") }
        #expect(row?["default"] == .double(600))
        #expect(row?["tuned"] == .bool(false))
        let tuned = try await surface.call("_tune", arguments: ["key": .string("t5.peak"), "value": .int(900)]).get().json
        #expect(tuned?.arrayValue?.first?["value"] == .double(900))
        #expect(tuned?.arrayValue?.first?["tuned"] == .bool(true))
        _ = try await surface.call("_tune", arguments: ["reset": .bool(true), "key": .string("t5.peak")]).get()
        #expect(DebugTunables.number("t5.peak", 600, range: 100...2000) == 600)
    }

    @Test func labelsFromKeys() {
        #expect(DebugTunables.Store.label(for: "hdr.peakNits") == "Peak nits")
        #expect(DebugTunables.Store.label(for: "tone_map_strength") == "Tone map strength")
        #expect(DebugTunables.Store.label(for: "a.useHDR") == "Use HDR")
    }
}
