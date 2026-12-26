# RetainKit

Static memory leak detection for Swift. RetainKit reads your source with [SwiftSyntax](https://github.com/swiftlang/swift-syntax) and reports the patterns that most often cause retain cycles: closures that capture `self` strongly, timers and observers that are never cleaned up, strong delegates, and classes that hold each other.

It works on syntax alone. Nothing is compiled or run, so a scan takes well under a second for a typical module.

```
$ retainkit scan Sources
scanned 1 files in 0.0s
1 errors  ·  1 warnings  ·  0 hints

── Sources/ProfileViewModel.swift
   ● LC-W003 · :8
     Stored closure captures self
     onUpdate = { self.name = "loaded" }
     💡 Use [weak self] in the closure or make the property weak

   ▲ LC-W002 · :9
     Closure uses self without a capture list
     Task {
     💡 Add a [weak self] capture list
```

## Requirements

- macOS 13 or later
- Swift 6.0 or later (Xcode 16.1 or later)

## Install

Build from source:

```bash
git clone https://github.com/SaiPrasanthAmuluru/RetainKit.git
cd RetainKit
swift build -c release
```

The binary is at `.build/release/retainkit`. Copy it somewhere on your `PATH`, or run it in place with `swift run retainkit`.

## Usage

```bash
retainkit scan <path> [--json] [--fail-on-error] [--exclude <pattern> ...] [--config <file>]
retainkit fix <path> [--dry-run] [--exclude <pattern> ...] [--config <file>]
```

`fix` is described in [Fixing closures](#fixing-closures). The options below are for `scan`.

| Argument | Meaning |
|---|---|
| `<path>` | A Swift file, or a directory to scan recursively. |
| `--json` | Print the issues as a JSON array instead of text. |
| `--fail-on-error` | Exit with code 1 if any issue has severity `error`. |
| `--exclude <pattern>` | Skip matching files and directories. Repeat for several. |
| `--config <file>` | Read options from this file instead of `.retainkit.json`. |
| `--no-default-excludes` | Also scan `Pods`, `Carthage` and `DerivedData`. |

Without `--fail-on-error` the exit code is 0 whatever is found. Warnings and hints never change the exit code.

A file that cannot be read is reported on stderr and skipped; the rest of the directory is still scanned.

### In CI

```bash
retainkit scan Sources --fail-on-error
```

## Fixing closures

`retainkit fix` rewrites the closures that a scan marks as auto-fixable, so they capture `self` weakly:

```bash
retainkit fix Sources --dry-run   # list what would change
retainkit fix Sources             # change the files in place
```

```swift
// Before
DispatchQueue.main.async {
    self.reload()
}

// After
DispatchQueue.main.async { [weak self] in
    guard let self else { return }
    self.reload()
}
```

The `guard` keeps the rest of the body as it was. If `self` has been released by the time the closure runs, the closure does nothing.

A closure is fixed only when it is passed straight to a known escaping API (`async`, `Task`, `sink`, `dataTask`, …) and either has no capture list or captures a plain `[self]`. These are left for you:

- stored closures (LC-W003, LC-W007), timers, observers, delegates and cycles
- closures passed to unknown functions or to operators in a publisher chain
- closures that return a value, and a `Task` whose value is used, where `return` in the guard would not compile
- capture lists that rename `self`, such as `[owner = self]`
- closures with no `in` that use `$0`, where adding `[weak self] in` would make `$0` invalid
- lines with `// retainkit:ignore`

`fix` takes the same `--exclude`, `--config` and `--no-default-excludes` options as `scan`. If the fixed file would not parse, it is left unchanged. Review the diff before committing.

## Excluding files

A directory scan skips hidden directories (such as `.build`) and, by default, `Pods`, `Carthage` and `DerivedData`. Add your own patterns with `--exclude`:

```bash
retainkit scan . --exclude Tests --exclude "*.generated.swift" --exclude Sources/Legacy
```

| Pattern | Skips |
|---|---|
| `Tests` | Any file or directory named `Tests`, at any depth |
| `*.generated.swift` | Any file whose name matches, at any depth |
| `Sources/Legacy` | That directory, relative to the scanned directory |
| `Sources/*/Mocks` | `Mocks` inside any directory under `Sources` |

A pattern without `/` is matched against each file and directory name. A pattern with `/` is matched against the path relative to the scanned directory. `*`, `?` and `[abc]` are wildcards.

Excluded files are not read at all, so they take no part in cycle detection either.

Excludes apply to directory scans. A file passed directly, as in `retainkit scan Sources/Foo.swift`, is always scanned.

### Configuration file

To keep the patterns with the project, put a `.retainkit.json` in the directory you scan:

```json
{
  "exclude": ["Tests", "*.generated.swift", "Sources/Legacy"]
}
```

Patterns from the file and from `--exclude` are combined. `--config <file>` reads a different file. A `.retainkit.json` that is not valid, or a `--config` file that is missing or not valid, stops the scan with an error. This holds for a single-file scan too, although only `--config` is read there.

## Rules

| Code | Reported when | Severity |
|---|---|---|
| LC-W001 | A closure captures `[self]` strongly and is passed to an escaping API | error |
| LC-W002 | A closure uses `self` with no capture list and is passed to an escaping API | warning |
| LC-W003 | A closure that uses `self` is assigned to a property | error |
| LC-W004 | A `Timer` is created and the class never calls `invalidate()` on it | error |
| LC-W005 | A `NotificationCenter` observer is added and never removed | warning |
| LC-W006 | `x.delegate = self` where `delegate` is not known to be `weak` | warning |
| LC-W007 | A closure that uses `self` is passed to `append` or `insert` | warning |
| LC-W008 | Classes hold strong references to each other in a cycle | error |

Some findings are downgraded to **hint** because syntax alone cannot settle them:

- a closure passed to a function RetainKit does not know (see [Escaping](#escaping))
- a closure passed to a one-shot API such as `DispatchQueue.main.async` or `UIView.animate`, which runs it once and releases it
- a closure assigned to a local variable
- `delegate = self` when the delegate property is declared in another file
- a class that refers to its own type, such as `var next: Node?`

### Escaping

A closure can only retain `self` if it outlives the call it is passed to. RetainKit cannot see a parameter's `@escaping` attribute, so it decides by the name of the function being called:

- **Known non-escaping** (`map`, `filter`, `forEach`, `sync`, …): not reported.
- **Known escaping** (`Task`, `sink`, `dataTask`, `addObserver`, …): reported at the rule's severity.
- **One-shot** (`async`, `asyncAfter`, `notify`, `animate`, `transition`, `present`, `dismiss`): reported as a hint. These keep the closure only until it runs, so `self` lives a little longer but does not leak. `Task` is not one-shot, because its body can run for as long as it likes.
- **Anything else**: reported as a hint.

A Combine pipeline is the exception to the name rule. `map` on an array runs and returns, but `map` on a publisher is kept by the subscription, so every closure in a chain that contains a publisher (`$query`, `.publisher`, `Just(...)`) or a subscriber (`.sink`, `.assign`) is reported:

```swift
items.map { self.format($0) }                  // not reported

$query
    .map { self.normalise($0) }                // reported
    .sink { self.search($0) }                  // reported
    .store(in: &cancellables)
```

The lists are in [`KnownEscaping.swift`](Sources/RetainKitCore/KnownEscaping.swift).

### What is never reported

- Closures with `[weak self]` or `[unowned self]`, and closures nested inside one (unless it rebinds `self` strongly with `guard let self` first)
- Closures in `struct` and `enum` methods, where `self` is a value
- Closures that run immediately, such as `lazy var x: Foo = { ... }()`
- `weak`, `unowned`, `static` and computed properties, in cycle detection

## Suppressing a finding

Add a `// retainkit:ignore` comment. On a line of its own it silences the next line; after code it silences that line.

```swift
// retainkit:ignore
DispatchQueue.main.async { self.refresh() }

DispatchQueue.main.async { self.refresh() } // retainkit:ignore
```

## JSON output

`--json` prints one object per issue:

```json
{
  "kind": "LC-W003",
  "severity": "error",
  "file": "Sources/ProfileViewModel.swift",
  "line": 8,
  "column": 20,
  "message": "Stored closure captures self",
  "suggestion": "Use [weak self] in the closure or make the property weak",
  "isAutoFixable": false,
  "detectionTrail": [
    { "step": 1, "label": "Parsed file", "detail": "SwiftSyntax → AST" }
  ]
}
```

`detectionTrail` lists the steps that led to the finding. `isAutoFixable` marks the issues that `retainkit fix` rewrites.

## Using the engine as a library

The detection engine is a separate product, `RetainKitCore`, with no dependency on the command-line tool.

```swift
// Package.swift
.package(url: "https://github.com/SaiPrasanthAmuluru/RetainKit.git", branch: "main"),

// target dependencies
.product(name: "RetainKitCore", package: "RetainKit"),
```

```swift
import RetainKitCore

let engine = DetectionEngine()

// One file
let result = engine.analyze(filePath: path, source: source)
for issue in result.issues {
    print(issue.kind.rawValue, issue.line, issue.message)
}

// A directory, with reference cycles detected across files
let results = try engine.analyzeDirectory("Sources")

// Fixes, returned as new source; nothing is written to disk
let fix = AutoFixer().fix(filePath: path, source: source)
if fix.hasChanges {
    try fix.fixedSource.write(toFile: path, atomically: true, encoding: .utf8)
}
```

## Limitations

RetainKit reads syntax and resolves no types, so some results are approximate:

- **Escaping is decided by name.** A Combine chain is recognised by the publishers and subscribers written in it. A publisher held in a plain variable and transformed on a separate line (`let p = makePublisher(); p.map { ... }`) looks like a sequence and is not reported. Other reactive libraries and `AsyncSequence` are not recognised.
- **Cycles are between types, not instances.** Two classes that reference each other are reported even if no two instances ever do.
- **Extensions of types from other files** are treated as possible classes.
- **A type name declared in several files** is ambiguous in cycle detection and adds no edge.
- **Timers and observers** are checked per class. A timer needs `invalidate()` on the property or variable that holds it, or on the timer passed to its own block. A timer that is returned or passed on counts as cleaned up if the class calls `invalidate()` on anything; if the class never calls it, the timer is reported even though a caller may stop it. An `invalidate()` on something RetainKit cannot trace to a property or timer of the class, such as a method's parameter or an unrelated local variable, counts for every timer in the class, so it can hide a leak.
- **Notification centers** are recognised when spelled out or held in a property, variable or parameter declared as one; one returned from a function is not. A removal on a receiver RetainKit cannot trace, such as `strongSelf.center`, counts as cleanup. Removal must be a direct call: `tokens.forEach(center.removeObserver)` is not seen as cleanup.
- **Syntax newer than the parser** may not parse. The pinned parser is swift-syntax 604 (Swift 6.4); a project that depends on `RetainKitCore` may resolve any release from 600 to 604.

Treat errors as worth a look and hints as prompts, not proof.

## Development

```bash
swift build
swift test
```

Sources are split into two targets:

| Target | Path | Contents |
|---|---|---|
| `RetainKitCore` | `Sources/RetainKitCore` | Detection engine, visitors, reference graph, models |
| `retainkit` | `Sources/retainkit` | Command-line interface |

## License

RetainKit is available under the MIT License. See [LICENSE](LICENSE).
