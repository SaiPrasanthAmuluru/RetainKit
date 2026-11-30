//
//  FileSelectionOptions.swift
//  retainkit
//

import ArgumentParser
import Foundation
import RetainKitCore

/// The options that choose which files in a directory are read, shared by
/// `scan` and `fix`.
struct FileSelectionOptions: ParsableArguments {

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Skip files and directories matching this pattern in a directory scan. Repeat for several.",
            discussion: """
                A pattern without "/" matches a file or directory name at any depth \
                (Tests, *.generated.swift). A pattern with "/" is matched against the \
                path relative to the scanned directory (Sources/Legacy).
                """,
            valueName: "pattern"
        )
    )
    var exclude: [String] = []

    @Option(
        name: .long,
        help: ArgumentHelp(
            "Path to a configuration file. Defaults to .retainkit.json in the scanned directory.",
            valueName: "file"
        )
    )
    var config: String?

    @Flag(name: .long, help: "Also scan Pods, Carthage and DerivedData.")
    var noDefaultExcludes: Bool = false

    /// Reads `--config` if given, else `.retainkit.json` in `directory`.
    /// Returns nil when neither exists.
    func loadConfiguration(in directory: URL?) throws -> ScanConfiguration? {
        do {
            if let config {
                return try ScanConfiguration.load(from: URL(fileURLWithPath: config))
            }
            return try directory.flatMap { try ScanConfiguration.loadIfPresent(in: $0) }
        } catch {
            throw ValidationError(error.localizedDescription)
        }
    }

    /// Combines the built-in excludes, the configuration file and `--exclude`.
    func excludePatterns(for directory: URL) throws -> [String] {
        let configuration = try loadConfiguration(in: directory)

        return (noDefaultExcludes ? [] : ScanConfiguration.defaultExcludes)
            + (configuration?.exclude ?? [])
            + exclude
    }
}
