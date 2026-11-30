//
//  AutoFixer.swift
//  retainkit
//

import Foundation
import SwiftSyntax
import SwiftParser

// MARK: - Source Edit

/// A replacement of a UTF-8 byte range in a source file. An empty range is
/// an insertion.
struct SourceEdit: Sendable, Hashable {
    let range: Range<Int>
    let replacement: String

    static func insert(_ text: String, at position: AbsolutePosition) -> SourceEdit {
        SourceEdit(range: position.utf8Offset..<position.utf8Offset, replacement: text)
    }

    /// Replaces the token's text, keeping its trivia.
    static func replace(_ token: TokenSyntax, with text: String) -> SourceEdit {
        SourceEdit(
            range: token.positionAfterSkippingLeadingTrivia.utf8Offset
                ..< token.endPositionBeforeTrailingTrivia.utf8Offset,
            replacement: text
        )
    }
}

// MARK: - Fix Result

/// The outcome of fixing one file.
public struct FixResult: Sendable {
    public let filePath: String
    public let originalSource: String
    /// The source with every fix applied, or `originalSource` if nothing was fixed.
    public let fixedSource: String
    /// The issues that were fixed, in line order.
    public let fixedIssues: [LeakIssue]

    public var hasChanges: Bool { fixedSource != originalSource }
}

// MARK: - Auto Fixer

/// Rewrites closures that capture `self` strongly so they capture it weakly.
///
/// Only issues marked `isAutoFixable` are touched: a closure passed directly
/// to a known escaping API. The fix adds `[weak self]` and rebinds `self` on
/// the first line of the body, so the rest of the body is unchanged:
///
///     DispatchQueue.main.async {
///         self.reload()
///     }
///
/// becomes
///
///     DispatchQueue.main.async { [weak self] in
///         guard let self else { return }
///         self.reload()
///     }
///
/// Lines silenced with `// retainkit:ignore` are not fixed. If the fixed
/// source would not parse, the file is left as it was.
public struct AutoFixer {

    public init() {}

    /// Fixes one file's source. Nothing is written to disk.
    public func fix(filePath: String, source: String) -> FixResult {
        let unchanged = FixResult(
            filePath: filePath, originalSource: source, fixedSource: source, fixedIssues: []
        )

        let fixable = DetectionEngine().analyze(filePath: filePath, source: source)
            .issues
            .filter { !$0.fixEdits.isEmpty }
            .sorted { ($0.line, $0.column) < ($1.line, $1.column) }
        guard !fixable.isEmpty else { return unchanged }

        let fixed = Self.apply(fixable.flatMap(\.fixEdits), to: source)
        guard !Parser.parse(source: fixed).hasError else { return unchanged }

        return FixResult(
            filePath: filePath, originalSource: source, fixedSource: fixed, fixedIssues: fixable
        )
    }

    /// Fixes every Swift file under a directory. Nothing is written to disk.
    ///
    /// Files are chosen as `DetectionEngine.analyzeDirectory` chooses them.
    /// Returns one result per readable file, in alphabetical order.
    public func fixDirectory(
        _ directoryPath: String,
        excluding excludePatterns: [String] = ScanConfiguration.defaultExcludes,
        onFileError: (_ filePath: String, _ error: Error) -> Void = DetectionEngine.reportFileError
    ) throws -> [FixResult] {
        let files = try DetectionEngine().swiftFiles(
            under: URL(fileURLWithPath: directoryPath),
            excluding: ExcludeMatcher(patterns: excludePatterns)
        )
        return files.compactMap { url in
            do {
                let source = try String(contentsOf: url, encoding: .utf8)
                return fix(filePath: url.path, source: source)
            } catch {
                onFileError(url.path, error)
                return nil
            }
        }
    }

    /// Applies edits from the end of the file backwards, so earlier offsets
    /// stay valid. Edits never overlap: each closure's edits sit at its own
    /// opening brace, capture list and first statement.
    static func apply(_ edits: [SourceEdit], to source: String) -> String {
        var bytes = Array(source.utf8)
        let ordered = edits.enumerated().sorted {
            // Later positions first; at the same position, keep source order
            // by applying the later edit first.
            ($0.element.range.lowerBound, $0.offset) > ($1.element.range.lowerBound, $1.offset)
        }
        for (_, edit) in ordered {
            bytes.replaceSubrange(edit.range, with: Array(edit.replacement.utf8))
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}
