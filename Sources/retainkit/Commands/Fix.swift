//
//  Fix.swift
//  retainkit
//

import ArgumentParser
import Foundation
import RetainKitCore

/// Adds `[weak self]` to the closures that `scan` marks as auto-fixable.
struct Fix: ParsableCommand {

    static let configuration = CommandConfiguration(
        abstract: "Add [weak self] to closures that RetainKit can fix.",
        discussion: """
            Rewrites closures passed straight to a known escaping API, such as \
            DispatchQueue.main.async or Task, to capture self weakly and rebind it \
            with `guard let self else { return }`. Other findings are left for you \
            to fix. Files are changed in place; use --dry-run to list the changes first.
            """
    )

    @Argument(help: "Path to a Swift file or project directory.")
    var path: String

    @Flag(name: .long, help: "List what would be fixed without changing any file.")
    var dryRun: Bool = false

    @OptionGroup var selection: FileSelectionOptions

    mutating func run() throws {
        let url = URL(fileURLWithPath: path)

        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw ValidationError("Path not found: \(path)")
        }

        let fixer = AutoFixer()
        let results: [FixResult]

        if isDirectory.boolValue {
            results = try fixer.fixDirectory(path, excluding: try selection.excludePatterns(for: url))
        } else {
            // As in `scan`, a file named directly is always read.
            _ = try selection.loadConfiguration(in: nil)
            let source = try String(contentsOf: url, encoding: .utf8)
            results = [fixer.fix(filePath: path, source: source)]
        }

        let changed = results.filter(\.hasChanges)
        for result in changed {
            if !dryRun {
                try result.fixedSource.write(
                    to: URL(fileURLWithPath: result.filePath), atomically: true, encoding: .utf8
                )
            }
            print("── \(result.filePath)")
            for issue in result.fixedIssues {
                print("   \(issue.kind.rawValue) · :\(issue.line)  \(issue.codeSnippet)")
            }
            print("")
        }

        let closures = changed.reduce(0) { $0 + $1.fixedIssues.count }
        let verb = dryRun ? "would fix" : "fixed"
        print("\(verb) \(closures) closures in \(changed.count) of \(results.count) files")
    }
}
