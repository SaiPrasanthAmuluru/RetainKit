//
//  ClosureVisitor.swift
//  retainkit
//
//  Created by Sai Prasanth Amuluru on 25/09/26.
//

import SwiftSyntax

/// Visits every closure in a Swift source file and flags
/// those that capture `self` strongly in a context that can outlive the call.
final class ClosureVisitor: SyntaxVisitor, SourceLocating {

    // MARK: - Output
    private(set) var issues: [LeakIssue] = []

    // MARK: - Context
    let context: SourceContext

    /// Names of the structs and enums declared in this file, used to
    /// recognise `extension Point { ... }` as an extension of a value type.
    private let valueTypeNames: Set<String>

    init(context: SourceContext) {
        self.context = context
        let collector = ValueTypeNameCollector()
        collector.walk(context.tree)
        self.valueTypeNames = collector.names
        super.init(viewMode: .sourceAccurate)
    }

    convenience init(filePath: String, source: String) {
        self.init(context: SourceContext(filePath: filePath, source: source))
    }

    // MARK: - Visitor

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind {
        checkClosure(node)
        return .visitChildren
    }

    // MARK: - Detection Logic

    /// Where a closure ends up, which decides whether it can retain `self`.
    private enum Destination {
        /// Initializer of a property or right-hand side of an assignment.
        case stored
        /// Initializer of a local `let`/`var`. It leaks only if that variable
        /// is itself stored or passed somewhere that outlives the function.
        case local
        /// Argument of `append` / `insert`.
        case collection
        /// Passed to an API listed in `KnownEscaping.escaping`.
        case escapingCall(String)
        /// Passed to an API listed in `KnownEscaping.oneShot`, which runs the
        /// closure once and releases it.
        case oneShotCall(String)
        /// Passed to an operator in a Combine publisher chain, where the
        /// subscription keeps every closure in the pipeline.
        case reactiveOperator(String)
        /// Runs before the enclosing expression finishes; cannot leak.
        case nonEscaping
        /// Passed to a callee RetainKit knows nothing about, or returned.
        case unknown(String?)
    }

    private func checkClosure(_ node: ClosureExprSyntax) {
        // 1. Does this closure reference self at all?
        guard closureReferencesSelf(node) else { return }

        // A struct or enum `self` is copied into the closure, not retained.
        if isInsideValueType(node) { return }

        // 2. Is self captured weakly or unowned, here or in an enclosing closure?
        if hasSafeCapture(node) || usesWeakSelfOfEnclosingClosure(node) { return }

        // 3. Can the closure outlive the call it appears in?
        let destination = resolveDestination(node)
        if case .nonEscaping = destination { return }

        let kind = resolveKind(node, destination: destination)
        let loc = location(of: node)

        // An unknown callee or a local variable may or may not escape, and a
        // one-shot API releases the closure after running it: report these,
        // but only as a hint.
        var severity: IssueSeverity?
        switch destination {
        case .unknown, .local, .oneShotCall: severity = .hint
        default: break
        }

        let fix = weakSelfFix(for: node, kind: kind, destination: destination)
        var issue = LeakIssue(
            kind: kind,
            severity: severity,
            filePath: filePath,
            line: loc.line,
            column: loc.column,
            message: kind.displayName,
            codeSnippet: codeLine(at: loc.line),
            detectionTrail: buildTrail(node: node, destination: destination),
            isAutoFixable: !fix.isEmpty
        )
        issue.fixEdits = fix
        issues.append(issue)
    }

    // MARK: - Self Detection

    /// Returns true if the closure captures `self` explicitly or uses it in its body.
    private func closureReferencesSelf(_ node: ClosureExprSyntax) -> Bool {
        hasExplicitSelfCapture(node) || bodyContainsSelf(node.statements)
    }

    /// Returns true if the capture list names `self` (with or without a specifier).
    private func hasExplicitSelfCapture(_ node: ClosureExprSyntax) -> Bool {
        guard let captures = node.signature?.capture?.items else { return false }
        return captures.contains(where: capturesSelf)
    }

    /// True for `self`, `weak self`, `unowned(unsafe) self` and `name = self`.
    ///
    /// Reads the item's tokens instead of its typed children, because the
    /// shape of `ClosureCaptureSyntax` differs between swift-syntax releases
    /// (`expression` up to 600, `name` plus `initializer` from 601).
    private func capturesSelf(_ item: ClosureCaptureSyntax) -> Bool {
        var skipped = Set<SyntaxIdentifier>()
        if let specifier = item.specifier {
            skipped.formUnion(specifier.tokens(viewMode: .sourceAccurate).map(\.id))
        }
        if let comma = item.trailingComma { skipped.insert(comma.id) }

        let tokens = item.tokens(viewMode: .sourceAccurate)
            .filter { !skipped.contains($0.id) }
            .map(\.text)
        return tokens == ["self"] || tokens.suffix(2) == ["=", "self"]
    }

    /// Returns true if any statement in the body references `self`.
    private func bodyContainsSelf(_ statements: CodeBlockItemListSyntax) -> Bool {
        var found = false
        let finder = SelfReferenceFinder { found = true }
        finder.walk(Syntax(statements))
        return found
    }

    // MARK: - Enclosing Type

    /// Returns true if the nearest enclosing type is a struct or enum, so
    /// `self` is a value. An extension counts when it extends a struct or enum
    /// declared in the same file; an extension of any other type is not
    /// resolvable from syntax and is treated as a possible class.
    private func isInsideValueType(_ node: ClosureExprSyntax) -> Bool {
        var ancestor = node.parent
        while let current = ancestor {
            if current.is(StructDeclSyntax.self) || current.is(EnumDeclSyntax.self) {
                return true
            }
            if current.is(ClassDeclSyntax.self) || current.is(ActorDeclSyntax.self)
                || current.is(ProtocolDeclSyntax.self) {
                return false
            }
            if let ext = current.as(ExtensionDeclSyntax.self) {
                return valueTypeNames.contains(ext.extendedType.trimmedDescription)
            }
            ancestor = current.parent
        }
        return false
    }

    // MARK: - Capture Safety

    /// Returns true if the closure has [weak self] or [unowned self].
    private func hasSafeCapture(_ node: ClosureExprSyntax) -> Bool {
        guard let captures = node.signature?.capture?.items else { return false }
        return captures.contains { item in
            let specifier = item.specifier?.specifier.text ?? ""
            let isWeakOrUnowned = specifier == "weak" || specifier == "unowned"
            return isWeakOrUnowned && capturesSelf(item)
        }
    }

    /// Returns true if `self` inside this closure is the weak or unowned
    /// binding of an enclosing closure, so this closure holds no strong reference:
    ///
    ///     queue.async { [weak self] in
    ///         other.async { self?.update() }   // captures the weak `self`
    ///     }
    ///
    /// If the enclosing closure rebinds `self` strongly before this one
    /// (`guard let self`), this closure captures that strong reference and
    /// is still reported.
    private func usesWeakSelfOfEnclosingClosure(_ node: ClosureExprSyntax) -> Bool {
        // A capture list on this closure decides for itself.
        guard !hasExplicitSelfCapture(node) else { return false }

        var ancestor = node.parent
        while let current = ancestor {
            // `self` means something else outside the enclosing type.
            if current.is(ClassDeclSyntax.self) || current.is(StructDeclSyntax.self)
                || current.is(ActorDeclSyntax.self) || current.is(EnumDeclSyntax.self)
                || current.is(ExtensionDeclSyntax.self) {
                return false
            }
            if let closure = current.as(ClosureExprSyntax.self), hasExplicitSelfCapture(closure) {
                // The nearest closure that captures self decides what `self` is here.
                return hasSafeCapture(closure)
                    && !rebindsSelfStrongly(in: closure, before: node)
            }
            ancestor = current.parent
        }
        return false
    }

    /// True if `closure` contains `guard let self` / `if let self` ahead of `node`.
    private func rebindsSelfStrongly(in closure: ClosureExprSyntax, before node: ClosureExprSyntax) -> Bool {
        let finder = SelfRebindingFinder(before: node.position)
        finder.walk(closure.statements)
        return finder.found
    }

    // MARK: - Kind Resolution

    private func resolveKind(_ node: ClosureExprSyntax, destination: Destination) -> IssueKind {
        switch destination {
        case .stored:
            return .storedClosure
        case .collection:
            return .closureInCollection
        case .escapingCall, .oneShotCall, .reactiveOperator, .unknown, .local, .nonEscaping:
            // `[self]` is a deliberate strong capture; no capture list is LC-W002.
            return hasExplicitSelfCapture(node) ? .escapingClosure : .implicitSelf
        }
    }

    // MARK: - Destination Resolution

    /// Classifies the closure by its immediate context only. A closure that
    /// merely sits somewhere inside a stored expression
    /// (`let names = items.map { ... }`) is not stored — its result is.
    private func resolveDestination(_ node: ClosureExprSyntax) -> Destination {
        guard let parent = node.parent else { return .unknown(nil) }

        // var handler: () -> Void = { ... }
        if parent.is(InitializerClauseSyntax.self),
           let binding = parent.parent?.as(PatternBindingSyntax.self) {
            return isProperty(binding) ? .stored : .local
        }

        // handler = { ... } is an unfolded SequenceExprSyntax until operators are folded:
        // the closure must be the element right after the `=`.
        if let elements = parent.as(ExprListSyntax.self),
           parent.parent?.is(SequenceExprSyntax.self) == true {
            let list = Array(elements)
            if let index = list.firstIndex(where: { $0.id == node.id }),
               index > 0,
               list[index - 1].is(AssignmentExprSyntax.self) {
                return .stored
            }
        }

        if let call = parent.as(FunctionCallExprSyntax.self) {
            // { ... }() runs immediately, e.g. `lazy var x: Foo = { ... }()`.
            if call.calledExpression.id == node.id { return .nonEscaping }
            // callbacks.append { ... } / queue.async { ... }
            if call.trailingClosure?.id == node.id { return destination(ofArgumentTo: call) }
        }

        // foo(bar) { ... } second: { ... }
        if parent.is(MultipleTrailingClosureElementSyntax.self),
           let call = parent.parent?.parent?.as(FunctionCallExprSyntax.self) {
            return destination(ofArgumentTo: call)
        }

        // callbacks.append({ ... }) / callbacks.insert({ ... }, at: 0)
        if parent.is(LabeledExprSyntax.self),
           let call = parent.parent?.parent?.as(FunctionCallExprSyntax.self) {
            return destination(ofArgumentTo: call)
        }

        // Returned, wrapped in a tuple, etc. — not resolvable from syntax.
        return .unknown(nil)
    }

    /// True when the binding is a member of a type, not a local variable.
    /// PatternBinding → PatternBindingList → VariableDecl → MemberBlockItem.
    private func isProperty(_ binding: PatternBindingSyntax) -> Bool {
        binding.parent?.parent?.parent?.is(MemberBlockItemSyntax.self) == true
    }

    private func destination(ofArgumentTo call: FunctionCallExprSyntax) -> Destination {
        guard let name = calleeName(of: call) else { return .unknown(nil) }
        if name == "append" || name == "insert" { return .collection }

        let behavior = KnownEscaping.behavior(ofCallee: name)
        if behavior == .escaping {
            return KnownEscaping.oneShot.contains(name) ? .oneShotCall(name) : .escapingCall(name)
        }

        // `map`, `filter` and friends run synchronously on a Sequence but are
        // stored by the subscription on a publisher, as is any other operator.
        if KnownEscaping.isReactiveChain(memberNames: chainMemberNames(around: call)) {
            return .reactiveOperator(name)
        }
        return behavior == .nonEscaping ? .nonEscaping : .unknown(name)
    }

    /// Names of the other members in the call chain that `call` is part of.
    ///
    /// For the `map` call in `$query.debounce(...).map { }.sink { }` this is
    /// `["debounce", "$query", "sink"]`: what the call is made on, then what
    /// is called on its result. The callee itself is left out.
    private func chainMemberNames(around call: FunctionCallExprSyntax) -> [String] {
        var names: [String] = []

        // Upstream: the receiver, through calls, optional chaining and subscripts.
        var receiver = call.calledExpression.as(MemberAccessExprSyntax.self)?.base
        while let current = receiver {
            if let member = current.as(MemberAccessExprSyntax.self) {
                names.append(member.declName.baseName.text)
                receiver = member.base
            } else if let inner = current.as(FunctionCallExprSyntax.self) {
                receiver = inner.calledExpression
            } else if let inner = current.as(SubscriptCallExprSyntax.self) {
                receiver = inner.calledExpression
            } else if let inner = current.as(OptionalChainingExprSyntax.self) {
                receiver = inner.expression
            } else if let inner = current.as(ForceUnwrapExprSyntax.self) {
                receiver = inner.expression
            } else if let reference = current.as(DeclReferenceExprSyntax.self) {
                names.append(reference.baseName.text)
                receiver = nil
            } else {
                receiver = nil
            }
        }

        // Downstream: members called on this call's result.
        var node = Syntax(call)
        while let parent = node.parent {
            if let member = parent.as(MemberAccessExprSyntax.self), member.base?.id == node.id {
                names.append(member.declName.baseName.text)
            } else if let outer = parent.as(FunctionCallExprSyntax.self),
                      outer.calledExpression.id == node.id {
                // The call of the member just recorded.
            } else if parent.is(OptionalChainingExprSyntax.self) || parent.is(ForceUnwrapExprSyntax.self) {
                // Wrapper around the chain so far.
            } else {
                break
            }
            node = parent
        }
        return names
    }

    /// `queue.async` → "async", `Task` → "Task".
    private func calleeName(of call: FunctionCallExprSyntax) -> String? {
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self) {
            return member.declName.baseName.text
        }
        return call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text
    }

    // MARK: - Fix

    /// Edits that make the closure capture `self` weakly and rebind it at the
    /// top of the body, leaving the rest of the body as it was:
    ///
    ///     queue.async { self.update() }
    ///     queue.async { [weak self] in guard let self else { return }; self.update() }
    ///
    /// Returns no edits when the rewrite could change what the code does or
    /// stop it compiling:
    /// - the closure is not passed straight to a known escaping API, so
    ///   stored closures, publisher operators and unknown callees are left alone
    /// - the closure returns a value, which `return` in the guard cannot supply
    /// - a `Task` whose value is used, since the guard changes its result type
    /// - the capture list binds `self` under another name (`[owner = self]`)
    /// - the closure has no `in` and uses `$0`: adding `[weak self] in`
    ///   makes its parameter list explicit, and Swift then rejects `$0`
    private func weakSelfFix(
        for node: ClosureExprSyntax,
        kind: IssueKind,
        destination: Destination
    ) -> [SourceEdit] {
        guard kind == .escapingClosure || kind == .implicitSelf else { return [] }

        let callee: String
        switch destination {
        case .escapingCall(let name), .oneShotCall(let name): callee = name
        default: return []
        }

        guard let firstStatement = node.statements.first else { return [] }
        if returnsValue(node) { return [] }
        if (callee == "Task" || callee == "detached") && !isResultDiscarded(node) { return [] }

        var edits: [SourceEdit] = []

        if let signature = node.signature {
            if let capture = signature.capture {
                // `[self]` or `[self, x]`: make the `self` item weak.
                guard let item = capture.items.first(where: isPlainSelfCapture),
                      let token = item.tokens(viewMode: .sourceAccurate).first(where: { $0.text == "self" })
                else { return [] }
                edits.append(.replace(token, with: "weak self"))
            } else {
                // `{ value in` / `{ @MainActor in`: the capture list goes
                // after any attributes and before the parameters.
                let anchor = signature.parameterClause.map(Syntax.init)
                    ?? signature.effectSpecifiers.map(Syntax.init)
                    ?? signature.returnClause.map(Syntax.init)
                    ?? Syntax(signature.inKeyword)
                edits.append(.insert("[weak self] ", at: anchor.positionAfterSkippingLeadingTrivia))
            }
        } else {
            if usesShorthandArguments(node) { return [] }
            edits.append(.insert(" [weak self] in", at: node.leftBrace.endPositionBeforeTrailingTrivia))
        }

        // The guard goes before the first statement, on its own line when
        // the body is laid out over several lines.
        let guardStatement = "guard let self else { return }"
        let start = firstStatement.positionAfterSkippingLeadingTrivia
        if let indent = lineIndentation(before: firstStatement) {
            edits.append(.insert(guardStatement + "\n" + indent, at: start))
        } else {
            edits.append(.insert(guardStatement + "; ", at: start))
        }
        return edits
    }

    /// `self` with no specifier and no name, as in `[self]` or `[self, x]`.
    private func isPlainSelfCapture(_ item: ClosureCaptureSyntax) -> Bool {
        guard item.specifier == nil else { return false }
        let tokens = item.tokens(viewMode: .sourceAccurate)
            .filter { $0.id != item.trailingComma?.id }
            .map(\.text)
        return tokens == ["self"]
    }

    /// True when the closure declares a non-Void result or returns a value
    /// from its own body (nested closures and functions are not counted).
    private func returnsValue(_ node: ClosureExprSyntax) -> Bool {
        if let returnType = node.signature?.returnClause?.type.trimmedDescription,
           returnType != "Void", returnType != "()" {
            return true
        }
        let finder = ValueReturnFinder()
        finder.walk(node.statements)
        return finder.found
    }

    /// True when the body uses `$0`, `$1`, … (nested closures have their own).
    private func usesShorthandArguments(_ node: ClosureExprSyntax) -> Bool {
        let finder = ShorthandArgumentFinder()
        finder.walk(node.statements)
        return finder.found
    }

    /// True when the call the closure is passed to is a statement on its own,
    /// so nothing reads its result.
    private func isResultDiscarded(_ node: ClosureExprSyntax) -> Bool {
        var ancestor = node.parent
        while let current = ancestor, !current.is(FunctionCallExprSyntax.self) {
            ancestor = current.parent
        }
        return ancestor?.parent?.is(CodeBlockItemSyntax.self) == true
    }

    /// The indentation of the line `statement` starts on, or nil when it
    /// shares a line with the opening `{` or `in`.
    private func lineIndentation(before statement: CodeBlockItemSyntax) -> String? {
        var indent: String?
        var afterComment = false
        for piece in statement.leadingTrivia {
            switch piece {
            case .newlines, .carriageReturns, .carriageReturnLineFeeds:
                indent = ""
                afterComment = false
            case .spaces(let count) where !afterComment:
                indent? += String(repeating: " ", count: count)
            case .tabs(let count) where !afterComment:
                indent? += String(repeating: "\t", count: count)
            default:
                afterComment = true
            }
        }
        return indent
    }

    // MARK: - Helpers

    private func buildTrail(node: ClosureExprSyntax, destination: Destination) -> [TrailStep] {
        let loc = location(of: node)
        let hasCaptureList = node.signature?.capture != nil

        let escapeLabel: String
        let escapeDetail: String
        switch destination {
        case .stored:
            escapeLabel = "Closure is stored"
            escapeDetail = "Initializer of a property or right-hand side of an assignment"
        case .local:
            escapeLabel = "Escape not known"
            escapeDetail = "Assigned to a local variable; reported as a hint"
        case .collection:
            escapeLabel = "Closure is stored"
            escapeDetail = "Argument of append/insert"
        case .escapingCall(let name):
            escapeLabel = "Escaping API"
            escapeDetail = "`\(name)` is listed in KnownEscaping"
        case .oneShotCall(let name):
            escapeLabel = "One-shot API"
            escapeDetail = "`\(name)` runs the closure once and releases it; reported as a hint"
        case .reactiveOperator(let name):
            escapeLabel = "Publisher chain"
            escapeDetail = "`\(name)` is an operator in a Combine chain; the subscription keeps its closure"
        case .unknown(let name):
            escapeLabel = "Escape not known"
            escapeDetail = name.map { "`\($0)` is not in KnownEscaping; reported as a hint" }
                ?? "Closure is not a direct call argument; reported as a hint"
        case .nonEscaping:
            escapeLabel = "Non-escaping"
            escapeDetail = "Closure runs before the call returns"
        }

        return [
            TrailStep(step: 1, label: "Parsed file",
                      detail: "SwiftSyntax → AST"),
            TrailStep(step: 2, label: "ClosureVisitor matched",
                      detail: "ClosureExprSyntax at \(loc.line):\(loc.column)"),
            TrailStep(step: 3, label: escapeLabel, detail: escapeDetail),
            TrailStep(step: 4, label: "Capture is strong",
                      detail: hasCaptureList
                          ? "Capture list has no [weak self] / [unowned self]"
                          : "No capture list"),
            TrailStep(step: 5, label: "self used in closure",
                      detail: "`self` appears in the capture list or body")
        ]
    }
}

// MARK: - Value Type Name Collector

/// Collects the names of every struct and enum declared in a file.
private final class ValueTypeNameCollector: SyntaxVisitor {
    private(set) var names: Set<String> = []

    init() {
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        names.insert(node.name.text)
        return .visitChildren
    }

    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        names.insert(node.name.text)
        return .visitChildren
    }
}

// MARK: - Value Return Finder

/// Finds `return <value>` in a closure body, skipping nested closures and
/// functions, whose returns belong to them.
private final class ValueReturnFinder: SyntaxVisitor {
    private(set) var found = false

    init() {
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
        if node.expression != nil { found = true }
        return .skipChildren
    }

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: AccessorBlockSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

// MARK: - Shorthand Argument Finder

/// Finds `$0`, `$1`, … in a closure body, skipping nested closures, whose
/// shorthand arguments are their own.
private final class ShorthandArgumentFinder: SyntaxVisitor {
    private(set) var found = false

    init() {
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        let name = node.baseName.text
        if name.hasPrefix("$"), name.count > 1, name.dropFirst().allSatisfy(\.isNumber) {
            found = true
        }
        return .skipChildren
    }

    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

// MARK: - Self Rebinding Finder

/// Finds `guard let self` / `if let self = self` that starts before a position.
private final class SelfRebindingFinder: SyntaxVisitor {
    private(set) var found = false
    private let limit: AbsolutePosition

    init(before limit: AbsolutePosition) {
        self.limit = limit
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: OptionalBindingConditionSyntax) -> SyntaxVisitorContinueKind {
        if node.position < limit,
           node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == "self" {
            found = true
        }
        return .visitChildren
    }
}

// MARK: - Self Reference Finder

/// Walks a syntax tree and calls a callback when `self` is referenced.
private final class SelfReferenceFinder: SyntaxVisitor {
    private let onFound: () -> Void

    init(onFound: @escaping () -> Void) {
        self.onFound = onFound
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        if node.baseName.text == "self" { onFound() }
        return .visitChildren
    }
}
