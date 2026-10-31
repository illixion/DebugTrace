/// Opt-in storage for explicit state generations behind a stable patch boundary.
///
/// The owner must route all payload access through synchronous main-actor code.
/// Transformations and validation must use independent value snapshots, without
/// I/O, callbacks or shared mutable references. This class cannot undo their side
/// effects, discover escaped state, or combine state publication with code patching.
@MainActor
public final class DebugPatchStateSlot {
    private struct State {
        let generation: String
        let type: ObjectIdentifier
        let value: Any
        let revision: UInt64
    }

    private var state: State
    private var types: [String: ObjectIdentifier]
    private var busy = false

    public var generation: String { state.generation }
    /// Increments once per successful update or migration; failures leave it intact.
    public var revision: UInt64 { state.revision }

    public init<Value>(generation: String, value: Value) throws {
        guard !generation.isEmpty else { throw Self.invalidGeneration() }
        state = State(generation: generation, type: ObjectIdentifier(Value.self), value: value, revision: 0)
        types = [generation: ObjectIdentifier(Value.self)]
    }

    /// Requires both the generation name and the exact declared Swift payload type.
    public func read<Value>(generation: String, as type: Value.Type) throws -> Value {
        guard !busy else { throw Self.reentrantAccess() }
        guard state.generation == generation else {
            throw DebugError(.failedPrecondition, "state generation does not match", hint: "read or explicitly migrate the slot's current generation; do not reset unknown state")
        }
        guard state.type == ObjectIdentifier(type), let value = state.value as? Value else {
            throw DebugError(.failedPrecondition, "state payload type does not match its generation", hint: "use the original payload type for this generation, or migrate to a newly named generation")
        }
        return value
    }

    /// Publishes a candidate only after transformation and validation succeed.
    @discardableResult
    public func update<Value>(generation: String, as type: Value.Type,
                              transform: (Value) throws -> Value,
                              validate: (Value) throws -> Void = { _ in }) throws -> Value {
        try migrateValue(from: generation, as: type, to: generation, transform: transform, validate: validate)
    }

    /// Converts one known generation to a differently named generation.
    /// Throwing from either closure preserves the prior value, generation and revision.
    @discardableResult
    public func migrate<Previous, Next>(from generation: String, as type: Previous.Type,
                                       to nextGeneration: String,
                                       transform: (Previous) throws -> Next,
                                       validate: (Next) throws -> Void = { _ in }) throws -> Next {
        guard generation != nextGeneration else {
            throw DebugError(.invalidArgument, "a migration requires a new generation name", hint: "use update for the same payload type, or give the new payload a distinct generation name")
        }
        return try migrateValue(from: generation, as: type, to: nextGeneration, transform: transform, validate: validate)
    }

    private func migrateValue<Previous, Next>(from generation: String, as type: Previous.Type,
                                              to nextGeneration: String,
                                              transform: (Previous) throws -> Next,
                                              validate: (Next) throws -> Void) throws -> Next {
        guard !nextGeneration.isEmpty else { throw Self.invalidGeneration() }
        let previous = try read(generation: generation, as: type)
        if let known = types[nextGeneration], known != ObjectIdentifier(Next.self) {
            throw DebugError(.failedPrecondition, "state generation name was already used for a different payload type", hint: "use a new generation name; reverse migrations must use the original Swift type")
        }
        guard state.revision < UInt64.max else {
            throw DebugError(.failedPrecondition, "state revision is exhausted", hint: "relaunch the development app before updating this slot")
        }
        busy = true
        defer { busy = false }
        let candidate = try transform(previous)
        try validate(candidate)
        types[nextGeneration] = ObjectIdentifier(Next.self)
        state = State(generation: nextGeneration, type: ObjectIdentifier(Next.self),
                      value: candidate, revision: state.revision + 1)
        return candidate
    }

    private static func invalidGeneration() -> DebugError {
        DebugError(.invalidArgument, "state generation name is empty", hint: "give each payload generation a nonempty, stable name")
    }

    private static func reentrantAccess() -> DebugError {
        DebugError(.failedPrecondition, "state slot access reentered a pending operation", hint: "prepare and validate a candidate without accessing this slot or invoking callbacks")
    }
}
