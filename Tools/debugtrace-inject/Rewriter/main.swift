// debugtrace-rewrite: turns "this file before, this file after" into a Swift patch
// of @_dynamicReplacement extensions, for `debugtrace-inject`.
//
//   debugtrace-rewrite --old OLD.swift --new NEW.swift --module M --source-file NAME.swift --out PATCH.swift
//                      [--config BUILD.json] [--built BUILT.swift]
//
// Earlier patches are part of the running app: each one's module is imported
// (--earlier, from debugtrace-inject's ledger), so what a patch added is called,
// replaced and read like the app's own code, never copied. A method or computed
// property a patch added is replaced like any other (patch modules are built
// replaceable too); a static a patch added is declared `dynamic`, so a later
// patch can turn it into a computed property, and keeps one storage. --built
// (the file as the app was built) says which declarations only patches have.
// A file whose earlier patches predate that ledger (`known` false) falls back to
// restating its whole accumulated patch, as before.
//
// Prints a JSON report on stdout. Functions and computed properties whose body
// changed are replaced; new methods and types are copied over as they are;
// everything a patch cannot do (a stored property, an initializer, a changed
// type header) is listed under `unpatchable`, and the caller then tells the
// agent to rebuild instead. With --config (the app's build configuration,
// BuildConfig.swift) each `#if` is first reduced to the branch the app was
// compiled with; without it, or when a condition can't be evaluated, a changed
// `#if` is unpatchable.
//
// Built against the SwiftSyntax that ships inside the Xcode toolchain
// (usr/lib/swift/host), so there is no package to fetch.

import Foundation
import SwiftParser
import SwiftSyntax

struct Report: Encodable {
    var entries: [[String: String]] = []
    var implementationGroups: [String] = []
    var recompiled: [String] = []
    var patched: [String] = []
    var added: [String] = []
    var unpatchable: [Problem] = []
    var unchanged = 0
    var removed: [String] = []
    var hasPatch = false
    /// This patch restates everything earlier patches did to the file: only for a file whose
    /// earlier patches can't be imported (made before the ledger existed).
    var cumulative = false
    /// What this patch declares that later patches will find in its module: `C:` callables,
    /// `S:` statics (dynamic storage), `L:` lets carried as computed properties, `T:` types.
    var defines: [String] = []
    /// Replacements whose result is opaque (`some View`): the caller compiles this patch and --check-out
    /// (the same patch with the old bodies) and refuses the patch if one's underlying type differs.
    var opaqueChecks: [OpaqueCheck] = []

    struct OpaqueCheck: Encodable {
        let decl: String
        /// The replacement's name in both files.
        let name: String
    }
    /// Edits that were accepted but change nothing the app will do, or not what the agent likely meant.
    var warnings: [String] = []

    struct Problem: Encodable {
        let decl: String
        let reason: String
    }
}

// MARK: - Declaration index

/// One function-like or computed member, found by walking a file.
struct Callable {
    enum Kind { case function, computedProperty }
    let kind: Kind
    /// "Outer.Inner" or an extension's `Type where …`, "" at top level.
    let path: String
    /// What `@_dynamicReplacement(for:)` names: `update(dt:)`, `size`.
    let selector: String
    /// Selector plus the full signature, so an overload or a changed
    /// signature is a different declaration, not an edit.
    let key: String
    let bodyTokens: String
    /// Attributes and modifiers other than access control (`@MainActor`, `nonisolated`, `final`, `override`):
    /// a patch replaces a body and cannot change how the function is declared.
    let decorations: String
    let node: Syntax
    /// The enclosing extension's attributes and isolation (`@MainActor`, `nonisolated`), restated on the extension
    /// a patch wraps this in: a member of `nonisolated extension SomeActor` is not isolated to the actor, and the
    /// replacement must not be either, or its type doesn't match the original's.
    var container = ""
}

/// Modifiers a replacement keeps because they are part of the replaced declaration's type or how its body
/// sees `self`: staticness, mutation, ownership, and isolation. `nonisolated` matters most: dropped, a
/// replacement of an actor's `nonisolated func` is isolated to the actor (`(isolated A) -> …`) and the compiler
/// can't find what it replaces; dropped on a computed property it compiles, but the body may then read the
/// actor's state from outside the actor. Kept with its argument (`nonisolated(nonsending)`).
let replacementModifiers: Set<String> = ["static", "class", "mutating", "nonmutating", "nonisolated", "consuming", "borrowing", "__consuming"]

func kept(_ modifiers: DeclModifierListSyntax, _ names: Set<String> = replacementModifiers) -> String {
    modifiers.filter { names.contains($0.name.text) }.map(\.trimmedDescription).joined(separator: " ")
}

/// What an extension says about its members' isolation and availability, as it should open the patch's extension.
///
/// A member written in a type's own body is patched through an extension that has no attributes of its own, so it
/// restates the type's `@available` (and its enclosing types'): an extension of a type that is only available on
/// the newest OS doesn't compile without it. `outer` is what the enclosing declaration already restates.
func containerDecoration(of decl: Syntax, inheriting outer: String = "") -> String {
    if let extension_ = decl.as(ExtensionDeclSyntax.self) {
        let attributes = extension_.attributes.trimmedDescription
        let isolation = kept(extension_.modifiers, ["nonisolated"])
        return [attributes, isolation].filter { !$0.isEmpty }.joined(separator: " ")
    }
    if let group = decl.asProtocol(DeclGroupSyntax.self) {
        let availability = group.attributes.compactMap { $0.as(AttributeSyntax.self) }
            .filter { $0.attributeName.trimmedDescription == "available" }
            .map(\.trimmedDescription)
        return ([outer] + availability).filter { !$0.isEmpty }.joined(separator: " ")
    }
    return outer
}

func decorations(_ attributes: AttributeListSyntax, _ modifiers: DeclModifierListSyntax) -> String {
    let access: Set<String> = ["private", "fileprivate", "internal", "public", "open", "package"]
    let kept = modifiers.filter { !access.contains($0.name.text) }
    return tokens(attributes) + " | " + kept.map { $0.name.text }.joined(separator: " ")
}

/// Everything in a file that a patch cannot replace, keyed so that a change
/// to it can be seen.
struct Shape {
    var parts: [String: String] = [:]
}

func tokens(_ node: some SyntaxProtocol) -> String {
    node.tokens(viewMode: .sourceAccurate).map(\.text).joined(separator: " ")
}

struct Index {
    var callables: [String: Callable] = [:]
    var order: [String] = []
    /// path-qualified declaration -> token text of everything about it that a patch can't change
    var shapes: [String: String] = [:]
    /// top-level and member declarations that are new in a patch as they stand
    var types: [String: Syntax] = [:]
    /// type id -> the path it is declared under ("" at top level)
    var parents: [String: String] = [:]
    /// shape id of a stored property -> what a patch can carry in its place, if anything
    var carryable: [String: Carry] = [:]
    /// shape id of a stored property -> (path, name, static), to match it with a computed property of that name
    var stored: [String: (path: String, name: String, isStatic: Bool)] = [:]
    /// path -> stored properties and enum cases in declaration order (their order changes layout, which a patch never does)
    var memberOrder: [String: [String]] = [:]
    var opaque: [String: String] = [:]
}

/// A new stored property that a patch can still provide to the code it replaces.
struct Carry {
    let path: String
    let label: String
    /// The declaration as the patch's extension should hold it.
    let text: String
    /// "S": a static, held as `dynamic` storage so a later patch can replace its accessors;
    /// "L": a `let`, carried as a computed property.
    let kind: String
    let name: String
    /// `: Type` and the value, for a `let` carried as a computed property.
    var type = ""
    var value = ""
}

/// A stored property a patch can supply although the type's layout is fixed: a `static`
/// (extensions may hold those) or a `let` with a type and a value, which patched code
/// can read as a computed property that returns the value. Only patched code sees it.
func carry(_ variable: VariableDeclSyntax, path: String) -> Carry? {
    guard variable.bindings.count == 1, let binding = variable.bindings.first,
          let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
          let value = binding.initializer?.value, binding.accessorBlock == nil,
          variable.attributes.isEmpty else { return nil }
    let label = (path.isEmpty ? "" : path + ".") + name
    if variable.modifiers.contains(where: { $0.name.text == "static" }) {
        // `dynamic`: implicit dynamic leaves stored properties direct, and a later patch may make this one
        // computed (its accessors are then replaced, and every patch keeps using this one storage).
        var declaration = variable
        if !declaration.modifiers.contains(where: { $0.name.text == "dynamic" }) {
            declaration.modifiers.append(DeclModifierSyntax(name: .keyword(.dynamic), trailingTrivia: .space))
        }
        return Carry(path: path, label: label, text: declaration.description, kind: "S", name: name)
    }
    guard variable.bindingSpecifier.text == "let", let type = binding.typeAnnotation,
          !variable.modifiers.contains(where: { ["lazy", "class", "weak", "unowned"].contains($0.name.text) })
    else { return nil }
    let typeText = type.description.trimmingCharacters(in: .whitespacesAndNewlines)
    let valueText = value.description.trimmingCharacters(in: .whitespacesAndNewlines)
    return Carry(path: path, label: label + " (as a computed property)",
                 text: "var \(name)\(typeText) { \(valueText) }", kind: "L", name: name, type: typeText, value: valueText)
}

func selector(for function: FunctionDeclSyntax) -> String? {
    let name = function.name.text
    // Operators can't be named in @_dynamicReplacement(for:) from an extension reliably.
    guard let first = name.unicodeScalars.first, CharacterSet.letters.contains(first) || first == "_" else { return nil }
    let labels = function.signature.parameterClause.parameters.map { ($0.firstName.text) + ":" }
    return "\(name)(\(labels.joined()))"
}

func normalizedSignature(_ function: FunctionDeclSyntax) -> String {
    let modifiers = function.modifiers.map { $0.name.text }.filter { ["static", "class", "mutating", "nonmutating"].contains($0) }
    return modifiers.joined(separator: " ") + " " + tokens(function.genericParameterClause ?? GenericParameterClauseSyntax(parameters: [])) + tokens(function.signature)
        + (function.genericWhereClause.map(tokens) ?? "")
}

func isStatic(_ modifiers: DeclModifierListSyntax) -> Bool {
    modifiers.contains { $0.name.text == "static" || $0.name.text == "class" }
}

/// The app's build configuration (--config), and the first `#if` it couldn't settle.
let buildConfiguration: ArgumentsBuildConfiguration? = argument("--config").flatMap(loadBuildConfiguration)
var ifConfigProblem: String?

/// The source as the app was compiled: inactive `#if` branches removed when the
/// build configuration is known and every condition in the file evaluates.
func parsed(_ source: String) -> SourceFileSyntax {
    let tree = Parser.parse(source: source)
    guard let buildConfiguration else { return tree }
    return activeOnly(tree, in: buildConfiguration, problem: &ifConfigProblem) ?? tree
}

func index(_ source: String) -> Index {
    var result = Index()
    let tree = parsed(source)
    walk(items: tree.statements.map { Syntax($0.item) }, path: "", into: &result)
    return result
}

func pathComponent(for decl: Syntax) -> String? {
    if let d = decl.as(StructDeclSyntax.self) { return d.name.text }
    if let d = decl.as(ClassDeclSyntax.self) { return d.name.text }
    if let d = decl.as(EnumDeclSyntax.self) { return d.name.text }
    if let d = decl.as(ActorDeclSyntax.self) { return d.name.text }
    if let d = decl.as(ExtensionDeclSyntax.self) {
        let whereClause = d.genericWhereClause.map { " " + tokens($0) } ?? ""
        return tokens(d.extendedType) + whereClause
    }
    return nil
}

func members(of decl: Syntax) -> [Syntax]? {
    func list(_ block: MemberBlockSyntax) -> [Syntax] { block.members.map { Syntax($0.decl) } }
    if let d = decl.as(StructDeclSyntax.self) { return list(d.memberBlock) }
    if let d = decl.as(ClassDeclSyntax.self) { return list(d.memberBlock) }
    if let d = decl.as(EnumDeclSyntax.self) { return list(d.memberBlock) }
    if let d = decl.as(ActorDeclSyntax.self) { return list(d.memberBlock) }
    if let d = decl.as(ExtensionDeclSyntax.self) { return list(d.memberBlock) }
    return nil
}

/// A type's header (name, generics, inheritance) as token text, without its members.
func header(of decl: Syntax) -> String {
    if let d = decl.as(StructDeclSyntax.self) { return tokens(d.with(\.memberBlock, MemberBlockSyntax(members: []))) }
    if let d = decl.as(ClassDeclSyntax.self) { return tokens(d.with(\.memberBlock, MemberBlockSyntax(members: []))) }
    if let d = decl.as(EnumDeclSyntax.self) { return tokens(d.with(\.memberBlock, MemberBlockSyntax(members: []))) }
    if let d = decl.as(ActorDeclSyntax.self) { return tokens(d.with(\.memberBlock, MemberBlockSyntax(members: []))) }
    if let d = decl.as(ExtensionDeclSyntax.self) { return tokens(d.with(\.memberBlock, MemberBlockSyntax(members: []))) }
    return tokens(decl)
}

func walk(items: [Syntax], path: String, container: String = "", into index: inout Index) {
    var ordinal: [String: Int] = [:]
    for item in items {
        func qualified(_ name: String) -> String { path.isEmpty ? name : "\(path).\(name)" }

        if let function = item.as(FunctionDeclSyntax.self) {
            guard let body = function.body, let selector = selector(for: function) else {
                // A protocol requirement, or an operator: nothing to replace, but a
                // changed one is a change a patch can't carry.
                index.shapes[qualified("func " + tokens(function.signature.parameterClause) + " " + function.name.text)] = tokens(function)
                continue
            }
            let key = "\(path)|func|\(selector)|\(normalizedSignature(function))"
            index.callables[key] = Callable(kind: .function, path: path, selector: selector, key: key,
                                            bodyTokens: tokens(body), decorations: decorations(function.attributes, function.modifiers), node: item,
                                            container: container)
            index.order.append(key)
            continue
        }
        if let variable = item.as(VariableDeclSyntax.self) {
            for binding in variable.bindings {
                guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else {
                    index.shapes[qualified("var \(tokens(binding.pattern))")] = tokens(binding)
                    continue
                }
                if let block = binding.accessorBlock, isComputed(block), binding.typeAnnotation != nil, variable.bindings.count == 1 {
                    let key = "\(path)|var|\(name)|\(isStatic(variable.modifiers) ? "static" : "")|\(tokens(binding.typeAnnotation!))"
                    index.callables[key] = Callable(kind: .computedProperty, path: path, selector: name, key: key,
                                                    bodyTokens: tokens(block), decorations: decorations(variable.attributes, variable.modifiers), node: item,
                                                    container: container)
                    index.order.append(key)
                } else {
                    // Stored (with or without observers): its layout and initial value are fixed at build time.
                    index.shapes[qualified("var \(name)")] = tokens(variable)
                    index.stored[qualified("var \(name)")] = (path, name, isStatic(variable.modifiers))
                    index.memberOrder[path, default: []].append(name)
                    if let carried = carry(variable, path: path) { index.carryable[qualified("var \(name)")] = carried }
                }
            }
            continue
        }
        if let initializer = item.as(InitializerDeclSyntax.self) {
            // Keyed by signature, so adding a member elsewhere doesn't renumber it.
            index.shapes[qualified("init" + tokens(initializer.signature.parameterClause))] = tokens(initializer)
            continue
        }
        if let ifConfig = item.as(IfConfigDeclSyntax.self) {
            index.opaque[qualified("#if \(index.opaque.count)")] = tokens(ifConfig)
            continue
        }
        if let name = pathComponent(for: item), let inner = members(of: item) {
            let count = ordinal[name, default: 0]
            ordinal[name] = count + 1
            let id = qualified(count == 0 ? name : "\(name)#\(count)")
            index.shapes[id + " header"] = header(of: item)
            index.types[id] = item
            index.parents[id] = path
            // Each extension of a type is walked under the same path text, so a
            // method that moves between two extensions of one type is a new declaration.
            walk(items: inner, path: qualified(name), container: containerDecoration(of: item, inheriting: container), into: &index)
            continue
        }
        if item.is(ImportDeclSyntax.self) { continue }
        if let cases = item.as(EnumCaseDeclSyntax.self) {
            // Keyed by name, so reordering cases is not a change a patch has to refuse (it is a warning).
            for element in cases.elements {
                index.shapes[qualified("case \(element.name.text)")] = tokens(cases.attributes) + " " + tokens(element.name) + " " + (element.parameterClause.map(tokens) ?? "") + " " + (element.rawValue.map(tokens) ?? "")
                index.memberOrder[path, default: []].append("case " + element.name.text)
            }
            continue
        }
        // Anything else (typealias, protocol, global, macro): fixed at build time.
        let label = "\(item.kind) \(tokens(item).prefix(60))"
        index.shapes[qualified(label)] = tokens(item)
    }
}

func isComputed(_ block: AccessorBlockSyntax) -> Bool {
    switch block.accessors {
    case .getter: return true
    case .accessors(let list):
        let names = Set(list.map { $0.accessorSpecifier.text })
        return names.contains("get") || names.contains("_read") || names.contains("_modify")
            || (names.contains("set") && !names.contains("didSet"))
    @unknown default: return false
    }
}

// MARK: - Patch generation

/// A stable short tag per source file, so two files patched together never reuse a name.
func fileTag(_ name: String) -> String {
    var hash: UInt32 = 5381
    for byte in name.utf8 { hash = hash &* 33 &+ UInt32(byte) }
    return String(hash, radix: 36)
}

/// Names a replacement function uniquely across patches, since a later patch imports the earlier ones.
let replacementPrefix = argument("--patch-name").map { "__\($0)_" } ?? "__debugtrace_patch_"

func replacementName(number: Int, tag: String) -> String { "\(replacementPrefix)\(tag)_\(number)" }

/// Whether a callable returns an opaque type (`some View`), whose underlying type the running app may have cached.
func hasOpaqueResult(_ callable: Callable) -> Bool {
    let type: TypeSyntax?
    if let function = callable.node.as(FunctionDeclSyntax.self) {
        type = function.signature.returnClause?.type
    } else {
        type = callable.node.as(VariableDeclSyntax.self)?.bindings.first?.typeAnnotation?.type
    }
    return type?.tokens(viewMode: .sourceAccurate).contains { $0.tokenKind == .keyword(.some) } ?? false
}

func replacementText(for callable: Callable, number: Int, tag: String) -> String? {
    let name = replacementName(number: number, tag: tag)
    if let function = callable.node.as(FunctionDeclSyntax.self), let body = function.body {
        // `class func` in an extension of a class is fine; `final`/`override`/access control are dropped.
        let attributes = function.attributes.description
        var text = attributes + "\n@_dynamicReplacement(for: \(callable.selector))\n"
        text += kept(function.modifiers) + " func \(name)"
        text += function.genericParameterClause?.description ?? ""
        text += function.signature.description
        text += function.genericWhereClause?.description ?? ""
        text += body.description
        return text
    }
    if let variable = callable.node.as(VariableDeclSyntax.self), let binding = variable.bindings.first,
       let type = binding.typeAnnotation, let block = binding.accessorBlock {
        return variable.attributes.description
            + "\n@_dynamicReplacement(for: \(callable.selector))\n"
            + kept(variable.modifiers, ["static", "class", "nonisolated"]) + " var \(name)\(type.description)\(block.description)"
    }
    return nil
}

func wrapped(_ body: String, in path: String, as container: String = "") -> String {
    path.isEmpty ? body : (container.isEmpty ? "" : container + " ") + "extension \(path) {\n\(body)\n}"
}

/// The text of a type-level declaration copied as it is, under its path.
func copiedText(of node: Syntax, path: String) -> String {
    wrapped(node.description, in: path)
}

// MARK: - Main

func argument(_ name: String) -> String? {
    guard let at = CommandLine.arguments.firstIndex(of: name), at + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[at + 1]
}

if let target = argument("--imports-target"), let path = argument("--new") {
    final class Imports: SyntaxVisitor {
        let target: String
        var privileged = false
        init(_ target: String) { self.target = target; super.init(viewMode: .sourceAccurate) }
        override func visit(_ node: ImportDeclSyntax) -> SyntaxVisitorContinueKind {
            if node.path.first?.name.text == target,
               node.attributes.contains(where: { item in
                   guard let attr = item.as(AttributeSyntax.self) else { return false }
                   return ["testable", "_private"].contains(attr.attributeName.trimmedDescription)
               }) { privileged = true }
            return .skipChildren
        }
    }
    let imports = Imports(target)
    // Inspect every conditional branch, including currently inactive imports.
    imports.walk(Parser.parse(source: try String(contentsOfFile: path, encoding: .utf8)))
    print("{\"privileged\":\(imports.privileged)}")
    exit(0)
}

if let names = argument("--domain-references"), let path = argument("--new") {
    final class References: SyntaxVisitor {
        let names: Set<String>
        var found = false
        init(_ names: Set<String>) { self.names = names; super.init(viewMode: .sourceAccurate) }
        override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
            found = found || names.contains(node.baseName.text); return .visitChildren
        }
        override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
            found = found || names.contains(node.name.text); return .visitChildren
        }
        override func visit(_ node: MemberTypeSyntax) -> SyntaxVisitorContinueKind {
            found = found || names.contains(node.name.text); return .visitChildren
        }
    }
    let references = References(Set(names.split(separator: ",").map(String.init)))
    references.walk(Parser.parse(source: try String(contentsOfFile: path, encoding: .utf8)))
    print("{\"referenced\":\(references.found)}")
    exit(0)
}

guard let oldPath = argument("--old"), let newPath = argument("--new"), let module = argument("--module"),
      let sourceFile = argument("--source-file"), let outPath = argument("--out") else {
    FileHandle.standardError.write(Data("usage: debugtrace-rewrite --old F --new F --module M --source-file NAME --out F\n".utf8))
    exit(2)
}
guard let oldSource = try? String(contentsOfFile: oldPath, encoding: .utf8),
      let newSource = try? String(contentsOfFile: newPath, encoding: .utf8) else {
    FileHandle.standardError.write(Data("cannot read the sources\n".utf8))
    exit(2)
}

/// What earlier patches of this file left in the running app (--earlier, from debugtrace-inject's ledger).
struct Earlier: Decodable {
    /// Ids (see Report.defines) of what earlier patches of this file declared.
    var defined: [String]?
    /// Earlier patches of this file are in the ledger, so their modules are imported here.
    var known: Bool?
    /// Patch modules holding an earlier patch of this file: imported with this file's private access.
    var privateImports: [String]?
    /// Every other patch module this one can see.
    var testableImports: [String]?
}
let earlier: Earlier = argument("--earlier").flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
    .flatMap { try? JSONDecoder().decode(Earlier.self, from: $0) }
    ?? Earlier(defined: nil, known: nil, privateImports: nil, testableImports: nil)
let defined = Set(earlier.defined ?? [])

var report = Report()
let old = index(oldSource)
let new = index(newSource)

/// What the running app has as built, when known. Something the live file has and the build lacks
/// was added by an earlier patch, so it exists only in that patch's module.
// Entry patching deliberately has no implicit-dynamic flags. Only explicit, non-optimized
// boundaries are eligible: all other code retains the build's optimization settings.
if argument("--backend") == "apparition" {
    var result = Report()
    let domain = argument("--implementation-domain") == "yes"
    var source = domain ? "" : "@_private(sourceFile: \"\(sourceFile)\") import \(module)\n"
    if !domain {
        for name in earlier.privateImports ?? [] { source += "@_private(sourceFile: \"\(sourceFile)\") import \(name)\n" }
        for name in earlier.testableImports ?? [] { source += "@testable import \(name)\n" }
    }
    source += parsed(newSource).statements.compactMap { $0.item.as(ImportDeclSyntax.self)?.description }.joined(separator: "\n")
    let implementation = implementationPlan(old: old, new: new, source: newSource, domain: domain)
    result.unpatchable += implementation.problems
    result.unpatchable += implementationPlan(old: old, new: old, source: oldSource, domain: domain).problems
    result.implementationGroups = implementation.names.sorted()
    let recompileImplementation = implementation.changed || ((domain || argument("--implementation-audit") == "yes") && !implementation.names.isEmpty)
    func inImplementation(_ id: String) -> Bool {
        implementation.names.contains { id == $0 || id.hasPrefix($0 + ".") || id.hasPrefix($0 + " ") }
    }
    let additions = new.types.keys.filter { old.types[$0] == nil && new.parents[$0] == "" }.sorted()
    func addedType(_ id: String) -> Bool { additions.contains { id == $0 || id.hasPrefix($0 + ".") || id.hasPrefix($0 + " ") } }
    let existingShapes = new.shapes.filter { !addedType($0.key) && !inImplementation($0.key) }
    let originalShapes = old.shapes.filter { !inImplementation($0.key) }
    let existingCallables = new.callables.filter { !addedType($0.value.path) && !inImplementation($0.value.path) }
    let originalCallables = old.callables.filter { !inImplementation($0.value.path) }
    if originalShapes != existingShapes || Set(originalCallables.keys) != Set(existingCallables.keys) || old.opaque != new.opaque {
        result.unpatchable.append(.init(decl: sourceFile, reason: "entry patching requires unchanged declarations and layouts; rebuild for a signature, type or storage change"))
    }
    for key in new.order {
        guard let now = new.callables[key], let before = old.callables[key] else { continue }
        if inImplementation(now.path) { continue }
        if now.decorations != before.decorations {
            result.unpatchable.append(.init(decl: now.selector, reason: "entry boundary attributes must match the running build"))
            continue
        }
        guard now.bodyTokens != before.bodyTokens || recompileImplementation else { continue }
        if now.bodyTokens == before.bodyTokens { result.recompiled.append(now.selector) }
        // A value receiver's exact layout comes from the imported original module.
        // Generic receivers and reference dispatch need separate ABI validation.
        let receiver = new.types[now.path]?.as(StructDeclSyntax.self)
        let valueReceiver = receiver != nil && receiver?.genericParameterClause == nil && receiver?.inheritanceClause == nil
            && !now.path.contains(".") && (new.parents[now.path] ?? "") == ""
        guard (now.path.isEmpty || valueReceiver), var function = now.node.as(FunctionDeclSyntax.self),
              function.genericParameterClause == nil, function.genericWhereClause == nil,
              function.signature.effectSpecifiers == nil,
              !hasOpaqueResult(now),
              !function.signature.parameterClause.description.contains("@autoclosure"),
              !function.signature.parameterClause.description.contains("some "),
              !function.signature.parameterClause.description.contains("..."),
              !function.modifiers.contains(where: { ["dynamic", "nonisolated"].contains($0.name.text) }) else {
            result.unpatchable.append(.init(decl: now.selector, reason: "this backend supports synchronous, non-generic top-level functions and methods on non-generic top-level structs only"))
            continue
        }
        let attributes = function.attributes.compactMap { $0.as(AttributeSyntax.self) }
        let names = attributes.map { tokens($0) }
        let symbolAttribute = attributes.first { $0.attributeName.description == "_silgen_name" }
        let symbol = symbolAttribute?.description.split(separator: "\"").dropFirst().first.map(String.init) ?? ""
        guard symbol.hasPrefix("debugtrace_entry_"), symbol.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }),
              names.contains("@ inline ( never )"), names.contains("@ _optimize ( none )"),
              attributes.allSatisfy({ ["_silgen_name", "inline", "_optimize", "MainActor", "available"].contains($0.attributeName.description) }) else {
            result.unpatchable.append(.init(decl: now.selector, reason: "declare the boundary in the build with @_silgen_name(\"debugtrace_entry_NAME\"), @inline(never), and @_optimize(none); these prevent stale optimized copies"))
            continue
        }
        let replacement = "debugtrace_replacement_" + fileTag(sourceFile) + "_" + String(result.entries.count)
        // A closed implementation graph is regenerated and audited with every root.
        // Its replacement can inline its own helpers without retaining old code.
        // Keep the original boundary unoptimized and all replacements non-inlineable;
        // ordinary boundaries still need their original optimization restriction.
        function.attributes = AttributeListSyntax(function.attributes.filter {
            let name = $0.as(AttributeSyntax.self)?.attributeName.description
            return name != "_silgen_name" && (implementation.names.isEmpty || name != "_optimize")
        })
        let receiverModifiers = function.modifiers.filter { ["static", "mutating", "nonmutating"].contains($0.name.text) }
        function.modifiers = DeclModifierListSyntax([DeclModifierSyntax(name: .keyword(.public), trailingTrivia: .space)] + Array(receiverModifiers))
        function.name = .identifier(replacement)
        let declaration = "@_silgen_name(\"\(replacement)\")\n" + function.description
        source += "\n" + wrapped(declaration, in: now.path) + "\n"
        result.entries.append(["symbol": symbol, "replacement": replacement])
        result.patched.append(now.path.isEmpty ? now.selector : now.path + "." + now.selector)
    }
    if !result.entries.isEmpty { source += "\n" + implementation.declarations }
    for id in additions {
        if (earlier.defined ?? []).contains("T:" + id) {
            result.unpatchable.append(.init(decl: id, reason: "this type generation is already loaded; use a new name"))
        } else if let type = new.types[id] {
            source += "\n" + type.description + "\n"
            result.added.append(id)
            result.defines.append("T:" + id)
        }
    }
    if !additions.isEmpty && result.entries.isEmpty {
        result.unpatchable.append(.init(decl: sourceFile, reason: "add the new type generation together with a changed entry boundary that uses it"))
    }
    result.hasPatch = !result.entries.isEmpty && result.unpatchable.isEmpty
    try source.write(toFile: outPath, atomically: true, encoding: .utf8)
    print(String(decoding: try JSONEncoder().encode(result), as: UTF8.self))
    exit(0)
}

let built: Index? = argument("--built").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) }.map(index)
let earlierAdded = Set(old.callables.keys.filter { built != nil && built!.callables[$0] == nil })
/// Restating is the fallback for a file whose earlier patches can't be imported: they predate the ledger.
let cumulative = !earlierAdded.isEmpty && earlier.known != true
if cumulative { report.cumulative = true }

func label(_ path: String, _ name: String) -> String { (path.isEmpty ? "" : path + ".") + name }

let definedTypes = defined.filter { $0.hasPrefix("T:") }.map { String($0.dropFirst(2)) }
func under(_ types: some Sequence<String>, _ id: String) -> Bool {
    types.contains { id == $0 || id.hasPrefix($0 + ".") || id.hasPrefix($0 + " ") }
}

/// A type that is new in this file comes along whole, members and all, so nothing inside it is a change to
/// existing code; one nested in a type the app already has comes along too, as an extension member.
/// Not one an earlier patch declared: the running app has that one, and a second would be ambiguous.
let newTypes = Set(new.types.keys.filter { id in
    guard old.types[id] == nil, !id.contains("#"), !defined.contains("T:" + id) else { return false }
    let parent = new.parents[id] ?? ""
    return parent.isEmpty ? !id.contains(".") : old.types[parent] != nil
})
func belongsToNewType(_ id: String) -> Bool { under(newTypes, id) }
/// Types an earlier patch added, then a later one removed, and that are back: refused once, members not looked at.
let readdedTypes = Set(new.types.keys.filter { old.types[$0] == nil && defined.contains("T:" + $0) })
for id in readdedTypes.sorted() where !under(readdedTypes.subtracting([id]), id) {
    report.unpatchable.append(.init(decl: id, reason: "an earlier patch added this type and the running app still has it (a loaded patch "
        + "can't be unloaded), so it can't be declared again: give the type a new name, or restore it as the earlier patch had it"))
}
func skipped(_ id: String) -> Bool { belongsToNewType(id) || under(readdedTypes, id) }

/// How the running app holds a stored property that only patches have: "S" a static an earlier patch added
/// (dynamic storage), "L" a `let` an earlier patch carried as a computed property, "fixed" one inside a type
/// a patch added (or from a patch older than the ledger); nil for the build's own.
func earlierStorage(_ id: String) -> String? {
    if defined.contains("S:" + id) { return "S" }
    if defined.contains("L:" + id) { return "L" }
    if under(definedTypes, id) { return "fixed" }
    if let built, built.shapes[id] == nil, old.shapes[id] != nil { return "fixed" }
    return nil
}

/// The computed property with this stored property's name, path and staticness, if `index` has one.
func computed(like storedId: String, in source: Index, from shapes: Index) -> Callable? {
    guard let stored = shapes.stored[storedId] else { return nil }
    return source.callables.values.first {
        $0.kind == .computedProperty && $0.path == stored.path && $0.selector == stored.name
            && $0.key.split(separator: "|", omittingEmptySubsequences: false).dropFirst(3).first.map(String.init) == (stored.isStatic ? "static" : "")
    }
}

let patchAdded = " (an earlier patch added it, and what a patch adds is fixed like the build's own: give the new version a new name)"

/// Says what can't be done and what to do instead, because "rebuild" alone sends an agent off to rebuild.
func reason(forChanged id: String, isNew: Bool) -> String {
    if id.hasSuffix(" header") {
        return "a type's inheritance, generics or attributes changed, and a patch cannot change what a type is: leave this type as it was, "
            + "put the new version in a new type (a new type comes along) and patch the code that uses it to use that"
    }
    if id.contains("init(") || id.contains(".init") {
        return "an initializer is fixed at build time: leave it, and set what the new code needs in a patched method or a new type"
    }
    if id.contains("case ") {
        return "an enum's cases are fixed at build time, since adding, removing or changing one changes how the enum is laid out and "
            + "switched over: rebuild, or leave the enum and put the new case's behaviour in a new type"
    }
    if isNew && (id.contains("var ") || id.contains("Decl")) {
        return "a new stored property can't be added to a type the app already has: use a `static let`, a `let name: Type = value` "
            + "constant, a computed property, or keep the state in a new type: e.g. a new `@Observable` class held by a "
            + "`static let` on the type, which the patched `body` or method reads (a new type comes along)"
    }
    return isNew ? "a new declaration the existing code can't see: put it inside a patched method, or in a new type"
                 : "a stored property's value or another declaration changed, which is fixed at build time"
}

var body = ""
/// --check-out: the same patch with each opaque-result replacement holding its old body.
var checkBody = ""
var number = 0
let tag = fileTag(sourceFile)

/// A replacement of a `let` an earlier patch carried as a computed property, with its new value.
func emitLetReplacement(_ carry: Carry) {
    number += 1
    let text = "@_dynamicReplacement(for: \(carry.name))\nvar \(replacementName(number: number, tag: tag))\(carry.type) { \(carry.value) }"
    body += wrapped(text, in: carry.path) + "\n\n"
    checkBody += wrapped(text, in: carry.path) + "\n\n"
    report.patched.append(label(carry.path, carry.name))
}

/// Emits `callable` as a replacement; `previous` is the body it replaces, for the opaque-type check.
func emitReplacement(_ callable: Callable, previous: Callable?, label: String) {
    number += 1
    guard let text = replacementText(for: callable, number: number, tag: tag) else { return }
    body += wrapped(text, in: callable.path, as: callable.container) + "\n\n"
    if let previous, hasOpaqueResult(callable), let was = replacementText(for: previous, number: number, tag: tag) {
        checkBody += wrapped(was, in: callable.path, as: callable.container) + "\n\n"
        report.opaqueChecks.append(.init(decl: label, name: replacementName(number: number, tag: tag)))
    } else {
        checkBody += wrapped(text, in: callable.path, as: callable.container) + "\n\n"
    }
    report.patched.append(label)
}

func emitCopy(_ text: String, in path: String, as container: String = "") {
    body += wrapped(text, in: path, as: container) + "\n\n"
    checkBody += wrapped(text, in: path, as: container) + "\n\n"
}

// What a patch can't carry: any non-callable thing that differs.
var carried: [Carry] = []
/// Callable key -> stored property an earlier patch holds, which this patch makes computed (its accessors are replaced).
var storageMadeComputed: [String: String] = [:]
for (id, text) in new.shapes.sorted(by: { $0.key < $1.key }) where old.shapes[id] != text && !skipped(id) {
    let storage = cumulative ? nil : earlierStorage(id)
    let carry = new.carryable[id]
    if old.shapes[id] == nil {
        // Back after a later patch removed it: the running app still has the earlier patch's.
        if !cumulative, let carry, defined.contains("\(carry.kind):\(id)") {
            if carry.kind == "L" {
                emitLetReplacement(carry)
            } else {
                report.warnings.append("\(carry.label): an earlier patch added it and the running app still has it, storage and current "
                    + "value included, so it is used as it is, not added again (its initial value here is not applied)")
            }
            continue
        }
        if let existing = computed(like: id, in: old, from: new) {
            report.unpatchable.append(.init(decl: id, reason: "\(label(existing.path, existing.selector)) is a computed property in the running "
                + "app, and a patch can't turn it into a stored one: keep it computed (hold the value in a `static let` of a new `@Observable` "
                + "class, say), or give the stored property a new name"))
            continue
        }
        if let carry {
            carried.append(carry)
            continue
        }
        report.unpatchable.append(.init(decl: id, reason: reason(forChanged: id, isNew: true)))
        continue
    }
    if storage == "S", let carry, carry.kind == "S" {
        report.warnings.append("\(carry.label): an earlier patch added it, and the running app keeps its storage and current value, so "
            + "a changed initial value is not applied: assign the value from a patched method or a `run` snippet")
        continue
    }
    if storage == "L", let carry, carry.kind == "L" {
        emitLetReplacement(carry)
        continue
    }
    report.unpatchable.append(.init(decl: id, reason: reason(forChanged: id, isNew: false) + (storage == nil ? "" : patchAdded)))
}
for (id, text) in new.opaque where old.opaque[id] != text && !skipped(id) {
    report.unpatchable.append(.init(decl: id, reason: ifConfigProblem.map { "inside an #if whose condition couldn't be evaluated for this build (\($0))" }
        ?? "inside an #if block, and the build configuration wasn't given"))
}
for id in old.shapes.keys.sorted() where new.shapes[id] == nil && !id.hasSuffix(" header") {
    let storage = cumulative ? nil : earlierStorage(id)
    let name = old.stored[id].map { label($0.path, $0.name) } ?? id
    if let replacement = computed(like: id, in: new, from: old) {
        if storage == "S" || storage == "L" {
            storageMadeComputed[replacement.key] = name
            continue
        }
        report.unpatchable.append(.init(decl: id, reason: storage == nil
            ? "\(name) is stored in the build, and the app's code reads that storage directly, so a patch can't make it computed: keep it, "
              + "and add a computed property with a new name for the patched code to use"
            : "\(name) was added by an earlier patch as part of a type it added, so its storage is fixed: give the computed property a new name"))
        continue
    }
    if storage != nil {
        // Only patch code could see it; it stays in the earlier patch, unused.
        report.removed.append(name)
        continue
    }
    report.unpatchable.append(.init(decl: id, reason: old.stored[id] != nil
        ? "a stored property the build has was removed, and a type's layout is fixed at build time: leave it in the source, unused"
        : "a declaration the build has was removed, which is fixed at build time: leave it in the source"))
}

// A reordered type is accepted (a patch compiles against the app's own layout and changes none), but it does nothing.
for (path, order) in new.memberOrder where old.memberOrder[path] != nil && old.memberOrder[path] != order
    && Set(old.memberOrder[path]!) == Set(order) {
    report.warnings.append("\(path.isEmpty ? "the file" : path): its stored properties or enum cases were reordered; the running app keeps its "
        + "old order (a patch cannot change layout, tags or `allCases` order)")
}
let oldSelectors = Dictionary(grouping: old.callables.values, by: \.path).mapValues { Set($0.map(\.selector)) }

for key in new.order {
    guard let callable = new.callables[key] else { continue }
    if skipped(callable.path) { continue }
    let name = label(callable.path, callable.selector)
    if cumulative, let built = built {
        // Earlier patches of this file predate the ledger, so their modules can't be imported: whatever
        // they added or replaced is restated, so that code calling it still resolves.
        if let original = built.callables[key] {
            if original.bodyTokens == callable.bodyTokens {
                report.unchanged += 1
                continue
            }
            emitReplacement(callable, previous: nil, label: name)
        } else if built.types[callable.path] != nil || callable.path.isEmpty {
            emitCopy(callable.node.description, in: callable.path, as: callable.container)
            report.added.append(name)
            report.defines.append("C:" + key)
        }
        continue
    }
    if let before = old.callables[key] {
        if before.decorations != callable.decorations {
            report.warnings.append("\(name): its attributes or modifiers changed "
                + "(\(before.decorations.trimmingCharacters(in: .whitespaces)) -> \(callable.decorations.trimmingCharacters(in: .whitespaces))); "
                + "a patch replaces the body only and keeps how the function is declared (isolation, final, override)"
                + (before.bodyTokens == callable.bodyTokens ? ", so this change does nothing" : ""))
        }
        if before.bodyTokens == callable.bodyTokens {
            report.unchanged += 1
            continue
        }
        emitReplacement(callable, previous: before, label: name)
    } else if defined.contains("C:" + key) {
        // An earlier patch added it and a later one removed it: the running app still has it, so it is replaced.
        emitReplacement(callable, previous: nil, label: name)
    } else if let stored = storageMadeComputed[key] {
        // Storage an earlier patch added (dynamic) now computed: its accessors are replaced, the storage stays unused.
        emitReplacement(callable, previous: nil, label: stored + " (now computed)")
    } else {
        // New to this file: a new method, or an old one whose signature changed.
        // Copied as it is; only patched code can call it.
        if callable.path.isEmpty == false, old.types.keys.contains(where: { $0 == callable.path }) == false,
           new.types[callable.path] == nil {
            report.unpatchable.append(.init(decl: name, reason: "its type is not declared in this file"))
            continue
        }
        emitCopy(callable.node.description, in: callable.path, as: callable.container)
        report.added.append(name)
        report.defines.append("C:" + key)
        if oldSelectors[callable.path]?.contains(callable.selector) == true {
            report.warnings.append("\(name): the signature (or generics, `static`, `mutating`) changed, so this is added as a new function and "
                + "every caller in the app, which a patch does not touch, still calls the old one. Patch the callers to call the new one, "
                + "or keep the signature and change only the body")
        }
    }
}
for key in old.order where new.callables[key] == nil {
    report.removed.append(label(old.callables[key]!.path, old.callables[key]!.selector))
}
// A type that is new in the file comes along whole: at top level as it is, nested as a member of its parent.
for id in newTypes.sorted() {
    guard let node = new.types[id] else { continue }
    emitCopy(node.description, in: new.parents[id] ?? "")
    report.added.append(id)
    report.defines.append("T:" + id)
}
for item in carried.sorted(by: { $0.label < $1.label }) {
    emitCopy(item.text, in: item.path)
    report.added.append(item.label)
    report.defines.append("\(item.kind):" + label(item.path, "var " + item.name))
}

let importLines = parsed(newSource).statements.compactMap { $0.item.as(ImportDeclSyntax.self) }
    .map { $0.description.trimmingCharacters(in: .whitespacesAndNewlines) }
    .filter { !$0.hasSuffix(" \(module)") }
var header = "// Generated by debugtrace-rewrite from \(sourceFile). Not source.\n"
header += "@_private(sourceFile: \"\(sourceFile)\") import \(module)\n"
// Earlier patches are part of the running app: what they added is reached through their modules.
for name in earlier.privateImports ?? [] { header += "@_private(sourceFile: \"\(sourceFile)\") import \(name)\n" }
for name in earlier.testableImports ?? [] { header += "@testable import \(name)\n" }
header += Array(Set(importLines)).sorted().joined(separator: "\n") + "\n\n"
report.hasPatch = !report.patched.isEmpty || !report.added.isEmpty
try? (header + body).write(toFile: outPath, atomically: true, encoding: .utf8)
if let checkPath = argument("--check-out"), !report.opaqueChecks.isEmpty {
    try? (header + checkBody).write(toFile: checkPath, atomically: true, encoding: .utf8)
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys]
print(String(decoding: try encoder.encode(report), as: UTF8.self))
