//
//  AutoFixerTests.swift
//  RetainKitTests
//

import XCTest
import ArgumentParser
@testable import RetainKitCore
@testable import retainkit

final class AutoFixerTests: XCTestCase {

    // MARK: - Helpers

    /// Wraps `body` in a class method, fixes it and returns the fixed body.
    private func fixed(_ body: String) -> String {
        fix(body).fixedSource
            .components(separatedBy: "\n")
            .dropFirst(2).dropLast(3)
            .map { String($0.dropFirst(8)) }
            .joined(separator: "\n")
    }

    private func fix(_ body: String) -> FixResult {
        let indented = body
            .components(separatedBy: "\n")
            .map { $0.isEmpty ? $0 : "        " + $0 }
            .joined(separator: "\n")
        let source = "class Foo {\n    func bar() {\n\(indented)\n    }\n    func update() {}\n}"
        return AutoFixer().fix(filePath: "Foo.swift", source: source)
    }

    private func makeTempDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("retainkit-fix-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    // MARK: - Rewrites

    func testFix_singleLineClosure() {
        XCTAssertEqual(
            fixed("DispatchQueue.main.async { self.update() }"),
            "DispatchQueue.main.async { [weak self] in guard let self else { return }; self.update() }"
        )
    }

    func testFix_multiLineClosureKeepsIndentation() {
        let body = """
        DispatchQueue.main.async {
            // refresh first
            self.update()
        }
        """
        XCTAssertEqual(fixed(body), """
        DispatchQueue.main.async { [weak self] in
            // refresh first
            guard let self else { return }
            self.update()
        }
        """)
    }

    func testFix_closureWithParametersAndAttributes() {
        let body = """
        URLSession.shared.dataTask(with: url) { data, _, _ in
            self.update()
        }
        Task { @MainActor in
            self.update()
        }
        """
        XCTAssertEqual(fixed(body), """
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self else { return }
            self.update()
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.update()
        }
        """)
    }

    func testFix_explicitSelfCaptureBecomesWeak() {
        let body = """
        DispatchQueue.main.async { [self] in update() }
        DispatchQueue.main.async { [self, count] in
            update()
        }
        """
        XCTAssertEqual(fixed(body), """
        DispatchQueue.main.async { [weak self] in guard let self else { return }; update() }
        DispatchQueue.main.async { [weak self, count] in
            guard let self else { return }
            update()
        }
        """)
    }

    func testFix_labeledArgumentAndNestedClosures() {
        let body = """
        queue.addOperation {
            DispatchQueue.main.async(execute: { self.update() })
        }
        """
        XCTAssertEqual(fixed(body), """
        queue.addOperation { [weak self] in
            guard let self else { return }
            DispatchQueue.main.async(execute: { [weak self] in guard let self else { return }; self.update() })
        }
        """)
    }

    func testFix_bareReturnIsAllowed() {
        let body = """
        DispatchQueue.main.async {
            if self.isEmpty { return }
            self.update()
        }
        """
        XCTAssertEqual(fix(body).fixedIssues.count, 1)
    }

    // MARK: - Left alone

    func testFix_leavesClosuresItCannotFixSafely() {
        let body = """
        let task = Task { self.load() }
        Task { return self.load() }
        DispatchQueue.main.async { () -> Int in self.load() }
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [owner = self] _ in owner.update() }
        handler = { self.update() }
        fetch { self.update() }
        $query.map { self.normalise($0) }.sink { _ in }.store(in: &bag)
        DispatchQueue.main.async { self.update() } // retainkit:ignore
        """
        let result = fix(body)
        XCTAssertFalse(result.hasChanges)
        XCTAssertTrue(result.fixedIssues.isEmpty)
    }

    func testFix_leavesClosuresThatUseShorthandArguments() {
        let body = """
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { self.handle($0) }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) {
            self.tick($0)
        }
        """
        let result = fix(body)
        XCTAssertFalse(result.hasChanges)

        // `$0` in a nested closure belongs to that closure, so the outer one is fixed.
        XCTAssertEqual(
            fixed("DispatchQueue.main.async { self.items.forEach { print($0) } }"),
            "DispatchQueue.main.async { [weak self] in guard let self else { return }; self.items.forEach { print($0) } }"
        )
    }

    func testFix_unfixableIssuesAreNotMarkedAutoFixable() {
        let source = """
        class Foo {
            func bar() {
                let task = Task { self.load() }
                handler = { self.update() }
                fetch { self.update() }
                DispatchQueue.main.async { self.update() }
            }
        }
        """
        let issues = DetectionEngine().analyze(filePath: "Foo.swift", source: source).issues
        XCTAssertEqual(issues.filter(\.isAutoFixable).map(\.line), [6])
        XCTAssertEqual(issues.filter { !$0.isAutoFixable }.map(\.line).sorted(), [3, 4, 5])
    }

    func testFix_isIdempotent() {
        let first = fix("DispatchQueue.main.async {\n    self.update()\n}\nTask { self.update() }")
        XCTAssertEqual(first.fixedIssues.count, 2)

        let second = AutoFixer().fix(filePath: "Foo.swift", source: first.fixedSource)
        XCTAssertFalse(second.hasChanges)
    }

    func testFix_noIssuesLeavesSourceUnchanged() {
        let result = fix("DispatchQueue.main.async { [weak self] in self?.update() }")
        XCTAssertFalse(result.hasChanges)
        XCTAssertEqual(result.fixedSource, result.originalSource)
    }

    // MARK: - Edits

    func testApply_editsAtTheSamePositionKeepSourceOrder() {
        let edits = [
            SourceEdit(range: 1..<1, replacement: "a"),
            SourceEdit(range: 1..<1, replacement: "b"),
            SourceEdit(range: 2..<3, replacement: "Z"),
        ]
        XCTAssertEqual(AutoFixer.apply(edits, to: "xyz"), "xabyZ")
    }

    func testApply_handlesMultiByteCharacters() {
        let source = "class Foo {\n    func bar() {\n        let s = \"héllo 👋\"; DispatchQueue.main.async { self.update() }\n    }\n}"
        let result = AutoFixer().fix(filePath: "Foo.swift", source: source)
        XCTAssertTrue(result.fixedSource.contains(
            "\"héllo 👋\"; DispatchQueue.main.async { [weak self] in guard let self else { return }; self.update() }"
        ))
    }

    // MARK: - Command

    private let leakySource = """
    class Foo {
        func bar() {
            DispatchQueue.main.async { self.update() }
        }
        func update() {}
    }
    """

    func testFixCommand_dryRunWritesNothing() throws {
        let dir = try makeTempDirectory()
        let file = dir.appendingPathComponent("Foo.swift")
        try leakySource.write(to: file, atomically: true, encoding: .utf8)

        var command = try Fix.parse([dir.path, "--dry-run"])
        try command.run()

        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), leakySource)
    }

    func testFixCommand_rewritesFilesAndRespectsExcludes() throws {
        let dir = try makeTempDirectory()
        let kept = dir.appendingPathComponent("Foo.swift")
        let legacy = dir.appendingPathComponent("Legacy")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let excluded = legacy.appendingPathComponent("Old.swift")
        try leakySource.write(to: kept, atomically: true, encoding: .utf8)
        try leakySource.write(to: excluded, atomically: true, encoding: .utf8)

        var command = try Fix.parse([dir.path, "--exclude", "Legacy"])
        try command.run()

        XCTAssertTrue(try String(contentsOf: kept, encoding: .utf8).contains("[weak self] in guard let self"))
        XCTAssertEqual(try String(contentsOf: excluded, encoding: .utf8), leakySource)
    }

    func testFixCommand_singleFile() throws {
        let dir = try makeTempDirectory()
        let file = dir.appendingPathComponent("Foo.swift")
        try leakySource.write(to: file, atomically: true, encoding: .utf8)

        var command = try Fix.parse([file.path])
        try command.run()

        XCTAssertTrue(try String(contentsOf: file, encoding: .utf8).contains("[weak self]"))
    }
}
