import Foundation
import SwitchboardCore

/// How sbd starts git in a repository that someone else made. A package can bring a repository, and git runs commands
/// that the config, the attributes, and the hooks of a repository name. Only `Service.untrustedGit` makes this value.
///
/// - The settings of the repository are all on the list of `ToolsGitText`. None of them names a command, apart from
///   `core.fsmonitor`, which this turns off.
/// - A git filter of the user's own config doesn't run either. The attributes of the repository say which files it
///   gets, and git LFS writes into the git folder.
/// - git starts no hook, connects to nothing, and writes nothing.
struct UntrustedGit {
  /// Where git reads the repository. Another repository needs an `UntrustedGit` of its own.
  let site: any SessionSite

  /// The settings that apply to every repository. `git status` with `core.untrackedCache` and `git diff` with
  /// `diff.autoRefreshIndex` write the index.
  fileprivate static let settings = [
    ("core.fsmonitor", "false"), ("core.hooksPath", "/dev/null"), ("core.untrackedCache", "false"),
    ("diff.autoRefreshIndex", "false"),
  ]

  fileprivate init(_ base: any SessionSite, settings: [(String, String)]) {
    site = CheckedSite(base, machine: UntrustedMachine(base: base.machine, settings: settings))
  }
}

extension Service {
  /// git for the repository that it finds in `folder` with `options`, which come before git's command. It throws
  /// when the config of the repository holds a setting that the clone of a tool doesn't have.
  func untrustedGit(_ folder: String, _ options: [String] = [], at base: any SessionSite) throws -> UntrustedGit {
    // `git config` runs no command that the config names.
    let reader = UntrustedGit(base, settings: UntrustedGit.settings)
    let fields = try gitOutput(
      folder, options + ["config", "--list", "--show-scope", "--name-only", "-z"], at: reader.site
    ).split(separator: "\0").map(String.init)
    let settings = stride(from: 0, to: fields.count - 1, by: 2).map { (scope: fields[$0], name: fields[$0 + 1]) }
    // A git before 2.31 doesn't read the variables that hold the settings.
    guard fields.count.isMultiple(of: 2),
      UntrustedGit.settings.allSatisfy({ own in
        settings.contains { $0.scope == "command" && $0.name == own.0.lowercased() }
      })
    else { throw APIError("git doesn't take the settings that keep it from running a command there.") }
    // Apple's git reports the config file that comes with it as `unknown`.
    let own = ["unknown", "system", "global", "command"]
    let theirs = settings.filter { !own.contains($0.scope) }.map(\.name)
    // `core.worktree` names a folder and no command.
    if let setting = ToolsGitText.unknownSetting(theirs, isModule: true) {
      throw APIError("its config has the setting \(setting), which the clone didn't write.")
    }
    let filters = Set(settings.map(\.name).filter { $0.hasPrefix("filter.") }.compactMap(Self.subsection))
    return UntrustedGit(
      base,
      settings: UntrustedGit.settings
        + filters.sorted().flatMap { name in
          [("clean", ""), ("process", ""), ("smudge", ""), ("required", "false")].map {
            ("filter.\(name).\($0.0)", $0.1)
          }
        })
  }

  /// The part of a setting's name between the first and the last dot, or nil when it has none.
  private static func subsection(_ name: String) -> String? {
    let parts = name.split(separator: ".", omittingEmptySubsequences: false)
    return parts.count > 2 ? parts[1..<(parts.count - 1)].joined(separator: ".") : nil
  }
}

/// A machine that changes how `base` runs a program. It does everything else as `base` does.
protocol WrappingMachine: Machine {
  var base: any Machine { get }
}

extension WrappingMachine {
  func read(_ path: String, from offset: UInt64, count: Int?) -> Data? { base.read(path, from: offset, count: count) }
  func size(_ path: String) -> UInt64? { base.size(path) }
  func exists(_ path: String) -> Bool { base.exists(path) }
  func isFolder(_ path: String) -> Bool { base.isFolder(path) }
  func modified(_ path: String) -> Date? { base.modified(path) }
  func list(_ folder: String) -> [String] { base.list(folder) }
  func createFolder(_ path: String) throws { try base.createFolder(path) }
  func signal(_ pid: Int, _ signal: Int32) { base.signal(pid, signal) }
}

/// A machine where each git command gets the settings, which come before those of every config file, and reads only
/// what is on the disk.
private struct UntrustedMachine: WrappingMachine {
  let base: any Machine
  let settings: [(String, String)]

  func run(
    _ executable: String, _ args: [String], env: [String: String]?, input: Data?, timeout: Double?
  ) throws -> CommandResult {
    var env = env ?? ProcessInfo.processInfo.environment
    // git otherwise fetches an object that a partial clone lacks. An older git doesn't know `GIT_NO_LAZY_FETCH`, and
    // the empty list of protocols stops its fetch.
    env.merge(["GIT_OPTIONAL_LOCKS": "0", "GIT_NO_LAZY_FETCH": "1", "GIT_ALLOW_PROTOCOL": ""]) { $1 }
    let first = env["GIT_CONFIG_COUNT"].flatMap(Int.init) ?? 0
    for (index, setting) in settings.enumerated() {
      env["GIT_CONFIG_KEY_\(first + index)"] = setting.0
      env["GIT_CONFIG_VALUE_\(first + index)"] = setting.1
    }
    env["GIT_CONFIG_COUNT"] = "\(first + settings.count)"
    return try base.run(executable, args, env: env, input: input, timeout: timeout)
  }
}
