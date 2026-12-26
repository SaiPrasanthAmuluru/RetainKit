//
//  TimerVisitor.swift
//  retainkit
//
//  Created by Sai Prasanth Amuluru on 25/09/26.
//

import SwiftSyntax

/// Visits class declarations and flags Timer or NotificationCenter
/// registrations that the same class never cleans up.
///
/// Each class is judged on its own members: calls inside a nested class
/// belong to that nested class, not to the one enclosing it.
///
/// A timer counts as cleaned up when `invalidate()` is called on the
/// property or variable that holds it (or one assigned from it), on the timer
/// passed to its own block, or on a receiver RetainKit cannot trace, such as
/// a method's parameter, which might be any timer.
final class TimerVisitor: SyntaxVisitor, SourceLocating {

    // MARK: - Output
    private(set) var issues: [LeakIssue] = []

    // MARK: - Context
    let context: SourceContext

    init(context: SourceContext) {
        self.context = context
        super.init(viewMode: .sourceAccurate)
    }

    convenience init(filePath: String, source: String) {
        self.init(context: SourceContext(filePath: filePath, source: source))
    }

    // MARK: - Visitor

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        checkClass(node)
        // Nested classes are visited here and checked separately.
        return .visitChildren
    }

    // MARK: - Detection Logic

    private func checkClass(_ node: ClassDeclSyntax) {
        let members = ClassMemberCollector()
        members.walk(node.memberBlock)

        checkTimers(members)
        checkObservers(members)
    }

    /// Where a new timer is kept, which decides which `invalidate()` stops it.
    private enum TimerHolder {
        /// Assigned to this property or variable.
        case variable(Variable)
        /// Not kept: `_ = Timer...` or a bare call. Only the timer's own
        /// block or selector can stop it, through its timer parameter.
        case discarded
        /// Returned, or passed somewhere RetainKit cannot follow, e.g.
        /// `timers.append(...)`.
        case unknown
    }

    private func checkTimers(_ members: ClassMemberCollector) {
        let timerCalls = members.calls.filter(isTimerCreation)
        guard !timerCalls.isEmpty else { return }

        let holders = timerCalls.map { holder(of: $0, members: members) }
        let blockTimers = timerCalls.map(blockParameters)

        // A receiver that leads to no property or timer of this class (a
        // parameter, a call result) might be any timer, so it counts for all.
        var traceable = Set(members.propertyNames.map(Variable.property))
        for case .variable(let variable) in holders { traceable.insert(variable) }

        var invalidated = Set<Variable>()
        for call in members.calls where memberName(of: call) == "invalidate" && call.arguments.isEmpty {
            guard let receiver = call.calledExpression.as(MemberAccessExprSyntax.self)?.base,
                  let variable = Variable.resolve(receiver) else { return }
            if !blockTimers.contains(where: { $0.contains(variable) }) {
                guard variable.kind != .parameter,
                      !traceable.isDisjoint(with: members.aliases(of: variable)) else { return }
            }
            invalidated.insert(variable)
        }

        for (index, call) in timerCalls.enumerated() {
            // `{ timer in timer.invalidate() }`: the timer's own block stops it.
            if !invalidated.isDisjoint(with: blockTimers[index]) { continue }
            let holder = holders[index]
            switch holder {
            case .variable(let variable):
                // `self.timer = t` makes `timer.invalidate()` stop `t` too.
                if !invalidated.isDisjoint(with: members.aliases(of: variable)) { continue }
            case .unknown:
                if !invalidated.isEmpty { continue }
            case .discarded:
                break
            }

            let retainsTarget = hasArgument(labeled: "target", in: call)
            let loc = location(of: call)
            issues.append(LeakIssue(
                kind: .uninvalidatedTimer,
                filePath: filePath,
                line: loc.line,
                column: loc.column,
                message: IssueKind.uninvalidatedTimer.displayName,
                codeSnippet: codeLine(at: loc.line),
                suggestion: retainsTarget
                    ? "Call invalidate() from a teardown method such as viewWillDisappear or stop(). "
                      + "The run loop retains the timer's target, so deinit is never reached while it is scheduled"
                    : nil,
                detectionTrail: buildTimerTrail(
                    line: loc.line, retainsTarget: retainsTarget, holder: holder
                )
            ))
        }
    }

    private func checkObservers(_ members: ClassMemberCollector) {
        let calls = members.calls
        let removals = calls.filter {
            memberName(of: $0) == "removeObserver"
                && (isNotificationCenterCall($0, members: members) || mayRemoveFromCenter($0, members: members))
        }
        // removeObserver(self) only removes selector-based registrations.
        let removesSelf  = removals.contains { firstArgument(of: $0) == "self" }
        // Block-based registrations are removed by passing the returned token.
        let removesToken = removals.contains { firstArgument(of: $0) != "self" }

        for call in calls where memberName(of: call) == "addObserver"
            && isNotificationCenterCall(call, members: members) {
            let isBlockBased = hasArgument(labeled: "forName", in: call)
            let hasCleanup = isBlockBased ? removesToken : removesSelf
            guard !hasCleanup else { continue }

            let loc = location(of: call)
            issues.append(LeakIssue(
                kind: .unremovedObserver,
                filePath: filePath,
                line: loc.line,
                column: loc.column,
                message: IssueKind.unremovedObserver.displayName,
                codeSnippet: codeLine(at: loc.line),
                suggestion: isBlockBased
                    ? "Keep the token returned by addObserver(forName:object:queue:using:) "
                      + "and pass it to removeObserver(_:)"
                    : nil,
                detectionTrail: buildObserverTrail(line: loc.line, isBlockBased: isBlockBased)
            ))
        }
    }

    // MARK: - Matching

    /// Where the timer created by `call` is kept.
    private func holder(of call: FunctionCallExprSyntax, members: ClassMemberCollector) -> TimerHolder {
        guard let parent = call.parent else { return .unknown }

        // let timer = Timer... / var timer = Timer...
        if let binding = parent.parent?.as(PatternBindingSyntax.self), parent.is(InitializerClauseSyntax.self) {
            if let variable = ClassMemberCollector.variable(declaredBy: binding) {
                return holder(keptIn: variable, members: members)
            }
            return binding.pattern.is(WildcardPatternSyntax.self) ? .discarded : .unknown
        }

        // timer = Timer... / self.timer = Timer... / _ = Timer...
        if let sequence = parent.parent?.as(SequenceExprSyntax.self),
           let (target, _) = ClassMemberCollector.assignment(in: sequence) {
            if target.is(DiscardAssignmentExprSyntax.self) { return .discarded }
            return Variable.resolve(target).map { holder(keptIn: $0, members: members) } ?? .unknown
        }

        // Timer.scheduledTimer(...) as a statement of its own.
        if let item = parent.as(CodeBlockItemSyntax.self), !isReturnedValue(item) { return .discarded }

        return .unknown
    }

    /// A timer that is returned or passed on, or one assigned to an
    /// `inout` parameter, can be stopped elsewhere.
    private func holder(keptIn variable: Variable, members: ClassMemberCollector) -> TimerHolder {
        let leaves = variable.kind == .parameter
            || !members.passedOn.isDisjoint(with: members.aliases(of: variable))
        return leaves ? .unknown : .variable(variable)
    }

    /// The parameters that hold the new timer inside the blocks given to it.
    private func blockParameters(of call: FunctionCallExprSyntax) -> Set<Variable> {
        let closures = call.arguments.compactMap { $0.expression.as(ClosureExprSyntax.self) }
            + [call.trailingClosure].compactMap { $0 }
        return Set(closures.map(Variable.firstParameter))
    }

    /// True when `item` is the implicit result of a function, getter or
    /// closure, or of an `if` or `switch` used as a value. A closure with no
    /// written return type may return its value, so it counts.
    private func isReturnedValue(_ item: CodeBlockItemSyntax) -> Bool {
        guard let list = item.parent?.as(CodeBlockItemListSyntax.self), list.count == 1,
              let owner = list.parent else { return false }

        if let closure = owner.as(ClosureExprSyntax.self) {
            return closure.signature?.returnClause.map(returnsValue) ?? true
        }
        // var timer: Timer { Timer... }
        if owner.is(AccessorBlockSyntax.self) { return true }
        if owner.is(SwitchCaseSyntax.self) {
            return owner.parent?.parent.map(isUsedAsValue) ?? false
        }
        guard owner.is(CodeBlockSyntax.self), let parent = owner.parent else { return false }
        if let function = parent.as(FunctionDeclSyntax.self) {
            return function.signature.returnClause.map(returnsValue) ?? false
        }
        if let accessor = parent.as(AccessorDeclSyntax.self) {
            return accessor.accessorSpecifier.text == "get"
        }
        return parent.is(IfExprSyntax.self) && isUsedAsValue(parent)
    }

    /// Whether an `if` or `switch` is an expression rather than a statement.
    private func isUsedAsValue(_ conditional: Syntax) -> Bool {
        guard let parent = conditional.parent else { return false }
        // else if
        if parent.is(IfExprSyntax.self) { return isUsedAsValue(parent) }
        let statement = parent.is(ExpressionStmtSyntax.self) ? parent.parent : parent
        return statement?.as(CodeBlockItemSyntax.self).map(isReturnedValue) ?? true
    }

    private func returnsValue(_ clause: ReturnClauseSyntax) -> Bool {
        !["Void", "()"].contains(clause.type.trimmedDescription)
    }

    /// `foo.bar()` → "bar". Nil when the callee is not a member access.
    private func memberName(of call: FunctionCallExprSyntax) -> String? {
        call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
    }

    /// `Timer.scheduledTimer(...)`, `Timer(...)` or `Timer.init(...)`.
    private func isTimerCreation(_ call: FunctionCallExprSyntax) -> Bool {
        if let reference = call.calledExpression.as(DeclReferenceExprSyntax.self) {
            return reference.baseName.text == "Timer"
        }
        guard let member = call.calledExpression.as(MemberAccessExprSyntax.self),
              member.base?.trimmedDescription == "Timer" else { return false }
        let name = member.declName.baseName.text
        return name == "scheduledTimer" || name == "init"
    }

    /// True when the receiver is a NotificationCenter: spelled as one
    /// (`NotificationCenter.default`), or a property, variable or parameter
    /// declared as one (`center`, `self.notificationCenter`). This keeps KVO's
    /// `addObserver(_:forKeyPath:)` and unrelated `removeObserver` calls out
    /// of the rule.
    private func isNotificationCenterCall(
        _ call: FunctionCallExprSyntax, members: ClassMemberCollector
    ) -> Bool {
        guard let base = call.calledExpression.as(MemberAccessExprSyntax.self)?.base else {
            return false
        }
        if base.trimmedDescription.hasPrefix("NotificationCenter") { return true }
        guard let variable = Variable.resolve(base) else { return false }
        return !members.notificationCenters.isDisjoint(with: members.aliases(of: variable))
    }

    /// True for a removal on a receiver that cannot be traced, such as
    /// `strongSelf.center` or a renamed capture, which might be any center.
    /// KVO removals carry a key path and never count.
    private func mayRemoveFromCenter(_ call: FunctionCallExprSyntax, members: ClassMemberCollector) -> Bool {
        guard !hasArgument(labeled: "forKeyPath", in: call),
              let base = call.calledExpression.as(MemberAccessExprSyntax.self)?.base else { return false }
        guard let variable = Variable.resolve(base) else { return true }
        return variable.kind == .property && !members.propertyNames.contains(variable.name)
    }

    private func hasArgument(labeled label: String, in call: FunctionCallExprSyntax) -> Bool {
        call.arguments.contains { $0.label?.text == label }
    }

    private func firstArgument(of call: FunctionCallExprSyntax) -> String? {
        call.arguments.first?.expression.trimmedDescription
    }

    // MARK: - Helpers

    private func buildTimerTrail(line: Int, retainsTarget: Bool, holder: TimerHolder) -> [TrailStep] {
        let missing: String
        switch holder {
        case .variable(let variable): missing = "No invalidate() call on `\(variable.name)` in the class"
        case .discarded: missing = "The timer is not kept, and nothing in the class can invalidate it"
        case .unknown: missing = "No invalidate() call in the class"
        }
        return [
            TrailStep(step: 1, label: "Parsed file",
                      detail: "SwiftSyntax → AST"),
            TrailStep(step: 2, label: "TimerVisitor matched",
                      detail: "Timer created at line \(line)"),
            TrailStep(step: 3, label: retainsTarget ? "Target-based timer" : "Block-based timer",
                      detail: retainsTarget
                          ? "The run loop retains the target until the timer is invalidated"
                          : "The timer keeps firing until it is invalidated"),
            TrailStep(step: 4, label: "Cleanup check",
                      detail: "Searched every method of the class, nested classes excluded"),
            TrailStep(step: 5, label: "No cleanup found", detail: missing)
        ]
    }

    private func buildObserverTrail(line: Int, isBlockBased: Bool) -> [TrailStep] {
        [
            TrailStep(step: 1, label: "Parsed file",
                      detail: "SwiftSyntax → AST"),
            TrailStep(step: 2, label: "TimerVisitor matched",
                      detail: "NotificationCenter addObserver at line \(line)"),
            TrailStep(step: 3, label: isBlockBased ? "Block-based observer" : "Selector-based observer",
                      detail: isBlockBased
                          ? "Registration returns a token that must be removed"
                          : "self registered with NotificationCenter"),
            TrailStep(step: 4, label: "Cleanup check",
                      detail: "Searched every method of the class, nested classes excluded"),
            TrailStep(step: 5, label: "No cleanup found",
                      detail: isBlockBased
                          ? "No NotificationCenter removeObserver(token) call in the class"
                          : "No NotificationCenter removeObserver(self) call in the class")
        ]
    }
}

// MARK: - Class Member Collector

/// Collects what the timer and observer rules need from one class body,
/// without descending into nested classes.
private final class ClassMemberCollector: SyntaxVisitor {
    /// Every function call.
    private(set) var calls: [FunctionCallExprSyntax] = []
    /// Stored and computed properties declared directly in the class.
    private(set) var propertyNames: Set<String> = []
    /// Properties, variables and parameters declared as a NotificationCenter.
    private(set) var notificationCenters: Set<Variable> = []
    /// `a = b` between variables, in both directions.
    private var links: [Variable: Set<Variable>] = [:]
    /// Every use of a bare name or `self.name` that returns it, passes it as
    /// an argument or stores it somewhere that is not a variable of its own.
    private var passingUses: [ExprSyntax] = []
    /// The variables in `passingUses`. Only needed when the class has a timer.
    private(set) lazy var passedOn = Set(passingUses.compactMap { Variable.resolve($0) })

    init() {
        super.init(viewMode: .sourceAccurate)
    }

    /// `variable` and every variable assigned to or from it, transitively.
    func aliases(of variable: Variable) -> Set<Variable> {
        var found: Set<Variable> = [variable]
        var pending = [variable]
        while let next = pending.popLast() {
            for alias in links[next, default: []] where found.insert(alias).inserted {
                pending.append(alias)
            }
        }
        return found
    }

    // MARK: - Visitor

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        calls.append(node)
        return .visitChildren
    }

    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        .skipChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        // In `a.b`, `b` is a member of `a`, not a name in scope.
        if node.parent?.as(MemberAccessExprSyntax.self)?.declName.id != node.id {
            recordUse(ExprSyntax(node))
        }
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        recordUse(ExprSyntax(node))
        return .visitChildren
    }

    private func recordUse(_ expression: ExprSyntax) {
        if !Self.staysInVariable(expression) { passingUses.append(expression) }
    }

    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        guard let variable = Self.variable(declaredBy: node) else { return .visitChildren }
        if variable.kind == .property { propertyNames.insert(variable.name) }
        if Self.isNotificationCenter(type: node.typeAnnotation?.type)
            || node.initializer?.value.trimmedDescription.hasPrefix("NotificationCenter") == true {
            notificationCenters.insert(variable)
        }
        if let value = node.initializer?.value { link(variable, Variable.resolve(value)) }
        return .visitChildren
    }

    override func visit(_ node: OptionalBindingConditionSyntax) -> SyntaxVisitorContinueKind {
        guard let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else {
            return .visitChildren
        }
        // `if let timer` is short for `if let timer = timer`.
        let source = node.initializer.map { Variable.resolve($0.value) }
            ?? Variable.lookup(name, from: node.pattern)
        link(.local(name, declaredBy: node), source)
        return .visitChildren
    }

    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
        if Self.isNotificationCenter(type: node.type) {
            let name = (node.secondName ?? node.firstName).text
            notificationCenters.insert(.parameter(name, declaredBy: node))
        }
        return .visitChildren
    }

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        if let (target, value) = Self.assignment(in: node), let variable = Variable.resolve(target) {
            link(variable, Variable.resolve(value))
        }
        return .visitChildren
    }

    override func visit(_ node: ClosureParameterSyntax) -> SyntaxVisitorContinueKind {
        if Self.isNotificationCenter(type: node.type) {
            let name = (node.secondName ?? node.firstName).text
            notificationCenters.insert(.parameter(name, declaredBy: node))
        }
        return .visitChildren
    }

    private func link(_ a: Variable, _ b: Variable?) {
        guard let b, a != b else { return }
        links[a, default: []].insert(b)
        links[b, default: []].insert(a)
    }

    // MARK: - Matching

    /// The property or local variable `binding` declares. Nil for a tuple or `_`.
    static func variable(declaredBy binding: PatternBindingSyntax) -> Variable? {
        guard let name = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { return nil }
        // PatternBinding → PatternBindingList → VariableDecl → MemberBlockItem
        let isMember = binding.parent?.parent?.parent?.is(MemberBlockItemSyntax.self) == true
        return isMember ? .property(name) : .local(name, declaredBy: binding)
    }

    /// The two sides of `a = b`, an unfolded sequence: [a, =, b].
    static func assignment(in sequence: SequenceExprSyntax) -> (target: ExprSyntax, value: ExprSyntax)? {
        let elements = Array(sequence.elements)
        guard elements.count == 3, elements[1].is(AssignmentExprSyntax.self) else { return nil }
        return (elements[0], elements[2])
    }

    /// True when a use of a variable neither returns nor passes on its value:
    /// `t.fire()`, `t == nil`, `t = x`, `x = t`, `let x = t` or
    /// `runLoop.add(t, forMode:)`.
    private static func staysInVariable(_ use: ExprSyntax) -> Bool {
        var node = Syntax(use)
        while let parent = node.parent,
              parent.is(OptionalChainingExprSyntax.self) || parent.is(ForceUnwrapExprSyntax.self) {
            node = parent
        }
        guard let parent = node.parent else { return false }

        if parent.is(MemberAccessExprSyntax.self) { return true }
        if parent.is(InitializerClauseSyntax.self), let owner = parent.parent {
            return owner.is(OptionalBindingConditionSyntax.self)
                || owner.as(PatternBindingSyntax.self).flatMap(variable(declaredBy:)) != nil
        }
        if let sequence = parent.parent?.as(SequenceExprSyntax.self),
           let (target, _) = assignment(in: sequence) {
            return Variable.resolve(target) != nil || target.is(DiscardAssignmentExprSyntax.self)
        }
        if let elements = parent.as(ExprListSyntax.self) {
            return isCompared(node, in: Array(elements))
        }
        if parent.is(LabeledExprSyntax.self),
           let call = parent.parent?.parent?.as(FunctionCallExprSyntax.self) {
            return call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "add"
                && call.arguments.contains { $0.label?.text == "forMode" }
        }
        return false
    }

    /// True when `node` is next to `==`, `!=`, `===` or `!==`.
    private static func isCompared(_ node: Syntax, in elements: [ExprSyntax]) -> Bool {
        guard let index = elements.firstIndex(where: { $0.id == node.id }) else { return false }
        return [index - 1, index + 1].filter(elements.indices.contains).contains {
            let comparison = elements[$0].as(BinaryOperatorExprSyntax.self)?.operator.text
            return ["==", "!=", "===", "!=="].contains(comparison)
        }
    }

    /// `NotificationCenter`, `NotificationCenter?` or `NotificationCenter!`.
    private static func isNotificationCenter(type: TypeSyntax?) -> Bool {
        guard var text = type?.trimmedDescription else { return false }
        if text.hasSuffix("?") || text.hasSuffix("!") { text.removeLast() }
        return text == "NotificationCenter"
    }
}
