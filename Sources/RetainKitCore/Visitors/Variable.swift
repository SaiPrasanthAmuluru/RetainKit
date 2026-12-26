//
//  Variable.swift
//  retainkit
//

import SwiftSyntax

/// A property, local variable or parameter, told apart from others of the
/// same name by where it is declared.
struct Variable: Hashable {
    enum Kind {
        /// `self.name`, or a bare name with no local declaration.
        case property
        case local
        case parameter
    }

    let name: String
    let kind: Kind
    /// The declaring syntax node. Nil for a property.
    let declaration: SyntaxIdentifier?

    static func property(_ name: String) -> Variable {
        Variable(name: name, kind: .property, declaration: nil)
    }

    static func local(_ name: String, declaredBy node: some SyntaxProtocol) -> Variable {
        Variable(name: name, kind: .local, declaration: node.id)
    }

    static func parameter(_ name: String, declaredBy node: some SyntaxProtocol) -> Variable {
        Variable(name: name, kind: .parameter, declaration: node.id)
    }

    // MARK: - Resolving

    /// The variable `expression` refers to: `timer`, `self.timer`,
    /// `self?.timer` or `timer!`. Nil for anything longer, such as
    /// `a.b.timer` or `timers[0]`, and for names bound by a pattern.
    static func resolve(_ expression: some SyntaxProtocol) -> Variable? {
        let node = unwrapped(expression)
        if let reference = node.as(DeclReferenceExprSyntax.self) {
            let name = reference.baseName.text
            return name == "self" ? nil : lookup(name, from: reference)
        }
        if let member = node.as(MemberAccessExprSyntax.self), let base = member.base,
           unwrapped(base).as(DeclReferenceExprSyntax.self)?.baseName.text == "self" {
            return .property(member.declName.baseName.text)
        }
        return nil
    }

    /// The variable that `name` means at `node`, searching outwards.
    static func lookup(_ name: String, from node: some SyntaxProtocol) -> Variable? {
        var child = Syntax(node)
        while let parent = child.parent, !parent.is(MemberBlockSyntax.self) {
            switch declaration(of: name, in: parent, seenFrom: child, at: node.position) {
            case .variable(let variable): return variable
            case .untraceable: return nil
            case nil: child = parent
            }
        }
        // Implicit accessor parameters are not properties.
        return name == "newValue" || name == "oldValue" ? nil : .property(name)
    }

    /// Strips `?` and `!`: `timer?` → `timer`.
    private static func unwrapped(_ expression: some SyntaxProtocol) -> Syntax {
        var current = Syntax(expression)
        while true {
            if let inner = current.as(OptionalChainingExprSyntax.self) {
                current = Syntax(inner.expression)
            } else if let inner = current.as(ForceUnwrapExprSyntax.self) {
                current = Syntax(inner.expression)
            } else {
                return current
            }
        }
    }

    // MARK: - Scopes

    private enum Match {
        case variable(Variable)
        /// Bound by a tuple, `case` or `for` pattern: the value is unknown.
        case untraceable
    }

    /// The declaration of `name` that `scope` makes visible to its `child`.
    private static func declaration(
        of name: String, in scope: Syntax, seenFrom child: Syntax, at position: AbsolutePosition
    ) -> Match? {
        if let items = scope.as(CodeBlockItemListSyntax.self) {
            for item in items.reversed() where item.endPosition <= position {
                let statement = Syntax(item.item)
                if let match = statement.as(VariableDeclSyntax.self).flatMap({ binding(of: name, in: $0) })
                    ?? statement.as(GuardStmtSyntax.self).flatMap({
                        binding(of: name, in: $0.conditions, before: position)
                    }) {
                    return match
                }
            }
            return nil
        }
        if let conditions = scope.as(ConditionElementListSyntax.self) {
            return binding(of: name, in: conditions, before: position)
        }
        if let statement = scope.as(IfExprSyntax.self), statement.body.id == child.id {
            return binding(of: name, in: statement.conditions, before: position)
        }
        if let statement = scope.as(WhileStmtSyntax.self), statement.body.id == child.id {
            return binding(of: name, in: statement.conditions, before: position)
        }
        if let loop = scope.as(ForStmtSyntax.self), loop.sequence.id != child.id {
            return binds(name, in: loop.pattern) ? .untraceable : nil
        }
        if let switchCase = scope.as(SwitchCaseSyntax.self) {
            return binds(name, in: switchCase.label) ? .untraceable : nil
        }
        if let closure = scope.as(ClosureExprSyntax.self) {
            return parameter(name, of: closure).map(Match.variable)
        }
        if let function = scope.as(FunctionDeclSyntax.self) {
            return parameter(name, in: function.signature).map(Match.variable)
        }
        if let initializer = scope.as(InitializerDeclSyntax.self) {
            return parameter(name, in: initializer.signature).map(Match.variable)
        }
        return nil
    }

    private static func binding(of name: String, in declaration: VariableDeclSyntax) -> Match? {
        for binding in declaration.bindings where binds(name, in: binding.pattern) {
            return binding.pattern.is(IdentifierPatternSyntax.self)
                ? .variable(.local(name, declaredBy: binding))
                : .untraceable
        }
        return nil
    }

    private static func binding(
        of name: String, in conditions: ConditionElementListSyntax, before position: AbsolutePosition
    ) -> Match? {
        for element in conditions.reversed() where element.endPosition <= position {
            if let binding = element.condition.as(OptionalBindingConditionSyntax.self),
               binds(name, in: binding.pattern) {
                return .variable(.local(name, declaredBy: binding))
            }
            if let match = element.condition.as(MatchingPatternConditionSyntax.self),
               binds(name, in: match.pattern) {
                return .untraceable
            }
        }
        return nil
    }

    private static func binds(_ name: String, in pattern: some SyntaxProtocol) -> Bool {
        pattern.tokens(viewMode: .sourceAccurate).contains {
            $0.text == name && $0.parent?.is(IdentifierPatternSyntax.self) == true
        }
    }

    private static func parameter(_ name: String, in signature: FunctionSignatureSyntax) -> Variable? {
        signature.parameterClause.parameters
            .first { ($0.secondName ?? $0.firstName).text == name }
            .map { .parameter(name, declaredBy: $0) }
    }

    /// The parameter `name` of `closure`, or its implicit `$0`, `$1`, ...
    private static func parameter(_ name: String, of closure: ClosureExprSyntax) -> Variable? {
        if name.hasPrefix("$"), Int(name.dropFirst()) != nil {
            return .parameter(name, declaredBy: closure)
        }
        return parameters(of: closure).first { $0.name == name }
    }

    /// The named parameters of `closure`, in order.
    private static func parameters(of closure: ClosureExprSyntax) -> [Variable] {
        switch closure.signature?.parameterClause {
        case .simpleInput(let list):
            return list.map { .parameter($0.name.text, declaredBy: $0) }
        case .parameterClause(let clause):
            return clause.parameters.map {
                .parameter(($0.secondName ?? $0.firstName).text, declaredBy: $0)
            }
        case nil:
            return []
        }
    }

    /// What `closure` calls its first argument: its first parameter, or `$0`.
    static func firstParameter(of closure: ClosureExprSyntax) -> Variable {
        parameters(of: closure).first ?? .parameter("$0", declaredBy: closure)
    }
}
