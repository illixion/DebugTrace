import SwiftSyntax

/// A private, state-free source unit with only explicit entry boundaries exposed.
/// Recompile the whole namespace instead of trusting incomplete optimizer remarks.
struct ImplementationPlan {
    var names: Set<String> = []
    var changed = false
    var declarations = ""
    var problems: [Report.Problem] = []
}

private final class ImplementationUses: SyntaxVisitor {
    let names: Set<String>
    let helpers: Set<String>
    var invalid = false
    init(names: Set<String>, helpers: Set<String>) {
        self.names = names
        self.helpers = helpers
        super.init(viewMode: .sourceAccurate)
    }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
        invalid = true; return .skipChildren
    }
    override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind {
        invalid = true; return .skipChildren
    }
    override func visit(_ node: MacroExpansionDeclSyntax) -> SyntaxVisitorContinueKind {
        invalid = true; return .skipChildren
    }
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind { invalid = true; return .skipChildren }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind { invalid = true; return .skipChildren }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind { invalid = true; return .skipChildren }
    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind { invalid = true; return .skipChildren }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        guard names.contains(node.name.text), node.parent?.parent?.parent?.is(SourceFileSyntax.self) == true else { invalid = true; return .skipChildren }
        return .visitChildren
    }
    var locals: Set<String> = []
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind {
        let top = node.parent?.is(CodeBlockItemSyntax.self) == true && node.parent?.parent?.parent?.is(SourceFileSyntax.self) == true
        guard top || node.parent?.is(MemberBlockItemSyntax.self) == true else { invalid = true; return .skipChildren }
        let saved = locals
        locals = Set(node.signature.parameterClause.parameters.map { ($0.secondName ?? $0.firstName).text })
        if let body = node.body { walk(body) }
        locals = saved
        return .skipChildren
    }
    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        guard node.attributes.isEmpty else { invalid = true; return .skipChildren }
        for binding in node.bindings {
            guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
                  binding.accessorBlock == nil, binding.initializer != nil else { invalid = true; continue }
            if let value = binding.initializer?.value { walk(value) }
            locals.insert(name)
        }
        return .skipChildren
    }
    override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
        walk(node.sequence)
        guard let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { invalid = true; return .skipChildren }
        let saved = locals
        locals.insert(name)
        walk(node.body)
        locals = saved
        return .skipChildren
    }
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let ref = node.calledExpression.as(DeclReferenceExprSyntax.self), helpers.contains(ref.baseName.text) { return .visitChildren }
        if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
           let base = member.base?.as(DeclReferenceExprSyntax.self) {
            if (names.contains(base.baseName.text) || base.baseName.text == "Self") && helpers.contains(member.declName.baseName.text) { return .visitChildren }
            if base.baseName.text == "Swift" && ["Int", "UInt", "Int8", "UInt8", "Int16", "UInt16", "Int32", "UInt32", "Int64", "UInt64", "Bool", "Float", "Double", "String"].contains(member.declName.baseName.text) { return .visitChildren }
        }
        invalid = true
        return .skipChildren
    }
    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        let name = node.baseName.text
        if name == "Swift" { return .visitChildren }
        if !names.contains(name) && !helpers.contains(name) && name != "Self" {
            if node.parent?.is(MemberAccessExprSyntax.self) != true && !locals.contains(name) { invalid = true }
            return .visitChildren
        }
        if names.contains(name) || name == "Self" {
            guard let member = node.parent?.as(MemberAccessExprSyntax.self), member.base?.id == node.id,
                  helpers.contains(member.declName.baseName.text),
                  let call = member.parent?.as(FunctionCallExprSyntax.self), call.calledExpression.id == member.id else {
                invalid = true; return .skipChildren
            }
        } else if let member = node.parent?.as(MemberAccessExprSyntax.self) {
            guard let call = member.parent?.as(FunctionCallExprSyntax.self), call.calledExpression.id == member.id else {
                invalid = true; return .skipChildren
            }
        } else if node.parent?.as(FunctionCallExprSyntax.self)?.calledExpression.id != node.id {
            invalid = true
        }
        return .visitChildren
    }
}

func implementationPlan(old: Index, new: Index, source: String, domain: Bool = false) -> ImplementationPlan {
    var plan = ImplementationPlan()
    let prefix = "DebugTraceImplementation"
    plan.names = Set(old.types.keys.filter { $0.hasPrefix(prefix) && old.parents[$0] == "" })
        .union(new.types.keys.filter { $0.hasPrefix(prefix) && new.parents[$0] == "" })
    guard !plan.names.isEmpty else { return plan }
    func refuse(_ name: String, _ reason: String) {
        plan.problems.append(.init(decl: name, reason: reason))
    }
    let tree = parsed(source)
    let scalarTypes: Set<String> = ["Int", "UInt", "Int8", "UInt8", "Int16", "UInt16", "Int32", "UInt32", "Int64", "UInt64", "Bool", "Float", "Double", "String", "Void"]
    func scalar(_ type: TypeSyntax) -> Bool {
        guard let named = type.as(IdentifierTypeSyntax.self), named.genericArgumentClause == nil else { return false }
        return scalarTypes.contains(named.name.text)
    }
    var helpers: Set<String> = []
    for name in plan.names.sorted() {
        guard let before = old.types[name]?.as(EnumDeclSyntax.self), let now = new.types[name]?.as(EnumDeclSyntax.self),
              old.parents[name] == "", new.parents[name] == "",
              (domain ? before.modifiers.allSatisfy({ $0.name.text == "internal" }) : before.modifiers.contains(where: { $0.name.text == "private" })),
              (domain ? now.modifiers.allSatisfy({ $0.name.text == "internal" }) : now.modifiers.contains(where: { $0.name.text == "private" })),
              now.genericParameterClause == nil, now.genericWhereClause == nil,
              now.inheritanceClause == nil, now.attributes.isEmpty else {
            refuse(name, domain ? "multi-file domains require internal non-generic implementation enums declared in the original build" : "implementation groups must be private non-generic enums declared in the original build"); continue
        }
        // The namespace itself cannot change visibility or inherit an externally visible contract.
        if header(of: Syntax(before)) != header(of: Syntax(now)) {
            refuse(name, "an implementation namespace header cannot change")
        }
        for member in now.memberBlock.members {
            guard let function = member.decl.as(FunctionDeclSyntax.self), function.body != nil,
                  function.modifiers.contains(where: { $0.name.text == "static" }),
                  function.genericParameterClause == nil, function.genericWhereClause == nil,
                  function.signature.effectSpecifiers == nil,
                  function.signature.parameterClause.parameters.allSatisfy({ scalar($0.type) && $0.defaultValue == nil && $0.ellipsis == nil }),
                  function.signature.returnClause.map({ scalar($0.type) }) ?? true,
                  function.modifiers.allSatisfy({ ["static", "private", "fileprivate"].contains($0.name.text) }),
                  function.attributes.allSatisfy({ attribute in
                      guard let attr = attribute.as(AttributeSyntax.self) else { return false }
                      return ["inline", "_optimize"].contains(attr.attributeName.description)
                  }) else {
                refuse(name, "implementation groups may contain static functions only; stored state, generic/async helpers, nested types and macros need a rebuild"); continue
            }
            helpers.insert(function.name.text)
        }
        plan.changed = plan.changed || tokens(before) != tokens(now)
        var emitted = now
        if domain {
            // Hide the regenerated helpers even from later patch imports. The
            // original internal namespaces receive a whole-module incoming-use audit.
            emitted.modifiers = DeclModifierListSyntax([DeclModifierSyntax(name: .keyword(.private), trailingTrivia: .space)])
        }
        plan.declarations += emitted.description + "\n"
    }
    for item in tree.statements {
        if item.item.is(ImportDeclSyntax.self) { continue }
        if let namespace = item.item.as(EnumDeclSyntax.self), plan.names.contains(namespace.name.text) { continue }
        guard let function = item.item.as(FunctionDeclSyntax.self) else {
            refuse("implementation file", "an implementation-group file may contain imports, its private namespaces and top-level entry functions only"); continue
        }
        guard function.genericParameterClause == nil, function.genericWhereClause == nil,
              function.signature.effectSpecifiers == nil,
              function.signature.parameterClause.parameters.allSatisfy({ scalar($0.type) && $0.defaultValue == nil && $0.ellipsis == nil }),
              function.signature.returnClause.map({ scalar($0.type) }) ?? true else {
            refuse(function.name.text, "implementation-group entries require synchronous, non-generic scalar/String signatures without default arguments or callbacks"); continue
        }
    }
    let uses = ImplementationUses(names: plan.names, helpers: helpers)
    uses.walk(tree)
    if uses.invalid {
        refuse("implementation file", "implementation groups require direct helper calls; external calls/state, closures, macros, local functions, namespace metatypes and escaping helper references are unsupported")
    }
    return plan
}
