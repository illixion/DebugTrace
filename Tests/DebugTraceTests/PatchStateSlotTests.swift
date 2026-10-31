import Testing
@testable import DebugTrace

@MainActor
struct PatchStateSlotTests {
    struct V1: Equatable { var total: Int }
    struct V2: Equatable { var total: Int; var history: [Int] }
    enum Rejected: Error { case candidate }

    @Test func generationsRetainStateAndSupportExplicitReverseConversion() throws {
        let slot = try DebugPatchStateSlot(generation: "v1", value: V1(total: 10))
        try slot.update(generation: "v1", as: V1.self) { V1(total: $0.total + 5) }
        let migrated = try slot.migrate(from: "v1", as: V1.self, to: "v2") {
            V2(total: $0.total, history: [5])
        }
        #expect(migrated == V2(total: 15, history: [5]))
        try slot.update(generation: "v2", as: V2.self) {
            var next = $0
            next.total += 2
            next.history.append(2)
            return next
        }
        #expect(slot.revision == 3)
        #expect(throws: DebugError.self) { try slot.read(generation: "v1", as: V1.self) }
        #expect(throws: DebugError.self) { try slot.read(generation: "v2", as: V1.self) }
        #expect(try slot.read(generation: "v2", as: V2.self) == V2(total: 17, history: [5, 2]))
        try slot.migrate(from: "v2", as: V2.self, to: "v1") { V1(total: $0.total) }
        #expect(try slot.read(generation: "v1", as: V1.self) == V1(total: 17))
        #expect(slot.revision == 4)
    }

    @Test func failuresPreservePayloadGenerationRevisionAndCandidateNameAvailability() throws {
        let slot = try DebugPatchStateSlot(generation: "v1", value: V1(total: 10))
        #expect(throws: Rejected.self) {
            try slot.migrate(from: "v1", as: V1.self, to: "v2", transform: { _ -> V2 in
                throw Rejected.candidate
            })
        }
        #expect(throws: Rejected.self) {
            try slot.migrate(from: "v1", as: V1.self, to: "v2", transform: {
                V2(total: $0.total, history: [1])
            }, validate: { _ in throw Rejected.candidate })
        }
        #expect(slot.generation == "v1")
        #expect(slot.revision == 0)
        #expect(try slot.read(generation: "v1", as: V1.self) == V1(total: 10))
        // Rejected candidates have not reserved a generation name.
        try slot.migrate(from: "v1", as: V1.self, to: "v2") { $0.total }
        #expect(try slot.read(generation: "v2", as: Int.self) == 10)
    }

    @Test func rejectedValueMutationDoesNotChangeArrayState() throws {
        let slot = try DebugPatchStateSlot(generation: "v2", value: V2(total: 10, history: [1]))
        #expect(throws: Rejected.self) {
            try slot.update(generation: "v2", as: V2.self, transform: {
                var next = $0
                next.history.append(999)
                return next
            }, validate: { _ in throw Rejected.candidate })
        }
        #expect(try slot.read(generation: "v2", as: V2.self).history == [1])
        #expect(slot.revision == 0)
    }

    @Test func reusedNamesAndReentrantMutationAreRefusedBeforePublication() throws {
        let slot = try DebugPatchStateSlot(generation: "v1", value: V1(total: 10))
        #expect(throws: DebugError.self) {
            try slot.update(generation: "v1", as: V1.self) { value in
                try slot.update(generation: "v1", as: V1.self) { $0 }
                return value
            }
        }
        #expect(slot.revision == 0)
        // The guard clears after failure, so a later migration succeeds.
        try slot.migrate(from: "v1", as: V1.self, to: "v2") { V2(total: $0.total, history: []) }
        #expect(throws: DebugError.self) {
            try slot.migrate(from: "v2", as: V2.self, to: "v1") { $0.total }
        }
        #expect(slot.generation == "v2")
        #expect(slot.revision == 1)
    }

    @Test func invalidNamesAndWrongDeclaredTypesDoNotRunTransformations() throws {
        #expect(throws: DebugError.self) { try DebugPatchStateSlot(generation: "", value: 10) }
        let slot = try DebugPatchStateSlot(generation: "v1", value: 10)
        var called = false
        #expect(throws: DebugError.self) {
            try slot.migrate(from: "v1", as: String.self, to: "v2") { _ in called = true; return 1 }
        }
        #expect(throws: DebugError.self) {
            try slot.migrate(from: "v1", as: Int.self, to: "") { _ in called = true; return 1 }
        }
        #expect(throws: DebugError.self) {
            try slot.migrate(from: "v1", as: Int.self, to: "v1") { _ in called = true; return "changed" }
        }
        #expect(!called)
        #expect(slot.revision == 0)
        // Declared type identity is checked even when a cast could succeed.
        #expect(throws: DebugError.self) { try slot.read(generation: "v1", as: Any.self) }
        let optional = try DebugPatchStateSlot(generation: "optional", value: Optional<Int>.none)
        #expect(try optional.read(generation: "optional", as: Int?.self) == nil)
    }
}
