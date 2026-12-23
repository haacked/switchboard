import Foundation
import Testing

/// Finds the app's reads of SB_ variables that a release build keeps. A session can start the installed app with
/// any environment, so a variable that makes the app click, type, fill a field, answer a dialog, or send a request
/// to sbd would let a session press Approve as the user. Every such read sits inside `#if DEBUG`, which `bin/bundle`'s
/// release build leaves out. Only the variables in `displayOnly` stay in a release build, because each one only
/// chooses what the app shows, draws, or when it quits.
enum ReleaseChannelAudit {
  struct Read: Equatable, CustomStringConvertible {
    var file: String
    var line: Int
    var name: String
    var inDebug: Bool
    var description: String { "Sources/\(file):\(line): \(name)" }
  }

  static let displayOnly: Set<String> = [
    "SB_SELECT", "SB_INBOX", "SB_ISSUES", "SB_LOOPS", "SB_SELF_DRIVING", "SB_SETTINGS", "SB_BOARD_CLICK",
    "SB_BOARD_SELECT", "SB_JUMP", "SB_SHEET", "SB_SHEET_GROUP", "SB_REPO_PICKER", "SB_DETAILS",
    "SB_HOVER", "SB_HOVER_REF", "SB_ORG_FILTER", "SB_GROUP_FILTER", "SB_ORGS", "SB_HISTORY", "SB_HISTORY_BACK",
    "SB_HISTORY_MENU", "SB_ACCOUNTS", "SB_SNAPSHOT", "SB_SNAPSHOT_APPEARANCE", "SB_SNAPSHOT_DELAY",
    "SB_SNAPSHOT_SIZE", "SB_SNAPSHOT_EXIT", "SB_QUIT_FILE", "SB_TEST_VISIBLE",
  ]

  /// Any quoted SB_ name in code. A read through a list or a constant also names the variable in a literal.
  static let read = try! NSRegularExpression(pattern: #""(SB_[A-Z0-9_]+)""#)

  /// Every SB_ name in one file's text, outside comments. A line is in a debug build only when an
  /// enclosing `#if DEBUG` holds it and no `#else` or `#elseif` of that `#if` has started.
  static func reads(file: String, text: String) -> [Read] {
    // One entry per open `#if`: whether that branch holds only debug code.
    var branches: [Bool] = []
    var found: [Read] = []
    for (index, raw) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
      let line = raw.trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("#if ") || line.hasPrefix("#if(") {
        let condition = line.dropFirst(3).trimmingCharacters(in: .whitespaces)
        branches.append(condition == "DEBUG")
        continue
      }
      if line.hasPrefix("#elseif") || line.hasPrefix("#else") {
        if !branches.isEmpty { branches[branches.count - 1] = false }
        continue
      }
      if line.hasPrefix("#endif") {
        _ = branches.popLast()
        continue
      }
      if line.hasPrefix("//") { continue }
      let range = NSRange(line.startIndex..., in: line)
      for match in read.matches(in: line, range: range) {
        guard let name = Range(match.range(at: 1), in: line).map({ String(line[$0]) }) else { continue }
        found.append(Read(file: file, line: index + 1, name: name, inDebug: branches.contains(true)))
      }
    }
    return found
  }

  static func appReads() throws -> [Read] {
    try SourceAudit.sourceFiles().filter { $0.file.hasPrefix(SourceAudit.app) }.flatMap {
      reads(file: $0.file, text: $0.text)
    }
  }

  static let bin = URL(fileURLWithPath: SourceAudit.sources).deletingLastPathComponent().appendingPathComponent("bin")
    .path
}

/// Stage 2 of the project write approval plan: the release app has no command-running self-test channel, and the
/// scripts that drive the app use the debug build.
@Suite struct AppCallerReleaseChannelTests {
  /// The channels that click, type, fill fields, answer dialogs, or send requests.
  static let remoteControls = [
    "SB_SHELL_TEST", "SB_TERMINAL_TEST", "SB_DRAFT_TEST", "SB_DROP_TEST", "SB_TERMINAL_DROP_TEST", "SB_KEY_TEST",
    "SB_SLASH_TEST", "SB_WAKE_TEST", "SB_ITEMS_TEST", "SB_ACCOUNTS_CHOOSE", "SB_ACCOUNTS_MOVE", "SB_ACCOUNTS_CONFIRM",
    "SB_ACCOUNT_MOVE", "SB_GROUP_ACCOUNT", "SB_SEARCH",
  ]

  // MARK: The app's sources

  @Test func aReleaseBuildReadsOnlyTheVariablesThatChooseWhatTheAppShows() throws {
    let kept = try ReleaseChannelAudit.appReads().filter {
      !$0.inDebug && !ReleaseChannelAudit.displayOnly.contains($0.name)
    }

    #expect(kept.isEmpty, "\(kept.map(\.description).joined(separator: "\n"))")
  }

  /// Each remote control must still be read somewhere, or the scan above would pass because it found nothing.
  @Test(arguments: AppCallerReleaseChannelTests.remoteControls)
  func eachRemoteControlIsReadOnlyInADebugBuild(_ name: String) throws {
    let reads = try ReleaseChannelAudit.appReads().filter { $0.name == name }

    let kept = reads.filter { !$0.inDebug }
    #expect(!reads.isEmpty, "the app no longer reads \(name)")
    #expect(kept.isEmpty, "\(kept.map(\.description))")
  }

  @Test func noRemoteControlIsDisplayOnly() {
    #expect(Set(Self.remoteControls).isDisjoint(with: ReleaseChannelAudit.displayOnly))
  }

  // MARK: The scripts that drive the app

  /// `bin/test-gui` and `bin/screenshots` drive the app through the channels above, so they run the debug build.
  @Test(arguments: ["test-gui", "screenshots"])
  func aScriptThatDrivesTheAppBuildsNoRelease(_ script: String) throws {
    let text = try String(contentsOfFile: "\(ReleaseChannelAudit.bin)/\(script)", encoding: .utf8)
    let lines = text.split(separator: "\n").map(String.init).filter {
      !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#")
    }

    let release = lines.filter {
      $0.range(of: #"(-c|--configuration)[ =]+release"#, options: .regularExpression) != nil
    }

    #expect(release.isEmpty, "\(release)")
    #expect(lines.contains { $0.contains("swift build --show-bin-path") }, "no debug bin folder in \(script)")
  }

  // MARK: The scanner

  @Test func aReadInsideIfDebugIsInADebugBuild() {
    let text = "#if DEBUG\n  let f = ProcessInfo.processInfo.environment[\"SB_SHELL_TEST\"]\n#endif"

    #expect(ReleaseChannelAudit.reads(file: "x.swift", text: text).map(\.inDebug) == [true])
  }

  @Test func aReadInsideANestedIfOfIfDebugIsInADebugBuild() {
    let text = "#if DEBUG\n#if os(macOS)\n  if env[\"SB_KEY_TEST\"] != nil {}\n#endif\n#endif"

    #expect(ReleaseChannelAudit.reads(file: "x.swift", text: text).map(\.inDebug) == [true])
  }

  @Test(arguments: [
    "let f = env[\"SB_SHELL_TEST\"]",
    "#if DEBUG\n#else\nlet f = env[\"SB_SHELL_TEST\"]\n#endif",
    "#if DEBUG\n#elseif os(macOS)\nlet f = env[\"SB_SHELL_TEST\"]\n#endif",
    "#if !DEBUG\nlet f = env[\"SB_SHELL_TEST\"]\n#endif",
    "#if os(macOS)\nlet f = env[\"SB_SHELL_TEST\"]\n#endif",
    "#if DEBUG\n#endif\nlet f = env[\"SB_SHELL_TEST\"]",
    "#if DEBUG || RELEASE\nlet f = env[\"SB_SHELL_TEST\"]\n#endif",
    "let f = getenv(\"SB_SHELL_TEST\")",
  ])
  func aReadOutsideIfDebugIsInAReleaseBuild(_ text: String) {
    let reads = ReleaseChannelAudit.reads(file: "x.swift", text: text)

    #expect(reads.map(\.name) == ["SB_SHELL_TEST"])
    #expect(reads.map(\.inDebug) == [false])
  }

  @Test func aCommentThatNamesAVariableIsNoRead() {
    let text = "/// SB_SHELL_TEST=<folder> makes env[\"SB_SHELL_TEST\"] run commands."

    #expect(ReleaseChannelAudit.reads(file: "x.swift", text: text).isEmpty)
  }

  /// `BackgroundLaunch.hooks` reads its names through a list, so the scan counts a quoted name as a read.
  @Test func aNameInAListThatTheAppReadsIsInAReleaseBuild() {
    let text = "static let hooks = [\"SB_SHELL_TEST\"]\nlet on = hooks.contains { env[$0] != nil }"

    #expect(ReleaseChannelAudit.reads(file: "x.swift", text: text).map(\.inDebug) == [false])
  }
}
