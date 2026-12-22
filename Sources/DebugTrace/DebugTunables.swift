import Foundation
#if canImport(Observation)
import Observation
#endif

/// Values a person tunes by feel while the app runs: a peak brightness, a spring's stiffness,
/// a threshold. Code reads one where it would have used a literal,
///
/// ```swift
/// let peak = DebugTunables.number("hdr.peakNits", 600, range: 100...2000, step: 10)
/// ```
///
/// and gets the default until someone moves it. The first read registers it; the `_tunables`
/// query lists every registered value with its range and `_tune` changes one, so the Apparition Store's
/// Debug › Panels page and an agent (`call _tune`) can drive it with no endpoint written for
/// it. Reads are a lock and a dictionary lookup, cheap enough for a render loop.
///
/// A tunable added by a live patch (`inject`) registers on the patched code's first read, so
/// a value can become tunable without a rebuild. Values live for the run only: when one feels
/// right, write it back into the source as the new default (the Panels page's "Copy values").
///
/// Keys are dotted names (`hdr.peakNits`); the part before the first dot groups them on the
/// page. Change a range or default in code and the next read updates the registration; a
/// tuned value is clamped into the new range.
public enum DebugTunables {
    public enum Kind: String, Sendable, Codable {
        case number, integer, boolean, choice
    }

    /// One registered tunable, as `_tunables` reports it.
    public struct Entry: Sendable, Codable, Equatable {
        public let key: String
        public let kind: Kind
        public let label: String
        public let group: String
        public var value: JSONValue
        public let defaultValue: JSONValue
        public let minimum: Double?
        public let maximum: Double?
        public let step: Double?
        public let choices: [String]?
        /// Whether the value differs from the default.
        public var tuned: Bool { value != defaultValue }

        enum CodingKeys: String, CodingKey {
            case key, kind, label, group, value, defaultValue = "default", minimum, maximum, step, choices
        }
    }

    // MARK: Reading

    public static func number(_ key: String, _ defaultValue: Double, range: ClosedRange<Double>,
                              step: Double? = nil, label: String? = nil) -> Double {
        store.read(key, kind: .number, default: .double(defaultValue), label: label,
                   minimum: range.lowerBound, maximum: range.upperBound, step: step, choices: nil)
            .doubleValue ?? defaultValue
    }

    /// `Float` for Metal-side values; literals pick the `Double` version.
    @_disfavoredOverload
    public static func number(_ key: String, _ defaultValue: Float, range: ClosedRange<Float>,
                              step: Float? = nil, label: String? = nil) -> Float {
        Float(number(key, Double(defaultValue), range: Double(range.lowerBound)...Double(range.upperBound),
                     step: step.map(Double.init), label: label))
    }

    public static func integer(_ key: String, _ defaultValue: Int, range: ClosedRange<Int>,
                               label: String? = nil) -> Int {
        store.read(key, kind: .integer, default: .int(defaultValue), label: label,
                   minimum: Double(range.lowerBound), maximum: Double(range.upperBound), step: 1, choices: nil)
            .intValue ?? defaultValue
    }

    public static func boolean(_ key: String, _ defaultValue: Bool, label: String? = nil) -> Bool {
        store.read(key, kind: .boolean, default: .bool(defaultValue), label: label,
                   minimum: nil, maximum: nil, step: nil, choices: nil).boolValue ?? defaultValue
    }

    public static func choice(_ key: String, _ defaultValue: String, choices: [String],
                              label: String? = nil) -> String {
        store.read(key, kind: .choice, default: .string(defaultValue), label: label,
                   minimum: nil, maximum: nil, step: nil, choices: choices).stringValue ?? defaultValue
    }

    /// A choice backed by a `String` raw-value enum.
    public static func choice<E: CaseIterable & RawRepresentable>(_ key: String, _ defaultValue: E,
                                                                  label: String? = nil) -> E where E.RawValue == String {
        E(rawValue: choice(key, defaultValue.rawValue, choices: E.allCases.map(\.rawValue), label: label)) ?? defaultValue
    }

    // MARK: Changing

    /// Every registered tunable, sorted by key.
    public static var entries: [Entry] { store.snapshot() }

    /// Sets a tunable, coercing `value` to its kind and clamping it into range. Returns the entry
    /// as it is now.
    @discardableResult
    public static func set(_ key: String, _ value: JSONValue) throws(DebugError) -> Entry {
        try store.set(key, value)
    }

    /// Puts one tunable (or, with nil, every one) back to its default.
    @discardableResult
    public static func reset(_ key: String? = nil) throws(DebugError) -> [Entry] {
        try store.reset(key)
    }

    /// Runs `action` on the main actor after any tunable changes through `set`/`reset`, with
    /// the key that changed. For code that caches a derived value (a rebuilt LUT, a material)
    /// instead of reading every frame.
    public static func onChange(_ action: @escaping @MainActor @Sendable (String) -> Void) {
        store.addObserver(action)
    }

    /// Bumped on the main actor whenever a tunable changes. Read it in a SwiftUI `body` (or
    /// anything tracked by Observation) so the view re-renders when someone tunes.
    /// Below iOS 17 it still counts, but a view reading it is not re-rendered.
    @MainActor public static var revision: Int {
        if #available(iOS 17, tvOS 17, macOS 14, visionOS 1, watchOS 10, *) {
            return DebugTunablesRevision.shared.value
        }
        return revisionWithoutObservation
    }

    @MainActor static var revisionWithoutObservation = 0

    @MainActor static func bumpRevision() {
        if #available(iOS 17, tvOS 17, macOS 14, visionOS 1, watchOS 10, *) {
            DebugTunablesRevision.shared.value &+= 1
        } else {
            revisionWithoutObservation &+= 1
        }
    }

    static let store = Store()

    final class Store: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: Entry] = [:]
        private var observers: [@MainActor @Sendable (String) -> Void] = []

        func read(_ key: String, kind: Kind, default defaultValue: JSONValue, label: String?,
                  minimum: Double?, maximum: Double?, step: Double?, choices: [String]?) -> JSONValue {
            lock.lock(); defer { lock.unlock() }
            if let existing = items[key], existing.kind == kind, existing.defaultValue == defaultValue,
               existing.minimum == minimum, existing.maximum == maximum, existing.step == step,
               existing.choices == choices, label == nil || existing.label == label {
                return existing.value
            }
            let group = key.split(separator: ".", maxSplits: 1).count > 1 ? String(key.split(separator: ".")[0]) : ""
            var entry = Entry(key: key, kind: kind, label: label ?? Self.label(for: key), group: group,
                              value: defaultValue, defaultValue: defaultValue, minimum: minimum,
                              maximum: maximum, step: step, choices: choices)
            // Re-registered with a new shape (a patch changed the range): keep what was tuned
            // if it still fits.
            if let existing = items[key], existing.tuned,
               let kept = try? Self.coerce(existing.value, into: entry) {
                entry.value = kept
            }
            items[key] = entry
            return entry.value
        }

        func snapshot() -> [Entry] {
            lock.lock(); defer { lock.unlock() }
            return items.values.sorted { $0.key < $1.key }
        }

        func set(_ key: String, _ value: JSONValue) throws(DebugError) -> Entry {
            lock.lock()
            guard var entry = items[key] else {
                let keys = Array(items.keys)
                lock.unlock()
                throw DebugError(.notFound, "no tunable '\(key)'",
                                 hint: DebugSuggest.closest(to: key, in: keys).map { "did you mean '\($0)'?" }
                                    ?? "a tunable exists once the code reading it has run; `_tunables` lists them")
            }
            do {
                entry.value = try Self.coerce(value, into: entry)
            } catch {
                lock.unlock()
                throw error
            }
            items[key] = entry
            lock.unlock()
            notify([key])
            return entry
        }

        func reset(_ key: String?) throws(DebugError) -> [Entry] {
            lock.lock()
            var changed: [Entry] = []
            if let key {
                guard var entry = items[key] else {
                    lock.unlock()
                    throw DebugError(.notFound, "no tunable '\(key)'", hint: "`_tunables` lists them")
                }
                entry.value = entry.defaultValue
                items[key] = entry
                changed = [entry]
            } else {
                for (key, var entry) in items where entry.tuned {
                    entry.value = entry.defaultValue
                    items[key] = entry
                    changed.append(entry)
                }
            }
            lock.unlock()
            notify(changed.map(\.key))
            return changed.sorted { $0.key < $1.key }
        }

        func addObserver(_ action: @escaping @MainActor @Sendable (String) -> Void) {
            lock.lock(); observers.append(action); lock.unlock()
        }

        private func notify(_ keys: [String]) {
            guard !keys.isEmpty else { return }
            lock.lock(); let observers = self.observers; lock.unlock()
            Task { @MainActor in
                DebugTunables.bumpRevision()
                for key in keys { for observer in observers { observer(key) } }
            }
        }

        /// `hdr.peakNits` → `Peak nits`.
        static func label(for key: String) -> String {
            let last = key.split(separator: ".").last.map(String.init) ?? key
            var words: [String] = []
            var current = ""
            for character in last {
                if character == "_" || character == "-" {
                    if !current.isEmpty { words.append(current); current = "" }
                } else if character.isUppercase, !current.isEmpty, !(current.last?.isUppercase ?? false) {
                    words.append(current); current = String(character)
                } else {
                    current.append(character)
                }
            }
            if !current.isEmpty { words.append(current) }
            let text = words.map { $0.allSatisfy(\.isUppercase) ? $0 : $0.lowercased() }.joined(separator: " ")
            return text.prefix(1).uppercased() + text.dropFirst()
        }

        static func coerce(_ raw: JSONValue, into entry: Entry) throws(DebugError) -> JSONValue {
            func bad() -> DebugError {
                DebugError(.invalidArgument, "'\(entry.key)' is a \(entry.kind.rawValue); got \(raw.serializedString())")
            }
            func clamp(_ number: Double) -> Double {
                var number = number
                if let minimum = entry.minimum { number = max(minimum, number) }
                if let maximum = entry.maximum { number = min(maximum, number) }
                return number
            }
            switch entry.kind {
            case .number:
                let number = raw.doubleValue ?? raw.stringValue.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard let number, number.isFinite else { throw bad() }
                return .double(clamp(number))
            case .integer:
                let number = raw.doubleValue ?? raw.stringValue.flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard let number, number.isFinite else { throw bad() }
                return .int(Int(clamp(number.rounded())))
            case .boolean:
                if let flag = raw.boolValue { return .bool(flag) }
                switch raw.stringValue?.lowercased() {
                case "1", "true", "yes", "on": return .bool(true)
                case "0", "false", "no", "off": return .bool(false)
                default:
                    if let number = raw.intValue, number == 0 || number == 1 { return .bool(number == 1) }
                    throw bad()
                }
            case .choice:
                guard let text = raw.stringValue ?? (raw.intValue.map(String.init)) else { throw bad() }
                guard entry.choices?.contains(text) ?? true else {
                    throw DebugError(.invalidArgument,
                                     "'\(entry.key)' must be one of \((entry.choices ?? []).joined(separator: ", ")); got '\(text)'",
                                     hint: DebugSuggest.closest(to: text, in: entry.choices ?? []).map { "did you mean '\($0)'?" })
                }
                return .string(text)
            }
        }
    }
}

@available(iOS 17, tvOS 17, macOS 14, visionOS 1, watchOS 10, *)
@MainActor
@Observable
final class DebugTunablesRevision {
    static let shared = DebugTunablesRevision()
    var value = 0
}

extension DebugSurface {
    func registerTunableBuiltins() {
        register(.query(
            "_tunables",
            "Values the app reads through DebugTunables (sliders, toggles and choices a person tunes by feel): key, kind, label, group, current value, default, range, step and choices, sorted by key. `tuned` entries differ from their default. Change one with `_tune`. Only tunables whose code has run are listed. The Apparition Store's Debug › Panels page shows these as controls.",
            trace: .automatic
        ) { _ in
            DebugTunables.entries.map(TunableReply.init)
        })
        register(.command(
            "_tune",
            "Set a tunable (`key`, `value`; numbers are clamped into range) or put values back to their defaults (`reset`: one key, or all with no key). Returns the changed entries. Takes effect on the code's next read, usually the next frame.",
            parameters: [
                .string("key", "the tunable's key, as `_tunables` lists it"),
                .string("value", "new value: a number, true/false, or one of the choices"),
                .boolean("reset", "put `key` (or every tunable, without `key`) back to its default", default: false),
            ]
        ) { arguments in
            if arguments.bool("reset") == true {
                return try DebugTunables.reset(arguments.string("key")).map(TunableReply.init)
            }
            guard let key = arguments.string("key") else {
                throw DebugError.invalidArgument("_tune needs `key` and `value`, or `reset`")
            }
            guard let value = arguments["value"] else {
                throw DebugError.invalidArgument("_tune needs `value` for '\(key)'")
            }
            return [TunableReply(try DebugTunables.set(key, value))]
        })
    }
}

/// `_tunables` row: the entry plus `tuned`, which `Entry`'s Codable leaves out.
private struct TunableReply: Encodable {
    let entry: DebugTunables.Entry
    init(_ entry: DebugTunables.Entry) { self.entry = entry }
    func encode(to encoder: any Encoder) throws {
        try entry.encode(to: encoder)
        var container = encoder.container(keyedBy: Key.self)
        try container.encode(entry.tuned, forKey: .tuned)
    }
    enum Key: String, CodingKey { case tuned }
}
