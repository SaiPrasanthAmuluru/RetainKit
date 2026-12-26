//
//  retainkitTests.swift
//  RetainKitTests
//
//  Created by Sai Prasanth Amuluru on 25/09/26.
//

import XCTest
import ArgumentParser
import SwiftParser
import SwiftSyntax
@testable import RetainKitCore
@testable import retainkit

final class RetainKitTests: XCTestCase {

    // MARK: - Helpers

    private func parse(_ source: String) -> SourceFileSyntax {
        Parser.parse(source: source)
    }

    // MARK: - IssueSeverity Tests

    func testSeverityOrdering() {
        XCTAssertLessThan(IssueSeverity.error, IssueSeverity.warning)
        XCTAssertLessThan(IssueSeverity.warning, IssueSeverity.hint)
    }

    func testSeveritySortedArray() {
        let unsorted: [IssueSeverity] = [.hint, .error, .warning]
        XCTAssertEqual(unsorted.sorted(), [.error, .warning, .hint])
    }

    // MARK: - IssueKind Tests

    func testAllKindsHaveDisplayName() {
        for kind in IssueKind.allCases {
            XCTAssertFalse(kind.displayName.isEmpty, "\(kind.rawValue) has empty displayName")
        }
    }

    func testAllKindsHaveSuggestion() {
        for kind in IssueKind.allCases {
            XCTAssertFalse(kind.suggestion.isEmpty, "\(kind.rawValue) has empty suggestion")
        }
    }

    func testDefaultSeverities() {
        XCTAssertEqual(IssueKind.escapingClosure.defaultSeverity,     .error)
        XCTAssertEqual(IssueKind.storedClosure.defaultSeverity,       .error)
        XCTAssertEqual(IssueKind.uninvalidatedTimer.defaultSeverity,  .error)
        XCTAssertEqual(IssueKind.referenceCycle.defaultSeverity,      .error)
        XCTAssertEqual(IssueKind.implicitSelf.defaultSeverity,        .warning)
        XCTAssertEqual(IssueKind.unremovedObserver.defaultSeverity,   .warning)
        XCTAssertEqual(IssueKind.strongDelegate.defaultSeverity,      .warning)
        XCTAssertEqual(IssueKind.closureInCollection.defaultSeverity, .warning)
    }

    // MARK: - LeakIssue Hashable / Deduplication Tests

    func testLeakIssueDeduplication() {
        let a = LeakIssue(kind: .escapingClosure, filePath: "Foo.swift",
                          line: 10, column: 5,
                          message: "msg", codeSnippet: "code")
        let b = LeakIssue(kind: .escapingClosure, filePath: "Foo.swift",
                          line: 10, column: 5,
                          message: "different message", codeSnippet: "different code")
        XCTAssertEqual(Set([a, b]).count, 1,
                       "Same kind + file + line + column must deduplicate")
    }

    func testLeakIssuesDifferentLinesAreDistinct() {
        let a = LeakIssue(kind: .escapingClosure, filePath: "Foo.swift",
                          line: 10, column: 5, message: "m", codeSnippet: "c")
        let b = LeakIssue(kind: .escapingClosure, filePath: "Foo.swift",
                          line: 11, column: 5, message: "m", codeSnippet: "c")
        XCTAssertEqual(Set([a, b]).count, 2)
    }

    func testLeakIssueUsesCustomSeverityOverDefault() {
        let issue = LeakIssue(kind: .escapingClosure, severity: .hint,
                              filePath: "Foo.swift", line: 1, column: 1,
                              message: "m", codeSnippet: "c")
        XCTAssertEqual(issue.severity, .hint)
    }

    // MARK: - ClosureVisitor Tests

    func testClosureVisitor_detectsImplicitSelf() {
        let source = """
        class Foo {
            func bar() {
                DispatchQueue.main.async {
                    self.update()
                }
            }
            func update() {}
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.isEmpty,
                       "Should detect implicit self capture")
        XCTAssertEqual(visitor.issues.first?.kind, .implicitSelf)
    }

    func testClosureVisitor_skipsWeakSelf() {
        let source = """
        class Foo {
            func bar() {
                DispatchQueue.main.async { [weak self] in
                    self?.update()
                }
            }
            func update() {}
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertTrue(visitor.issues.isEmpty,
                      "[weak self] should not be flagged")
    }

    func testClosureVisitor_skipsUnownedSelf() {
        let source = """
        class Foo {
            func bar() {
                DispatchQueue.main.async { [unowned self] in
                    self.update()
                }
            }
            func update() {}
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertTrue(visitor.issues.isEmpty,
                      "[unowned self] should not be flagged")
    }

    func testClosureVisitor_detectsStoredClosure() {
        let source = """
        class Foo {
            var handler: (() -> Void)?
            func setup() {
                handler = { self.update() }
            }
            func update() {}
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.isEmpty,
                       "Stored closure capturing self should be flagged")
        XCTAssertEqual(visitor.issues.first?.kind, .storedClosure)
    }

    func testClosureVisitor_detectsClosureAppendedToArray() {
        let source = """
        class Foo {
            var callbacks: [() -> Void] = []
            func add() {
                callbacks.append { self.update() }
            }
            func update() {}
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.isEmpty,
                       "Closure appended to array capturing self should be flagged")
        XCTAssertEqual(visitor.issues.first?.kind, .closureInCollection)
    }

    func testClosureVisitor_storedPropertyInitializerIsStored() {
        let source = """
        class Foo {
            var y = 0
            lazy var h: () -> Void = { self.y += 1 }
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertEqual(visitor.issues.map(\.kind), [.storedClosure])
    }

    func testClosureVisitor_closureInsideBindingInitializerIsNotStored() {
        let source = """
        class Foo {
            var items: [Int] = []
            func bar() {
                let names = items.map { self.format($0) }
                _ = names
            }
            func format(_ i: Int) -> String { "\\(i)" }
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertTrue(visitor.issues.isEmpty,
                      "map is non-escaping: binding its result stores no closure")
    }

    func testClosureVisitor_closureInsideAssignmentIsNotStored() {
        let source = """
        class Foo {
            var items: [Int] = []
            var total = 0
            func bar() {
                total = items.reduce(0) { $0 + self.weight($1) }
            }
            func weight(_ i: Int) -> Int { i }
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.contains { $0.kind == .storedClosure })
    }

    func testClosureVisitor_closureNestedInAppendArgumentIsNotStored() {
        let source = """
        class Foo {
            var items: [Int] = []
            var all: [[Int]] = []
            var x = 1
            func bar() {
                all.append(items.map { $0 * self.x })
            }
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.contains { $0.kind == .storedClosure })
    }

    func testClosureVisitor_closurePassedAsInsertArgumentIsInCollection() {
        let source = """
        class Foo {
            var callbacks: [() -> Void] = []
            func add() {
                callbacks.insert({ self.update() }, at: 0)
            }
            func update() {}
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertEqual(visitor.issues.map(\.kind), [.closureInCollection])
    }

    func testClosureVisitor_doesNotFlagClosureWithoutSelf() {
        let source = """
        class Foo {
            func bar() {
                [1, 2, 3].forEach { item in
                    print(item)
                }
            }
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertTrue(visitor.issues.isEmpty,
                      "Closure without self reference should not be flagged")
    }

    func testClosureVisitor_issueContainsDetectionTrail() {
        let source = """
        class Foo {
            func bar() {
                DispatchQueue.main.async {
                    self.update()
                }
            }
            func update() {}
        }
        """
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertEqual(visitor.issues.first?.detectionTrail.count, 5,
                       "Should have 5 trail steps")
    }

    // MARK: - TimerVisitor Tests

    func testTimerVisitor_detectsMissingInvalidate() {
        let source = """
        class Foo {
            var timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
        }
        """
        let visitor = TimerVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.isEmpty,
                       "Timer without invalidate should be flagged")
        XCTAssertEqual(visitor.issues.first?.kind, .uninvalidatedTimer)
    }

    func testTimerVisitor_skipsWhenDeinitInvalidates() {
        let source = """
        class Foo {
            var timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            deinit { timer?.invalidate() }
        }
        """
        let visitor = TimerVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertTrue(visitor.issues.isEmpty,
                      "Timer with invalidate in deinit should not be flagged")
    }

    func testTimerVisitor_detectsMissingRemoveObserver() {
        let source = """
        class Foo {
            func setup() {
                NotificationCenter.default.addObserver(self,
                    selector: #selector(handle),
                    name: NSNotification.Name("test"),
                    object: nil)
            }
            @objc func handle() {}
        }
        """
        let visitor = TimerVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.isEmpty,
                       "Observer without removeObserver should be flagged")
        XCTAssertEqual(visitor.issues.first?.kind, .unremovedObserver)
    }

    func testTimerVisitor_skipsWhenObserverRemoved() {
        let source = """
        class Foo {
            func setup() {
                NotificationCenter.default.addObserver(self,
                    selector: #selector(handle),
                    name: NSNotification.Name("test"),
                    object: nil)
            }
            @objc func handle() {}
            deinit { NotificationCenter.default.removeObserver(self) }
        }
        """
        let visitor = TimerVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertTrue(visitor.issues.isEmpty,
                      "Observer removed in deinit should not be flagged")
    }

    // MARK: - PropertyVisitor Tests

    func testPropertyVisitor_detectsStrongDelegate() {
        let source = """
        class Foo {
            func setup(tableView: UITableView) {
                tableView.delegate = self
            }
        }
        """
        let visitor = PropertyVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.isEmpty,
                       "delegate = self should be flagged")
        XCTAssertEqual(visitor.issues.first?.kind, .strongDelegate)
    }

    func testPropertyVisitor_detectsStrongDataSource() {
        let source = """
        class Foo {
            func setup(tableView: UITableView) {
                tableView.dataSource = self
            }
        }
        """
        let visitor = PropertyVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertFalse(visitor.issues.isEmpty,
                       "dataSource = self should be flagged")
    }

    func testPropertyVisitor_doesNotFlagNonDelegateAssignment() {
        let source = """
        class Foo {
            var name: String = ""
            func setup() {
                name = "RetainKit"
            }
        }
        """
        let visitor = PropertyVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        XCTAssertTrue(visitor.issues.isEmpty,
                      "Non-delegate assignment should not be flagged")
    }

    // MARK: - ReferenceGraph Tests

    func testReferenceGraph_detectsTwoNodeCycle() {
        let source = """
        class A {
            var b: B?
        }
        class B {
            var a: A?
        }
        """
        let graph = ReferenceGraph(filePath: "Foo.swift", source: source)
        graph.walk(parse(source))
        graph.detectCycles()
        XCTAssertFalse(graph.issues.isEmpty,
                       "A → B → A should be detected as a cycle")
        XCTAssertEqual(graph.issues.first?.kind, .referenceCycle)
    }

    func testReferenceGraph_detectsThreeNodeCycle() {
        let source = """
        class A { var b: B? }
        class B { var c: C? }
        class C { var a: A? }
        """
        let graph = ReferenceGraph(filePath: "Foo.swift", source: source)
        graph.walk(parse(source))
        graph.detectCycles()
        XCTAssertFalse(graph.issues.isEmpty,
                       "A → B → C → A should be detected")
    }

    func testReferenceGraph_skipsWeakProperties() {
        let source = """
        class A {
            var b: B?
        }
        class B {
            weak var a: A?
        }
        """
        let graph = ReferenceGraph(filePath: "Foo.swift", source: source)
        graph.walk(parse(source))
        graph.detectCycles()
        XCTAssertTrue(graph.issues.isEmpty,
                      "Weak back-reference should break the cycle — no issue")
    }

    func testReferenceGraph_cycleIssueContainsSuggestion() {
        let source = """
        class A { var b: B? }
        class B { var a: A? }
        """
        let graph = ReferenceGraph(filePath: "Foo.swift", source: source)
        graph.walk(parse(source))
        graph.detectCycles()
        XCTAssertFalse(graph.issues.first?.suggestion.isEmpty ?? true,
                       "Cycle issue should include a fix suggestion")
    }

    // MARK: - DetectionEngine Integration Tests

    func testEngine_returnsNoIssuesForCleanCode() {
        let source = """
        class Foo {
            var timer: Timer?
            func bar() {
                DispatchQueue.main.async { [weak self] in
                    self?.update()
                }
            }
            func update() {}
            deinit { timer?.invalidate() }
        }
        """
        let result = DetectionEngine().analyze(filePath: "Foo.swift", source: source)
        XCTAssertTrue(result.issues.isEmpty)
    }

    func testEngine_detectsMultipleIssuesInOneFile() {
        let source = """
        class Foo {
            var timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            func bar() {
                DispatchQueue.main.async {
                    self.update()
                }
            }
            func update() {}
        }
        """
        let result = DetectionEngine().analyze(filePath: "Foo.swift", source: source)
        XCTAssertGreaterThanOrEqual(result.issues.count, 2,
                                    "Should detect timer leak + closure leak")
    }

    func testEngine_issuesSortedBySeverityThenLine() {
        let source = """
        class Foo {
            var timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            func bar() {
                DispatchQueue.main.async {
                    self.update()
                }
            }
            func update() {}
        }
        """
        let result = DetectionEngine().analyze(filePath: "Foo.swift", source: source)
        let severities = result.issues.map { $0.severity }
        XCTAssertEqual(severities, severities.sorted(),
                       "Issues should be sorted by severity")
    }

    func testEngine_deduplicatesDuplicateIssues() {
        let context = SourceContext(filePath: "Foo.swift", source: "class Foo {}\n")
        let issue = LeakIssue(kind: .escapingClosure, filePath: "Foo.swift",
                              line: 1, column: 1, message: "m", codeSnippet: "")
        let other = LeakIssue(kind: .escapingClosure, filePath: "Foo.swift",
                              line: 2, column: 1, message: "m", codeSnippet: "")
        let result = DetectionEngine.finalize([issue, other, issue], context: context)
        XCTAssertEqual(result.map(\.line), [1, 2],
                       "The same issue reported twice should appear once")
    }

    func testEngine_countsCorrectly() {
        let source = """
        class Foo {
            var timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            func bar() {
                DispatchQueue.main.async {
                    self.update()
                }
            }
            func update() {}
        }
        """
        let result = DetectionEngine().analyze(filePath: "Foo.swift", source: source)
        XCTAssertEqual(
            result.criticalCount + result.warningCount + result.hintCount,
            result.issues.count,
            "Count properties must sum to total issues"
        )
    }

    // MARK: - Closure escape rules

    private func closureIssues(_ source: String) -> [LeakIssue] {
        let visitor = ClosureVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        return visitor.issues
    }

    func testClosureVisitor_skipsNonEscapingCalls() {
        let source = """
        class Foo {
            var items: [Int] = []
            var x = 1
            func bar() {
                items.forEach { print($0 + self.x) }
                _ = items.filter { $0 > self.x }.sorted { $0 < $1 + self.x }
                DispatchQueue.main.sync { self.x += 1 }
            }
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty,
                      "Closures passed to non-escaping APIs cannot leak self")
    }

    func testClosureVisitor_skipsImmediatelyInvokedClosure() {
        let source = """
        class Foo {
            var x = 1
            lazy var doubled: Int = { self.x * 2 }()
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty)
    }

    func testClosureVisitor_unknownCalleeIsHint() {
        let source = """
        class Foo {
            func bar(api: API) {
                api.fetch { self.update() }
            }
            func update() {}
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.kind), [.implicitSelf])
        XCTAssertEqual(issues.first?.severity, .hint)
        XCTAssertEqual(issues.first?.detectionTrail[2].label, "Escape not known")
    }

    func testClosureVisitor_knownEscapingKeepsDefaultSeverity() {
        let source = """
        class Foo {
            func bar() {
                Task { [self] in self.update() }
                queue.addOperation { self.update() }
            }
            func update() {}
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.kind), [.escapingClosure, .implicitSelf])
        XCTAssertEqual(issues.map(\.severity), [.error, .warning])
        XCTAssertEqual(issues.first?.detectionTrail[2].label, "Escaping API")
    }

    func testClosureVisitor_oneShotEscapingIsHint() {
        let source = """
        class Foo {
            func bar() {
                DispatchQueue.main.async { [self] in self.update() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.update() }
                group.notify(queue: .main) { self.update() }
                UIView.animate(withDuration: 0.3) { self.view.alpha = 0 }
                present(alert, animated: true) { self.update() }
                dismiss(animated: true) { self.update() }
            }
            func update() {}
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.line), [3, 4, 5, 6, 7, 8])
        XCTAssertEqual(issues.map(\.kind), [.escapingClosure] + Array(repeating: .implicitSelf, count: 5))
        XCTAssertTrue(issues.allSatisfy { $0.severity == .hint })
        XCTAssertEqual(issues.first?.detectionTrail[2].label, "One-shot API")
    }

    func testClosureVisitor_oneShotNestedInStoredClosureIsStillStored() {
        let source = """
        class Foo {
            var onLoad: (() -> Void)?
            func bar() {
                onLoad = { DispatchQueue.main.async { self.update() } }
            }
            func update() {}
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.kind), [.storedClosure, .implicitSelf])
        XCTAssertEqual(issues.map(\.severity), [.error, .hint])
    }

    func testClosureVisitor_nestedEscapingInsideNonEscapingIsFlaggedOnce() {
        let source = """
        class Foo {
            var items: [Int] = []
            func bar() {
                items.forEach { _ in
                    DispatchQueue.main.async { self.update() }
                }
            }
            func update() {}
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.line), [5])
    }

    func testKnownEscaping_classifiesNames() {
        XCTAssertEqual(KnownEscaping.behavior(ofCallee: "async"), .escaping)
        XCTAssertEqual(KnownEscaping.behavior(ofCallee: "map"), .nonEscaping)
        XCTAssertEqual(KnownEscaping.behavior(ofCallee: "fetch"), .unknown)
        XCTAssertTrue(KnownEscaping.escaping.isDisjoint(with: KnownEscaping.nonEscaping))
        XCTAssertTrue(KnownEscaping.oneShot.isSubset(of: KnownEscaping.escaping))
    }

    // MARK: - Timer and observer rules

    private func timerIssues(_ source: String) -> [LeakIssue] {
        let visitor = TimerVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        return visitor.issues
    }

    func testTimerVisitor_acceptsInvalidateInTeardownMethod() {
        let source = """
        class Foo {
            var timer: Timer?
            func start() {
                timer = Timer.scheduledTimer(timeInterval: 1, target: self,
                    selector: #selector(tick), userInfo: nil, repeats: true)
            }
            func viewWillDisappear() { timer?.invalidate() }
            @objc func tick() {}
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty,
                      "A target-based timer can only be invalidated outside deinit")
    }

    func testTimerVisitor_targetTimerSuggestionDoesNotPointAtDeinit() {
        let source = """
        class Foo {
            func start() {
                _ = Timer.scheduledTimer(timeInterval: 1, target: self,
                    selector: #selector(tick), userInfo: nil, repeats: true)
            }
            @objc func tick() {}
        }
        """
        let issues = timerIssues(source)
        XCTAssertEqual(issues.map(\.kind), [.uninvalidatedTimer])
        XCTAssertTrue(issues[0].suggestion.contains("deinit is never reached"))
        XCTAssertEqual(issues[0].detectionTrail[2].label, "Target-based timer")
    }

    func testTimerVisitor_nestedClassTimerIsNotAttributedToOuterClass() {
        let source = """
        class Outer {
            deinit { cache.invalidate() }
            class Inner {
                var timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            }
        }
        """
        let issues = timerIssues(source)
        XCTAssertEqual(issues.map(\.line), [4],
                       "Inner's timer is reported once, and Outer's deinit does not mask it")
    }

    func testTimerVisitor_nestedClassWithOwnCleanupIsNotFlagged() {
        let source = """
        class Outer {
            class Inner {
                var timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                deinit { timer.invalidate() }
            }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_ignoresKVOAddObserver() {
        let source = """
        class Foo {
            func setup(player: Player) {
                player.addObserver(self, forKeyPath: "status", options: [], context: nil)
            }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty,
                      "Only NotificationCenter registrations are covered")
    }

    func testTimerVisitor_unrelatedRemoveObserverDoesNotSatisfyCheck() {
        let source = """
        class Foo {
            func setup(player: Player) {
                NotificationCenter.default.addObserver(self,
                    selector: #selector(handle), name: nil, object: nil)
            }
            @objc func handle() {}
            deinit { player.removeObserver(self, forKeyPath: "status") }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.kind), [.unremovedObserver])
    }

    func testTimerVisitor_blockObserverNeedsTokenRemoval() {
        let flagged = """
        class Foo {
            func setup() {
                _ = NotificationCenter.default.addObserver(forName: nil, object: nil, queue: nil) { _ in }
            }
            deinit { NotificationCenter.default.removeObserver(self) }
        }
        """
        let issues = timerIssues(flagged)
        XCTAssertEqual(issues.map(\.kind), [.unremovedObserver],
                       "removeObserver(self) does not remove a block-based observer")
        XCTAssertTrue(issues[0].suggestion.contains("token"))

        let clean = """
        class Foo {
            var token: NSObjectProtocol?
            func setup() {
                token = NotificationCenter.default.addObserver(forName: nil, object: nil, queue: nil) { _ in }
            }
            deinit { if let token { NotificationCenter.default.removeObserver(token) } }
        }
        """
        XCTAssertTrue(timerIssues(clean).isEmpty)
    }

    // MARK: - Reference graph rules

    private func cycleIssues(_ source: String) -> [LeakIssue] {
        let graph = ReferenceGraph(filePath: "Foo.swift", source: source)
        graph.walk(parse(source))
        graph.detectCycles()
        return graph.issues
    }

    func testReferenceGraph_reportsOnlyCycleEdgesDeterministically() {
        let source = """
        class A { var b: B? }
        class B { var c: C? }
        class C { var b: B? }
        """
        for _ in 0..<20 {
            let issues = cycleIssues(source)
            XCTAssertEqual(issues.map(\.message), ["Retain cycle: B.c → C.b → B"],
                           "A leads into the cycle but is not part of it")
            XCTAssertEqual(issues.map(\.line), [3])
        }
    }

    func testReferenceGraph_prefersBackReferenceNameAsBreakPoint() {
        let source = """
        class Child { var parent: Parent? }
        class Parent { var child: Child? }
        """
        let issues = cycleIssues(source)
        XCTAssertEqual(issues.map(\.line), [1])
        XCTAssertTrue(issues[0].suggestion.contains("Child.parent"))
        XCTAssertEqual(issues[0].detectionTrail.last?.label, "Break point chosen")
    }

    func testReferenceGraph_skipsComputedAndStaticProperties() {
        let source = """
        class A {
            var b: B?
        }
        class B {
            var a: A { A() }
            static var shared: A = A()
            class var other: A { A() }
        }
        """
        XCTAssertTrue(cycleIssues(source).isEmpty)
    }

    func testReferenceGraph_observedPropertyIsStillStored() {
        let source = """
        class A { var b: B? }
        class B { var a: A? { didSet {} } }
        """
        XCTAssertEqual(cycleIssues(source).count, 1)
    }

    func testReferenceGraph_unwrapsCollections() {
        let source = """
        class A { var children: [B] = [] }
        class B { var owners: [String: A] = [:] }
        """
        XCTAssertEqual(cycleIssues(source).count, 1)
    }

    // MARK: - Delegate rule

    private func delegateIssues(_ source: String) -> [LeakIssue] {
        let visitor = PropertyVisitor(filePath: "Foo.swift", source: source)
        visitor.walk(parse(source))
        return visitor.issues
    }

    func testPropertyVisitor_skipsWhenDelegateDeclaredWeak() {
        let source = """
        class Child { weak var delegate: Parent? }
        class Parent {
            let child = Child()
            func setup() { child.delegate = self }
        }
        """
        XCTAssertTrue(delegateIssues(source).isEmpty)
    }

    func testPropertyVisitor_warnsWhenDelegateDeclaredStrong() {
        let source = """
        class Child { var delegate: Parent? }
        class Parent {
            let child = Child()
            func setup() { child.delegate = self }
        }
        """
        let issues = delegateIssues(source)
        XCTAssertEqual(issues.map(\.severity), [.warning])
        XCTAssertEqual(issues[0].detectionTrail.last?.label, "Declared strong")
    }

    func testPropertyVisitor_unresolvedDelegateIsHintWithHonestTrail() {
        let source = """
        class Foo {
            func setup(tableView: UITableView) {
                tableView.delegate = self
            }
        }
        """
        let issues = delegateIssues(source)
        XCTAssertEqual(issues.map(\.severity), [.hint])
        XCTAssertEqual(issues[0].detectionTrail.last?.label, "Declaration not resolved")
        XCTAssertFalse(issues[0].detectionTrail.contains { $0.label == "Weak check failed" })
    }

    // MARK: - Suppression

    private let leakingLine = "DispatchQueue.main.async { self.update() }"

    private func engineIssues(body: String) -> [LeakIssue] {
        let source = """
        class Foo {
            func bar() {
        \(body)
            }
            func update() {}
        }
        """
        return DetectionEngine().analyze(filePath: "Foo.swift", source: source).issues
    }

    func testSuppression_commentOnPreviousLine() {
        XCTAssertEqual(engineIssues(body: leakingLine).count, 1)
        XCTAssertTrue(engineIssues(body: "// retainkit:ignore\n\(leakingLine)").isEmpty)
    }

    func testSuppression_trailingCommentOnSameLine() {
        XCTAssertTrue(engineIssues(body: "\(leakingLine) // retainkit:ignore").isEmpty)
    }

    func testSuppression_trailingCommentDoesNotSuppressNextLine() {
        let body = "let a = 1 // retainkit:ignore\n\(leakingLine)"
        XCTAssertEqual(engineIssues(body: body).count, 1)
    }

    func testSuppression_markerInStringLiteralIsIgnored() {
        let body = "let note = \"retainkit:ignore\"\n\(leakingLine)"
        XCTAssertEqual(engineIssues(body: body).count, 1)
    }

    // MARK: - Directory scan

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("retainkit-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testAnalyzeDirectory_detectsCycleAcrossFiles() throws {
        let dir = try makeTempDirectory()
        try "class A { var b: B? }\n".write(
            to: dir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "class B { var a: A? }\n".write(
            to: dir.appendingPathComponent("B.swift"), atomically: true, encoding: .utf8)

        let results = try DetectionEngine().analyzeDirectory(dir.path)
        let cycles = results.flatMap(\.issues).filter { $0.kind == .referenceCycle }
        XCTAssertEqual(cycles.count, 1)
        XCTAssertEqual(cycles.first?.message, "Retain cycle: A.b → B.a → A")
        XCTAssertEqual(cycles.first?.codeSnippet, "class B { var a: A? }")
        XCTAssertTrue(cycles.first?.filePath.hasSuffix("B.swift") ?? false)
    }

    func testAnalyzeDirectory_skipsUnreadableFileAndContinues() throws {
        let dir = try makeTempDirectory()
        try Data([0xFF, 0xFE, 0xFD]).write(to: dir.appendingPathComponent("Bad.swift"))
        try "class Good {}\n".write(
            to: dir.appendingPathComponent("Good.swift"), atomically: true, encoding: .utf8)

        var failed: [String] = []
        let results = try DetectionEngine().analyzeDirectory(dir.path) { path, _ in
            failed.append(URL(fileURLWithPath: path).lastPathComponent)
        }
        XCTAssertEqual(failed, ["Bad.swift"])
        XCTAssertEqual(results.map { URL(fileURLWithPath: $0.filePath).lastPathComponent },
                       ["Good.swift"])
    }

    // MARK: - Scan command

    func testScan_jsonIncludesTrailAndAutoFixFlag() throws {
        let source = """
        class Foo {
            func bar() { DispatchQueue.main.async { self.update() } }
            func update() {}
        }
        """
        let result = DetectionEngine().analyze(filePath: "Foo.swift", source: source)
        let json = try Scan.jsonString(results: [result])
        let parsed = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]])
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0]["isAutoFixable"] as? Bool, true)
        XCTAssertEqual((parsed[0]["detectionTrail"] as? [[String: Any]])?.count, 5)
    }

    func testScan_failOnErrorExitsNonZeroOnlyForErrors() throws {
        let dir = try makeTempDirectory()
        let leaky = dir.appendingPathComponent("Leaky.swift")
        try "class A { var b: B? }\nclass B { var a: A? }\n".write(
            to: leaky, atomically: true, encoding: .utf8)
        let clean = dir.appendingPathComponent("Clean.swift")
        try "class C {}\n".write(to: clean, atomically: true, encoding: .utf8)

        var failing = try Scan.parse([leaky.path, "--json", "--fail-on-error"])
        XCTAssertThrowsError(try failing.run()) { error in
            XCTAssertEqual(error as? ExitCode, ExitCode(1))
        }

        var withoutFlag = try Scan.parse([leaky.path, "--json"])
        XCTAssertNoThrow(try withoutFlag.run())

        var passing = try Scan.parse([clean.path, "--json", "--fail-on-error"])
        XCTAssertNoThrow(try passing.run())
    }

    // MARK: - Nested closures under [weak self]

    func testClosureVisitor_skipsNestedClosureUsingOuterWeakSelf() {
        let source = """
        class Foo {
            func bar(other: DispatchQueue) {
                DispatchQueue.main.async { [weak self] in
                    other.async { self?.update() }
                }
            }
            func update() {}
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty,
                      "The inner closure captures the weak self, not a strong one")
    }

    func testClosureVisitor_skipsNestedClosureUsingOuterUnownedSelf() {
        let source = """
        class Foo {
            func bar(other: DispatchQueue) {
                DispatchQueue.main.async { [unowned self] in
                    other.async { other.async { self.update() } }
                }
            }
            func update() {}
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty)
    }

    func testClosureVisitor_flagsNestedClosureAfterStrongRebinding() {
        let source = """
        class Foo {
            func bar(other: DispatchQueue) {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    other.async { self.update() }
                }
            }
            func update() {}
        }
        """
        XCTAssertEqual(closureIssues(source).map(\.line), [5],
                       "After guard let self, the inner closure captures a strong self")
    }

    func testClosureVisitor_innerRebindingOfWeakSelfIsNotFlagged() {
        let source = """
        class Foo {
            func bar(other: DispatchQueue) {
                DispatchQueue.main.async { [weak self] in
                    other.async {
                        guard let self else { return }
                        self.update()
                    }
                }
            }
            func update() {}
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty)
    }

    func testClosureVisitor_flagsNestedClosureUnderStrongSelfCapture() {
        let source = """
        class Foo {
            func bar(other: DispatchQueue) {
                DispatchQueue.main.async { [weak self] in
                    other.async { [self] in
                        other.async { self?.update() }
                    }
                }
            }
            func update() {}
        }
        """
        XCTAssertEqual(closureIssues(source).map(\.line), [4, 5],
                       "The nearest capturing closure is strong, so both are reported")
    }

    // MARK: - Self-referencing types

    func testReferenceGraph_selfReferenceIsHintNotCycle() {
        let source = """
        final class ListNode { var next: ListNode? }
        class TreeNode { var children: [TreeNode] = [] }
        """
        let issues = cycleIssues(source)
        XCTAssertEqual(issues.map(\.severity), [.hint, .hint])
        XCTAssertEqual(issues.map(\.message), [
            "ListNode.next: type refers to itself",
            "TreeNode.children: type refers to itself",
        ])
    }

    func testReferenceGraph_selfReferenceDoesNotHideRealCycle() {
        let source = """
        class A { var next: A?; var b: B? }
        class B { var a: A? }
        """
        let issues = cycleIssues(source)
        XCTAssertEqual(issues.filter { $0.severity == .error }.map(\.message),
                       ["Retain cycle: A.b → B.a → A"])
        XCTAssertEqual(issues.filter { $0.severity == .hint }.count, 1)
    }

    func testScan_selfReferenceDoesNotFailOnError() throws {
        let dir = try makeTempDirectory()
        let file = dir.appendingPathComponent("List.swift")
        try "final class ListNode { var next: ListNode? }\n".write(
            to: file, atomically: true, encoding: .utf8)
        var command = try Scan.parse([file.path, "--json", "--fail-on-error"])
        XCTAssertNoThrow(try command.run())
    }

    // MARK: - Value types

    func testClosureVisitor_skipsStructAndEnumMethods() {
        let source = """
        struct Counter {
            var count = 0
            func report() {
                DispatchQueue.main.async { print(self.count) }
            }
        }
        enum Mode {
            case on, off
            func report() {
                DispatchQueue.main.async { print(self) }
            }
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty,
                      "A struct or enum self is copied, not retained")
    }

    func testClosureVisitor_skipsExtensionOfValueTypeInSameFile() {
        let source = """
        struct Counter { var count = 0 }
        extension Counter {
            func report() {
                DispatchQueue.main.async { print(self.count) }
            }
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty)
    }

    func testClosureVisitor_flagsExtensionOfUnresolvedType() {
        let source = """
        extension ViewController {
            func report() {
                DispatchQueue.main.async { self.update() }
            }
        }
        """
        XCTAssertEqual(closureIssues(source).map(\.kind), [.implicitSelf])
    }

    func testClosureVisitor_nearestEnclosingTypeDecides() {
        let source = """
        struct Outer {
            class Inner {
                func bar() { DispatchQueue.main.async { self.update() } }
                func update() {}
            }
        }
        class Host {
            struct Value {
                var x = 0
                func bar() { DispatchQueue.main.async { print(self.x) } }
            }
            actor Worker {
                func bar() { Task { await self.run() } }
                func run() {}
            }
        }
        """
        XCTAssertEqual(closureIssues(source).map(\.line), [3, 13],
                       "Class and actor are flagged; the struct nested in a class is not")
    }

    // MARK: - Local closure bindings

    func testClosureVisitor_localBindingIsHintNotStored() {
        let source = """
        class Foo {
            func bar() {
                let handler = { self.update() }
                handler()
            }
            func update() {}
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.kind), [.implicitSelf])
        XCTAssertEqual(issues.map(\.severity), [.hint])
        XCTAssertEqual(issues[0].detectionTrail[2].detail,
                       "Assigned to a local variable; reported as a hint")
    }

    func testClosureVisitor_localBindingInsideClosureIsHint() {
        let source = """
        class Foo {
            var items: [Int] = []
            func bar() {
                items.forEach { _ in
                    var work: () -> Void = { [self] in self.update() }
                    work()
                }
            }
            func update() {}
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.kind), [.escapingClosure])
        XCTAssertEqual(issues.map(\.severity), [.hint])
    }

    func testClosureVisitor_propertyInitializerIsStillStoredError() {
        let source = """
        class Foo {
            var x = 0
            lazy var handler: () -> Void = { self.x += 1 }
            class Inner {
                var y = 0
                lazy var handler = { self.y += 1 }
            }
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.kind), [.storedClosure, .storedClosure])
        XCTAssertEqual(issues.map(\.severity), [.error, .error])
    }

    // MARK: - Generic types in the graph

    func testReferenceGraph_genericTypeIsEdgeToItselfNotItsArgument() {
        let source = """
        class Payload { var box: Box<Payload>? }
        class Box<T> { var value: T? }
        final class Node<T> { var next: Node<T>? }
        """
        let issues = cycleIssues(source)
        XCTAssertEqual(issues.map(\.message), ["Node.next: type refers to itself"],
                       "Box<Payload> is an edge to Box, so Payload does not point at itself")
        XCTAssertEqual(issues.map(\.severity), [.hint])
    }

    func testReferenceGraph_genericTypeTakesPartInCycles() {
        let source = """
        class Owner { var cache: Cache<String>? }
        class Cache<Key> { var owner: Owner? }
        """
        XCTAssertEqual(cycleIssues(source).map(\.message),
                       ["Retain cycle: Cache.owner → Owner.cache → Cache"])
    }

    func testReferenceGraph_unwrapsSpelledOutContainers() {
        let properties = [
            "var one: Optional<B> = nil",
            "var many: Array<B> = []",
            "var unique: Set<B> = []",
        ]
        for property in properties {
            let source = """
            class A { \(property) }
            class B { var owners: Dictionary<String, A> = [:] }
            """
            let cycles = cycleIssues(source)
            XCTAssertEqual(cycles.map(\.severity), [.error], property)
        }
    }

    // MARK: - Same-named classes

    private func write(_ files: [String: String], to dir: URL) throws {
        for (name, source) in files {
            try source.write(to: dir.appendingPathComponent(name),
                             atomically: true, encoding: .utf8)
        }
    }

    private func directoryCycles(_ files: [String: String]) throws -> [LeakIssue] {
        let dir = try makeTempDirectory()
        try write(files, to: dir)
        return try DetectionEngine().analyzeDirectory(dir.path)
            .flatMap(\.issues)
            .filter { $0.kind == .referenceCycle }
    }

    func testReferenceGraph_sameNamedClassesInDifferentFilesStaySeparate() throws {
        // Merged by name, one Helper node would carry both edges and report
        // a short A → Helper → A cycle that does not exist.
        let cycles = try directoryCycles([
            "A.swift": "class A { var helper: Helper? }\nprivate class Helper { var b: B? }\n",
            "B.swift": "class B { var helper: Helper? }\nprivate class Helper { var a: A? }\n",
        ])
        XCTAssertEqual(cycles.map(\.message),
                       ["Retain cycle: A.helper → Helper.b → B.helper → Helper.a → A"],
                       "Each Helper keeps its own edges and is resolved in its own file")
    }

    func testReferenceGraph_sameFileDeclarationWinsOverOtherFiles() throws {
        let cycles = try directoryCycles([
            "A.swift": "class A { var helper: Helper? }\nprivate class Helper { var a: A? }\n",
            "B.swift": "private class Helper { var name: String = \"\" }\n",
        ])
        XCTAssertEqual(cycles.map(\.message), ["Retain cycle: A.helper → Helper.a → A"])
    }

    func testReferenceGraph_ambiguousNameAddsNoEdge() throws {
        let cycles = try directoryCycles([
            "A.swift": "class A { var model: Model? }\n",
            "M1.swift": "class Model { var a: A? }\n",
            "M2.swift": "class Model { var a: A? }\n",
        ])
        XCTAssertTrue(cycles.isEmpty,
                      "A.model could be either Model, so no cycle is claimed")
    }

    func testReferenceGraph_nestedClassesWithSameNameStaySeparate() {
        let source = """
        class A {
            var item: Item?
            class Item { var name: String = "" }
        }
        class B {
            var item: Item?
            class Item { var owner: B? }
        }
        """
        XCTAssertEqual(cycleIssues(source).map(\.message),
                       ["Retain cycle: B.item → B.Item.owner → B"])
    }

    func testReferenceGraph_nestedTypeResolvesOutwards() {
        let source = """
        class Outer {
            var shared: Shared?
            class Shared { var inner: Inner? }
            class Inner { var shared: Shared? }
        }
        """
        XCTAssertEqual(cycleIssues(source).map(\.message),
                       ["Retain cycle: Outer.Shared.inner → Outer.Inner.shared → Outer.Shared"])
    }

    // MARK: - Capture list forms

    func testClosureVisitor_capturedSelfUnderAnotherNameIsStrong() {
        let source = """
        class Foo {
            func bar() {
                DispatchQueue.main.async { [owner = self] in owner.update() }
            }
            func update() {}
        }
        """
        XCTAssertEqual(closureIssues(source).map(\.kind), [.escapingClosure])
    }

    func testClosureVisitor_weakCaptureAmongOtherCaptures() {
        let source = """
        class Foo {
            var delegate: AnyObject?
            func bar(queue: DispatchQueue) {
                queue.async { [queue, weak self, weak d = self.delegate] in
                    self?.update()
                    _ = (queue, d)
                }
                queue.async { [unowned(unsafe) self] in self.update() }
            }
            func update() {}
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty)
    }

    // MARK: - Newer Swift syntax

    func testEngine_parsesSwift6SyntaxAndStillFindsLeaks() {
        let source = """
        enum LoadError: Error { case offline }

        struct Token: ~Copyable {
            consuming func invalidate() {}
        }

        final class Loader {
            nonisolated(unsafe) static var shared: Loader?
            package var onDone: (() -> Void)?

            func load(_ data: borrowing [UInt8]) throws(LoadError) -> Int {
                onDone = { self.finish() }
                return data.count
            }

            func finish() {}
        }
        """
        let context = SourceContext(filePath: "Loader.swift", source: source)
        XCTAssertFalse(context.tree.hasError, "Swift 6 syntax should parse cleanly")

        let result = DetectionEngine().analyze(filePath: "Loader.swift", source: source)
        XCTAssertEqual(result.issues.map(\.kind), [.storedClosure])
        XCTAssertEqual(result.issues.map(\.line), [12])
    }

    func testReferenceGraph_valueGenericArgumentAddsNoEdge() {
        let source = """
        class A { var slots: InlineArray<3, B>? }
        class B { var a: A? }
        """
        XCTAssertTrue(cycleIssues(source).isEmpty,
                      "InlineArray is not an unwrapped container, and 3 is not a type")
    }

    // MARK: - Exclude patterns

    func testExcludeMatcher_nameMatchesAtAnyDepth() {
        let matcher = ExcludeMatcher(patterns: ["Tests", "*.generated.swift"])
        XCTAssertTrue(matcher.excludes("Tests"))
        XCTAssertTrue(matcher.excludes("App/Tests/FooTests.swift"))
        XCTAssertTrue(matcher.excludes("App/Models/User.generated.swift"))
        XCTAssertFalse(matcher.excludes("App/TestSupport/Foo.swift"),
                       "A name pattern matches whole components, not prefixes")
        XCTAssertFalse(matcher.excludes("App/Models/User.swift"))
    }

    func testExcludeMatcher_pathPatternIsAnchoredAtRoot() {
        let matcher = ExcludeMatcher(patterns: ["Sources/Legacy", "Sources/*/Mocks"])
        XCTAssertTrue(matcher.excludes("Sources/Legacy"))
        XCTAssertTrue(matcher.excludes("Sources/Legacy/Old.swift"))
        XCTAssertTrue(matcher.excludes("Sources/App/Mocks/MockAPI.swift"))
        XCTAssertFalse(matcher.excludes("Other/Sources/Legacy/Old.swift"))
        XCTAssertFalse(matcher.excludes("Sources/LegacyKit/New.swift"))
    }

    func testExcludeMatcher_normalisesPatterns() {
        let matcher = ExcludeMatcher(patterns: ["./Pods/", "  ", ""])
        XCTAssertTrue(matcher.excludes("Pods/Alamofire/Session.swift"))
        XCTAssertFalse(matcher.excludes("App/Session.swift"))
        XCTAssertTrue(ExcludeMatcher(patterns: ["", " "]).isEmpty)
    }

    private func scannedFiles(in dir: URL, excluding patterns: [String]? = nil) throws -> [String] {
        let engine = DetectionEngine()
        let results = try patterns.map { try engine.analyzeDirectory(dir.path, excluding: $0) }
            ?? engine.analyzeDirectory(dir.path)
        let prefix = dir.path + "/"
        return results.map { String($0.filePath.dropFirst(prefix.count)) }
    }

    private func makeProject() throws -> URL {
        let dir = try makeTempDirectory()
        let files = [
            "App/Main.swift", "App/Legacy/Old.swift", "App/Models/User.generated.swift",
            "Tests/MainTests.swift", "Pods/Lib/Lib.swift",
        ]
        for file in files {
            let url = dir.appendingPathComponent(file)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "class C {}\n".write(to: url, atomically: true, encoding: .utf8)
        }
        return dir
    }

    func testAnalyzeDirectory_skipsDefaultExcludes() throws {
        let dir = try makeProject()
        XCTAssertEqual(try scannedFiles(in: dir), [
            "App/Legacy/Old.swift", "App/Main.swift",
            "App/Models/User.generated.swift", "Tests/MainTests.swift",
        ])
        XCTAssertTrue(try scannedFiles(in: dir, excluding: []).contains("Pods/Lib/Lib.swift"),
                      "An empty list scans everything")
    }

    func testAnalyzeDirectory_appliesExcludePatterns() throws {
        let dir = try makeProject()
        let files = try scannedFiles(
            in: dir, excluding: ["Pods", "Tests", "App/Legacy", "*.generated.swift"])
        XCTAssertEqual(files, ["App/Main.swift"])
    }

    func testAnalyzeDirectory_excludedFilesTakeNoPartInCycles() throws {
        let dir = try makeTempDirectory()
        try write(["A.swift": "class A { var b: B? }\n"], to: dir)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("Generated"), withIntermediateDirectories: true)
        try write(["Generated/B.swift": "class B { var a: A? }\n"], to: dir)

        let all = try DetectionEngine().analyzeDirectory(dir.path).flatMap(\.issues)
        XCTAssertEqual(all.count, 1)
        let filtered = try DetectionEngine()
            .analyzeDirectory(dir.path, excluding: ["Generated"]).flatMap(\.issues)
        XCTAssertTrue(filtered.isEmpty)
    }

    // MARK: - Configuration file

    func testScanConfiguration_loadsExcludesAndIgnoresUnknownKeys() throws {
        let dir = try makeTempDirectory()
        try write([".retainkit.json": #"{"exclude": ["Tests"], "futureOption": true}"#], to: dir)
        XCTAssertEqual(try ScanConfiguration.loadIfPresent(in: dir),
                       ScanConfiguration(exclude: ["Tests"]))
    }

    func testScanConfiguration_missingFileIsNilAndEmptyObjectIsDefault() throws {
        let dir = try makeTempDirectory()
        XCTAssertNil(try ScanConfiguration.loadIfPresent(in: dir))
        try write([".retainkit.json": "{}"], to: dir)
        XCTAssertEqual(try ScanConfiguration.loadIfPresent(in: dir), ScanConfiguration())
    }

    func testScanConfiguration_invalidFileThrowsDescriptiveError() throws {
        let dir = try makeTempDirectory()
        try write([".retainkit.json": #"{"exclude": "Tests"}"#], to: dir)
        XCTAssertThrowsError(try ScanConfiguration.loadIfPresent(in: dir)) { error in
            guard case ScanConfigurationError.invalid(let path, _) = error else {
                return XCTFail("Expected .invalid, got \(error)")
            }
            XCTAssertTrue(path.hasSuffix(".retainkit.json"))
            XCTAssertTrue(error.localizedDescription.hasPrefix("Invalid configuration"))
        }
    }

    func testScan_combinesDefaultsConfigFileAndFlags() throws {
        let dir = try makeProject()
        try write([".retainkit.json": #"{"exclude": ["App/Legacy"]}"#], to: dir)

        let command = try Scan.parse([dir.path, "--exclude", "Tests", "--exclude", "*.generated.swift"])
        XCTAssertEqual(try command.excludePatterns(for: dir),
                       ["Pods", "Carthage", "DerivedData", "App/Legacy", "Tests", "*.generated.swift"])

        let noDefaults = try Scan.parse([dir.path, "--no-default-excludes"])
        XCTAssertEqual(try noDefaults.excludePatterns(for: dir), ["App/Legacy"])
    }

    func testScan_explicitConfigReplacesDirectoryConfig() throws {
        let dir = try makeProject()
        try write([".retainkit.json": #"{"exclude": ["App/Legacy"]}"#], to: dir)
        let other = try makeTempDirectory()
        try write(["custom.json": #"{"exclude": ["Tests"]}"#], to: other)

        let command = try Scan.parse(
            [dir.path, "--no-default-excludes", "--config", other.appendingPathComponent("custom.json").path])
        XCTAssertEqual(try command.excludePatterns(for: dir), ["Tests"])
    }

    func testScan_invalidOrMissingConfigFailsTheRun() throws {
        let dir = try makeProject()
        var missing = try Scan.parse([dir.path, "--json", "--config", dir.appendingPathComponent("nope.json").path])
        XCTAssertThrowsError(try missing.run())

        try write([".retainkit.json": "not json"], to: dir)
        var invalid = try Scan.parse([dir.path, "--json"])
        XCTAssertThrowsError(try invalid.run())
    }

    func testScan_singleFileIgnoresExcludesButValidatesExplicitConfig() throws {
        let dir = try makeProject()
        try write([".retainkit.json": "not json"], to: dir.appendingPathComponent("Tests"))
        let file = dir.appendingPathComponent("Tests/MainTests.swift").path

        // Excluded by pattern and beside an invalid .retainkit.json: still scanned.
        var excluded = try Scan.parse([file, "--json", "--exclude", "Tests"])
        XCTAssertNoThrow(try excluded.run())

        var badConfig = try Scan.parse(
            [file, "--json", "--config", dir.appendingPathComponent("nope.json").path])
        XCTAssertThrowsError(try badConfig.run(), "An explicit --config is always validated")
    }

    // MARK: - Combine chains

    func testClosureVisitor_flagsSequenceOperatorsInPublisherChain() {
        let source = """
        class Foo {
            @Published var query = ""
            var bag = Set<AnyCancellable>()
            func bind() {
                $query
                    .debounce(for: 0.3, scheduler: RunLoop.main)
                    .map { self.normalise($0) }
                    .filter { !$0.isEmpty && self.isReady }
                    .sink { self.search($0) }
                    .store(in: &bag)
            }
        }
        """
        let issues = closureIssues(source)
        XCTAssertEqual(issues.map(\.line), [7, 8, 9])
        XCTAssertEqual(issues.map(\.severity), [.warning, .warning, .warning])
        XCTAssertEqual(issues[0].detectionTrail[2].label, "Publisher chain")
        XCTAssertEqual(issues[2].detectionTrail[2].label, "Escaping API")
    }

    func testClosureVisitor_recognisesPublisherSources() {
        let sources = [
            "NotificationCenter.default.publisher(for: .done).map { _ in self.count }",
            "self.$name.map { $0 + self.suffix }",
            "Just(1).map { $0 + self.count }",
            "viewModel.objectWillChange.map { self.count }",
            "subject.map { $0 + self.count }.eraseToAnyPublisher()",
            "items.publisher.scan(0) { $0 + $1 + self.count }",
            "service.load()?.map { self.decode($0) }.receive(on: queue)",
        ]
        for expression in sources {
            let source = """
            class Foo {
                func bind() {
                    _ = \(expression)
                }
            }
            """
            XCTAssertEqual(closureIssues(source).count, 1, expression)
        }
    }

    func testClosureVisitor_plainSequenceCallsStayNonEscaping() {
        let source = """
        class Foo {
            var items: [Int] = []
            var cache = Cache()
            func bar() {
                _ = items.map { self.format($0) }.filter { self.keep($0) }.joined()
                _ = cache.store.items.map { self.format($0) }
                _ = items.lazy.compactMap { self.parse($0) }.first { self.keep($0) }
            }
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty)
    }

    func testClosureVisitor_shorthandArgumentReceiverIsNotAPublisher() {
        let source = """
        class Foo {
            var groups: [Group] = []
            func bar() {
                _ = groups.flatMap { $0.items.map { self.format($0) } }
                _ = groups.map { ($0, $1) }.map { $1.filter { self.keep($0) } }
            }
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty)
    }

    func testClosureVisitor_weakSelfInPublisherChainIsSafe() {
        let source = """
        class Foo {
            func bind() {
                $query
                    .map { [weak self] in self?.normalise($0) }
                    .sink { [weak self] in self?.search($0) }
                    .store(in: &bag)
            }
        }
        """
        XCTAssertTrue(closureIssues(source).isEmpty)
    }

    func testKnownEscaping_reactiveChainDetection() {
        XCTAssertTrue(KnownEscaping.isReactiveChain(memberNames: ["debounce", "$query", "sink"]))
        XCTAssertTrue(KnownEscaping.isReactiveChain(memberNames: ["publisher"]))
        XCTAssertFalse(KnownEscaping.isReactiveChain(memberNames: ["items", "filter", "joined"]))
        XCTAssertFalse(KnownEscaping.isReactiveChain(memberNames: []))
    }

    // MARK: - Timer and observer matching

    func testTimerVisitor_invalidateOnAnotherPropertyIsNotCleanup() {
        let source = """
        class Foo {
            var timer: Timer?
            var displayLink: CADisplayLink?
            func start() {
                timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            }
            deinit { displayLink?.invalidate() }
        }
        """
        let issues = timerIssues(source)
        XCTAssertEqual(issues.map(\.line), [5])
        XCTAssertEqual(issues.first?.detectionTrail[4].detail, "No invalidate() call on `timer` in the class")
    }

    func testTimerVisitor_eachTimerNeedsItsOwnInvalidate() {
        let source = """
        class Foo {
            var poll: Timer?
            var refresh: Timer?
            func start() {
                self.poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                refresh = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { _ in }
            }
            func stop() { self.poll?.invalidate() }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [6])
    }

    func testTimerVisitor_followsLocalTimerAssignedToProperty() {
        let source = """
        class Foo {
            var timer: Timer?
            func start() {
                let t = Timer(timeInterval: 1, repeats: true) { _ in }
                RunLoop.main.add(t, forMode: .common)
                timer = t
            }
            func stop() { timer?.invalidate() }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_timerStoppedFromItsOwnBlock() {
        let source = """
        class Foo {
            var timer: Timer?
            var count = 0
            func start() {
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
                    self.count += 1
                    if self.count == 3 { timer.invalidate() }
                }
            }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_discardedTimerIsNotStoppedByPropertyInvalidate() {
        let source = """
        class Foo {
            var other: Timer?
            func start() {
                _ = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            }
            deinit { other?.invalidate() }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [4])
    }

    func testTimerVisitor_unnamedReceiverCountsForEveryTimer() {
        let source = """
        class Foo {
            var timers: [Timer] = []
            var poll: Timer?
            func start() {
                poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            }
            func stop(_ timer: Timer) { timer.invalidate() }
            func stopAll() { timers.forEach { $0.invalidate() } }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_recognisesNotificationCenterInAVariable() {
        let source = """
        class Foo {
            private let center: NotificationCenter
            private let notifications = NotificationCenter.default
            init(center: NotificationCenter = .default) { self.center = center }
            func setup(local: NotificationCenter?) {
                center.addObserver(self, selector: #selector(handle), name: nil, object: nil)
                self.notifications.addObserver(self, selector: #selector(handle), name: nil, object: nil)
                local?.addObserver(self, selector: #selector(handle), name: nil, object: nil)
            }
            @objc func handle() {}
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [6, 7, 8])
    }

    func testTimerVisitor_removalThroughNotificationCenterVariableCounts() {
        let source = """
        class Foo {
            let center = NotificationCenter.default
            func setup() {
                center.addObserver(self, selector: #selector(handle), name: nil, object: nil)
            }
            @objc func handle() {}
            deinit { center.removeObserver(self) }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_otherVariablesAreNotNotificationCenters() {
        let source = """
        class Foo {
            let player = AVPlayer()
            func setup() {
                player.addObserver(self, forKeyPath: "status", options: [], context: nil)
            }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    // MARK: - Timer and observer name resolution

    func testTimerVisitor_optionalSelfInvalidateStopsOnlyThatTimer() {
        let source = """
        class Foo {
            var heartbeat: Timer?
            var debounce: Timer?
            func start() {
                heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                debounce = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            }
            func later() {
                DispatchQueue.main.async { [weak self] in self?.debounce?.invalidate() }
            }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [5])
    }

    func testTimerVisitor_followsLocalTimerAssignedThroughOptionalSelf() {
        let source = """
        class Foo {
            var poll: Timer?
            func start() {
                DispatchQueue.main.async { [weak self] in
                    let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                    self?.poll = t
                }
            }
            func stop() { poll?.invalidate() }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_removalThroughOptionalSelfCounts() {
        let source = """
        class Foo {
            let center: NotificationCenter = .default
            var token: NSObjectProtocol?
            func start() {
                token = center.addObserver(forName: .x, object: nil, queue: nil) { _ in }
            }
            func stop() {
                DispatchQueue.main.async { [weak self] in self?.center.removeObserver(self?.token as Any) }
            }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_implicitlyReturnedTimersAreNotDiscarded() {
        let source = """
        class Foo {
            lazy var ticker: Timer = { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in } }()
            var timer: Timer?
            var fresh: Timer { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in } }
            func make() -> Timer { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in } }
            func start(fast: Bool) {
                timer = make()
                timer = if fast { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in } } else { nil }
            }
            func pick(_ n: Int) -> Timer? {
                switch n {
                case 0: Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                default: nil
                }
            }
            deinit { ticker.invalidate() }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_loneTimerStatementIsStillDiscarded() {
        let source = """
        class Foo {
            var other: Timer?
            func start() { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in } }
            func startVoid() -> Void { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in } }
            func startIf(_ on: Bool) {
                if on { Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in } }
            }
            deinit { other?.invalidate() }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [3, 4, 6])
    }

    func testTimerVisitor_localTimerReturnedOrPassedOnIsNotReported() {
        let source = """
        class Foo {
            var timer: Timer?
            func make() -> Timer {
                let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                return t
            }
            func store(_ x: Timer) { timer = x }
            func start() {
                let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                store(t)
            }
            func stop() { timer?.invalidate() }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_localTimerOnlyAddedToRunLoopIsReported() {
        let source = """
        class Foo {
            var other: Timer?
            func start() {
                let t = Timer(timeInterval: 1, repeats: true) { _ in }
                RunLoop.main.add(t, forMode: .common)
            }
            func stop() { other?.invalidate() }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [4])
    }

    func testTimerVisitor_parameterNamedLikeAPropertyCountsForEveryTimer() {
        let source = """
        class Foo {
            var timer: Timer?
            var retry: Timer?
            func start() {
                retry = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                Timer.scheduledTimer(timeInterval: 1, target: self, selector: #selector(tick(_:)), userInfo: nil, repeats: true)
            }
            @objc func tick(_ timer: Timer) { timer.invalidate() }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_sameNamedLocalsInDifferentMethodsStaySeparate() {
        let source = """
        class Foo {
            var a: Timer?
            var b: Timer?
            func f() {
                let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                a = t
            }
            func g() {
                let t = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                b = t
            }
            func stop() { a?.invalidate() }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [9])
    }

    func testTimerVisitor_blockThatStopsAnotherTimerDoesNotStopItsOwn() {
        let source = """
        class Foo {
            var heartbeat: Timer?
            var debounce: Timer?
            func start() {
                heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.debounce?.invalidate() }
            }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [5])
    }

    func testTimerVisitor_timerParameterOfABlockStopsOnlyThatTimer() {
        let source = """
        class Foo {
            var timer: Timer?
            func start() {
                timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in timer.invalidate() }
                Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { $0.invalidate() }
            }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [4])
    }

    func testTimerVisitor_followsOptionalBindingToTheProperty() {
        let source = """
        class Foo {
            var poll: Timer?
            var refresh: Timer?
            var retry: Timer?
            func start() {
                poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                refresh = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                retry = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            }
            func stop() {
                if let t = poll, t.isValid { t.invalidate() }
                guard let refresh else { return }
                refresh.invalidate()
            }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [8])
    }

    func testTimerVisitor_removalThroughOptionalBindingCounts() {
        let source = """
        class Foo {
            var center: NotificationCenter?
            func setup() {
                center?.addObserver(self, selector: #selector(handle), name: nil, object: nil)
            }
            @objc func handle() {}
            deinit { if let c = center { c.removeObserver(self) } }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_timerAssignedToInoutParameterIsNotReported() {
        let source = """
        class Foo {
            var timer: Timer?
            func start() { fill(&timer) }
            func fill(_ slot: inout Timer?) {
                slot = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            }
            func stop() { timer?.invalidate() }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_removalThroughUntraceableReceiverCounts() {
        let source = """
        class Foo {
            let center: NotificationCenter = .default
            var token: NSObjectProtocol?
            func start() {
                token = center.addObserver(forName: .x, object: nil, queue: nil) { _ in }
            }
            func stop() {
                run { [weak self] in
                    guard let strongSelf = self else { return }
                    strongSelf.center.removeObserver(strongSelf.token!)
                }
            }
        }
        class Bar {
            let center: NotificationCenter = .default
            func start() {
                let token = center.addObserver(forName: .x, object: nil, queue: nil) { _ in }
                run { [c = center] in c.removeObserver(token) }
            }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_removalOnAnotherPropertyOrKeyPathIsNotCleanup() {
        let source = """
        class Foo {
            let center: NotificationCenter = .default
            let store = Store()
            func start() {
                center.addObserver(self, selector: #selector(handle), name: nil, object: nil)
            }
            func stop() {
                store.removeObserver(self)
                store.player.removeObserver(self, forKeyPath: "rate")
            }
            @objc func handle() {}
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [5])
    }

    func testTimerVisitor_propertyTimerPassedOnIsNotReported() {
        let source = """
        class Foo {
            var a: Timer?
            var b: Timer?
            var c: Timer?
            func start() {
                a = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                registry.track(a!)
                b = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
                registry.track(self.b)
            }
            func stop() { c?.invalidate() }
        }
        """
        XCTAssertTrue(timerIssues(source).isEmpty)
    }

    func testTimerVisitor_comparingATimerDoesNotPassItOn() {
        let source = """
        class Foo {
            var a: Timer?
            var b: Timer?
            func start() {
                guard a == nil, self.a != nil || b == nil else { return }
                a = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in }
            }
            func stop() { b?.invalidate() }
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [6])
    }

    func testTimerVisitor_recognisesNotificationCenterClosureParameter() {
        let source = """
        class Foo {
            func start() {
                run { (c: NotificationCenter) in
                    c.addObserver(self, selector: #selector(handle), name: nil, object: nil)
                }
            }
            @objc func handle() {}
        }
        """
        XCTAssertEqual(timerIssues(source).map(\.line), [4])
    }
}
