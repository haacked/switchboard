import Foundation

/// A command that the user can type after `/` in a session's claude.
public struct SlashCommand: Codable, Equatable, Sendable {
  public enum Source: String, Codable, Sendable {
    /// The transcript's latest skill listing, which lists what the model may call.
    case listing
    /// A skill or command file in the account's or the cwd's folders.
    case scan
    case builtIn
  }

  public let name: String
  public let description: String?
  public let source: Source
  /// The gate's label of the command, which sbd sets only for a Manager conversation or the operator. It is nil
  /// for a command that the gate lets through without a label, and for a built-in.
  public var label: SkillLabel?

  /// Claude Code's own commands that the listing never carries. The bundled
  /// skills, such as `init` and `code-review`, are in the listing.
  public static let builtIns: [SlashCommand] = [
    ("add-dir", "Add a working folder to the session"),
    ("agents", "Create or manage subagents"),
    ("clear", "Start a new conversation with empty context"),
    ("compact", "Summarize the conversation to free up context"),
    ("config", "Open Claude Code's settings"),
    ("context", "Show how much of the context window is in use"),
    ("doctor", "Check the Claude Code installation and settings"),
    ("export", "Export the conversation as plain text"),
    ("help", "Show help and the available commands"),
    ("hooks", "Show the hook configuration"),
    ("mcp", "Manage the MCP server connections"),
    ("memory", "Edit CLAUDE.md files and auto memory"),
    ("model", "Switch the model"),
    ("permissions", "Manage the tool permission rules"),
    ("resume", "Resume another conversation"),
    ("rewind", "Rewind the conversation or the code to an earlier point"),
    ("status", "Show the version, model, account, and connectivity"),
    ("usage", "Show the plan's usage limits and the session's cost"),
  ].map { SlashCommand(name: $0.0, description: $0.1, source: .builtIn) }

  /// Whether `prompt` runs one of Claude Code's built-in commands, such as `/compact`, with or without arguments.
  /// Claude Code sends no UserPromptSubmit for one. A skill or a custom command does not count, because it sends a
  /// prompt.
  public static func isBuiltIn(prompt: String) -> Bool {
    guard let name = SkillCommand.name(inPrompt: prompt) else { return false }
    return builtIns.contains { $0.name == name }
  }
}

/// Reads the `skill_listing` attachments that claude writes to its
/// transcript: an initial listing at each launch, then deltas that add skills
/// or change their descriptions.
public enum SkillListing {
  /// The folded listing of one transcript, and the byte just past the last
  /// line that the fold read.
  public struct State: Equatable, Sendable {
    /// Nil when the transcript holds no listing.
    public var commands: [SlashCommand]?
    public var offset: UInt64 = 0

    public init() {}
  }

  /// How much of one transcript a read got before it ended, so that a later read goes on from there.
  /// A read that goes on after its request failed can save here while the next request reads.
  public final class SavedWalk: @unchecked Sendable {
    private let lock = NSLock()
    private var walk: Walk?

    public init() {}

    /// The saved walk when it read the path with the bytes of `path` and the file, which is `size` long, is not
    /// shorter than the walk last found it. It removes any other walk. A Linux host can hold two paths that Swift
    /// compares as equal strings.
    fileprivate func usable(for path: String, size: UInt64) -> Walk? {
      lock.withLock {
        if let saved = walk, !saved.path.utf8.elementsEqual(path.utf8) || size < saved.size { walk = nil }
        return walk
      }
    }

    fileprivate func save(_ walk: Walk) { lock.withLock { self.walk = walk } }

    fileprivate func clear() { lock.withLock { walk = nil } }
  }

  fileprivate struct Walk {
    var path: String
    /// Its offset is the byte just past the last whole line that the walk covers. It holds no listing while the walk
    /// still needs earlier lines, and its offset means nothing while `endsInPartialLine` is true.
    var state: State
    /// How far back the walk read. Its offset is 0 when the walk needs no earlier line.
    var back: Transcript.BackwardPosition
    /// Whether the walk began at a last line that had no new line yet, and has not reached that line's start.
    var endsInPartialLine: Bool
    /// The listings that the walk found while it still needs earlier lines, last one first.
    var found: [JSON] = []
    /// The bytes after the state's offset that the walk read and that no new line ends yet.
    var unfinished = Data()
    /// The size of the file when a read last went on with the walk. It can be past the bytes that the walk read.
    var size: UInt64

    /// A walk that needs no earlier line than those that `state` covers.
    init(path: String, covering state: State, size: UInt64) {
      self.path = path
      self.state = state
      back = Transcript.BackwardPosition(offset: 0)
      endsInPartialLine = false
      self.size = size
    }

    /// A walk that starts at the end of the file.
    init(path: String, size: UInt64, endsInPartialLine: Bool) {
      self.path = path
      state = State()
      state.offset = size
      back = Transcript.BackwardPosition(offset: size)
      self.endsInPartialLine = endsInPartialLine
      self.size = size
    }
  }

  private enum WalkRead {
    /// `shorter` is a read that found the file shorter than the size that the walk reads to.
    case done, failed, shorter
  }

  private static let marker = Data(#""skill_listing""#.utf8)
  /// The most bytes that a read of new lines asks a machine for at once.
  private static let maxForwardRead: UInt64 = 1 << 20
  private static let newline = UInt8(ascii: "\n")

  /// The listing's items, one per entry of `names`, in that order. A name's
  /// item is the first line that is `- <name>` followed by the end of the
  /// line, ":", ": ", or " (". So the item of a plugin skill such as
  /// `a:b` is not taken for the item of `a`. An item's description is the
  /// text after the name, its optional plugin in parentheses, and ": ", on
  /// the item's first line only.
  public static func items(_ attachment: JSON) -> [SlashCommand] {
    let lines = (attachment["content"]?.string ?? "").components(separatedBy: "\n")
    return (attachment["names"]?.array ?? []).compactMap(\.string).map { name in
      let head = "- \(name)"
      let line = lines.first { line in
        guard line.hasPrefix(head) else { return false }
        let rest = line.dropFirst(head.count)
        return rest.isEmpty || rest == ":" || rest.hasPrefix(": ") || rest.hasPrefix(" (")
      }
      return SlashCommand(
        name: name, description: line.flatMap { description($0.dropFirst(head.count)) }, source: .listing)
    }
  }

  private static func description(_ afterName: Substring) -> String? {
    var rest = afterName
    if rest.hasPrefix(" ("), let close = rest.firstIndex(of: ")") { rest = rest[rest.index(after: close)...] }
    guard rest.hasPrefix(": ") else { return nil }
    let text = rest.dropFirst(2).trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : text
  }

  /// Folds the transcript's listings into `state`. Without `offset`, it starts
  /// over and reads back from the end to the last initial listing. With
  /// `offset`, it folds the lines after it into `state`, and starts over when
  /// the file is shorter than `offset`. It folds only lines that end in a new
  /// line, because claude can be writing the last one.
  ///
  /// It returns false when a read of the machine failed. With `offset`, a
  /// failed size or a failed read of the lines after `offset` leaves `state`
  /// as it was. Every other failed read leaves no listing at offset 0. So a
  /// failed read with `offset` that changes `state` found the file shorter
  /// than `offset`. The caller must not keep the state of a failed read for
  /// a later read from its offset.
  ///
  /// A read goes on from the walk in `saved` when that walk read `path` and the file is as long as that walk last
  /// found it, or longer. It removes any other walk from `saved`. With a usable `offset`, it goes on from the walk
  /// only when the walk needs no earlier line and ends at `offset` or later. It saves its own walk in `saved`, also
  /// when a read failed.
  public static func read(
    _ path: String, from offset: UInt64? = nil, into state: inout State, on machine: any Machine,
    saved: SavedWalk? = nil
  ) -> Bool {
    guard let size = machine.size(path) else {
      if offset == nil { state = State() }
      return false
    }
    let known = offset.flatMap { offset -> Walk? in
      guard offset <= size else { return nil }
      var covered = state
      covered.offset = offset
      return Walk(path: path, covering: covered, size: size)
    }
    guard let read = resume(path, size: size, known: known, on: machine, saved: saved) else {
      if known == nil { state = State() }
      return false
    }
    state = read
    return true
  }

  /// Goes on from `known`, which stands for the caller's state, or from the walk in `saved`. It begins a new walk when
  /// neither can be used, and when the file became shorter while it read, because the lines that it read can be gone.
  /// It returns nil when a read of the machine failed.
  private static func resume(
    _ path: String, size: UInt64, known: Walk?, on machine: any Machine, saved: SavedWalk?
  ) -> State? {
    // Another thread can save a walk at any time, so one call checks the walk and takes it.
    let usable = saved?.usable(for: path, size: size)
    guard size > 0 else { return State() }
    let earlier = usable.flatMap { walk -> Walk? in
      guard let known else { return walk }
      return walk.back.offset == 0 && walk.state.offset >= known.state.offset ? walk : nil
    }
    func startOverWhenShorter() -> State? {
      // The file can have grown again since the short read, so its size does not show that the walk's lines are gone.
      saved?.clear()
      guard let now = machine.size(path), now < size else { return nil }
      return resume(path, size: now, known: nil, on: machine, saved: saved)
    }
    var walk: Walk
    var read: WalkRead
    if let start = earlier ?? known {
      walk = start
      walk.size = size
      // A later read must find a file that became shorter than `size`, also when this one gets nothing.
      saved?.save(walk)
      read = readBack(&walk, on: machine, saved: saved)
      if read == .done { read = readForward(&walk, to: size, on: machine, saved: saved) }
    } else {
      guard let last = machine.read(path, from: size - 1, count: 1) else { return nil }
      // A read that got no byte found the file shorter than `size`, and does not show how the file ends.
      guard let byte = last.first else { return startOverWhenShorter() }
      walk = Walk(path: path, size: size, endsInPartialLine: byte != newline)
      // A later read then does not ask for the last byte again when this one gets no chunk.
      saved?.save(walk)
      read = readBack(&walk, on: machine, saved: saved)
    }
    switch read {
    case .done: return walk.state
    case .failed: return nil
    case .shorter: return startOverWhenShorter()
    }
  }

  /// Reads back from `walk.back` to the last initial listing, and saves the walk after each chunk. A half-written last
  /// line becomes the walk's unfinished bytes. A chunk with fewer bytes than the read asked for found the file shorter
  /// than the walk's size.
  private static func readBack(_ walk: inout Walk, on machine: any Machine, saved: SavedWalk?) -> WalkRead {
    var reader = Transcript.BackwardReader(walk.path, at: walk.back, on: machine)
    while walk.back.offset > 0 {
      guard let lines = reader.next() else { return reader.cameShort ? .shorter : .failed }
      walk.back = reader.position
      for (line, start) in lines {
        if walk.endsInPartialLine {
          walk.endsInPartialLine = false
          walk.state.offset = start
          walk.unfinished = line
          continue
        }
        guard let attachment = listing(line) else { continue }
        walk.found.append(attachment)
        if isInitial(attachment) {
          walk.back = Transcript.BackwardPosition(offset: 0)
          break
        }
      }
      if walk.back.offset == 0 {
        for attachment in walk.found.reversed() { apply(attachment, to: &walk.state.commands) }
        walk.found = []
      }
      saved?.save(walk)
    }
    return .done
  }

  /// Folds the whole lines from the walk's offset to `size` into its state. Each read is twice the size of the one
  /// before, up to `maxForwardRead`, and the walk is saved after each one, so a slow host gets further on each attempt.
  /// A read that got no bytes found the file shorter than `size`.
  private static func readForward(
    _ walk: inout Walk, to size: UInt64, on machine: any Machine, saved: SavedWalk?
  ) -> WalkRead {
    var count: UInt64 = 1 << 16
    while walk.state.offset + UInt64(walk.unfinished.count) < size {
      let position = walk.state.offset + UInt64(walk.unfinished.count)
      guard let chunk = machine.read(walk.path, from: position, count: Int(min(count, size - position))) else {
        return .failed
      }
      guard !chunk.isEmpty else { return .shorter }
      count = min(count * 2, maxForwardRead)
      walk.unfinished.append(chunk)
      if let last = chunk.lastIndex(of: newline) {
        let tail = chunk[chunk.index(after: last)...]
        let whole = walk.unfinished.dropLast(tail.count)
        for line in whole.split(separator: newline) {
          if let attachment = listing(Data(line)) { apply(attachment, to: &walk.state.commands) }
        }
        walk.state.offset += UInt64(whole.count)
        walk.unfinished = Data(tail)
      }
      saved?.save(walk)
    }
    return .done
  }

  /// The attachment of a listing line of the main conversation. Subagents
  /// write sidechain lines.
  private static func listing(_ line: Data) -> JSON? {
    guard line.range(of: marker) != nil, let object = try? JSONCoding.decoder.decode(JSON.self, from: line),
      object["type"]?.string == "attachment", object["isSidechain"]?.bool != true,
      let attachment = object["attachment"], attachment["type"]?.string == "skill_listing"
    else { return nil }
    return attachment
  }

  private static func isInitial(_ attachment: JSON) -> Bool { attachment["isInitial"]?.bool == true }

  /// An initial listing replaces the set. A delta upserts its items by name.
  private static func apply(_ attachment: JSON, to commands: inout [SlashCommand]?) {
    var current = isInitial(attachment) ? [] : commands ?? []
    for item in items(attachment) {
      if let i = current.firstIndex(where: { $0.name == item.name }) {
        current[i] = item
      } else {
        current.append(item)
      }
    }
    commands = current
  }
}

/// A skill or a legacy command file, read from its frontmatter.
public struct ScannedSkill: Equatable, Sendable {
  /// The folder that a file came from, in the order of `SkillFolders.scan`.
  public enum Origin: Sendable {
    case accountSkill
    case cwdSkill
    case accountCommand
    case cwdCommand
  }

  public let name: String
  public let description: String?
  /// False when the frontmatter says `user-invocable: false`.
  public let userInvocable: Bool
  /// False when the frontmatter says `disable-model-invocation: true`.
  public let modelInvocable: Bool
  /// The file's path as the scan built it, without resolving links.
  public let path: String
  public let origin: Origin
}

/// Reads the skill and command folders that Claude Code loads for a session.
public enum SkillFolders {
  /// The skills in `<folder>/skills/*/SKILL.md` and the commands in
  /// `<folder>/commands/*.md` of the account and of `<cwd>/.claude`, in the
  /// order in which Claude Code picks among entries of one name: a skill
  /// before a command, and the account's before the cwd's.
  public static func scan(account: String, cwd: String, on machine: any Machine) -> [ScannedSkill] {
    let folders: [(folder: String, skill: ScannedSkill.Origin, command: ScannedSkill.Origin)] = [
      (account, .accountSkill, .accountCommand), ("\(cwd)/.claude", .cwdSkill, .cwdCommand),
    ]
    let skills = folders.flatMap { folder, origin, _ in self.skills(in: folder, origin: origin, on: machine) }
    let commands = folders.flatMap { folder, _, origin in self.commands(in: folder, origin: origin, on: machine) }
    return skills + commands
  }

  /// The skills in `<folder>/skills/*/SKILL.md`, sorted by folder name.
  static func skills(in folder: String, origin: ScannedSkill.Origin, on machine: any Machine) -> [ScannedSkill] {
    machine.list("\(folder)/skills").sorted().compactMap { name in
      let path = "\(folder)/skills/\(name)/SKILL.md"
      return headText(path, on: machine).map { skill($0, named: name, path: path, origin: origin) }
    }.filter { !$0.name.isEmpty }
  }

  /// The commands in `<folder>/commands/*.md`, sorted by file name.
  static func commands(in folder: String, origin: ScannedSkill.Origin, on machine: any Machine) -> [ScannedSkill] {
    machine.list("\(folder)/commands").filter { $0.hasSuffix(".md") }.sorted().compactMap { file in
      let path = "\(folder)/commands/\(file)"
      return headText(path, on: machine).map { skill($0, named: String(file.dropLast(3)), path: path, origin: origin) }
    }.filter { !$0.name.isEmpty }
  }

  /// The frontmatter and the first body line fit well inside this many bytes.
  private static let maxFileBytes = 64 << 10

  /// The file's first 64 KiB, or nil when it can't be read. A repo can
  /// commit a skill as a symlink to a device such as /dev/zero, which never
  /// reaches its end.
  public static func head(_ path: String, on machine: any Machine) -> Data? {
    machine.read(path, from: 0, count: maxFileBytes)
  }

  private static func headText(_ path: String, on machine: any Machine) -> String? {
    head(path, on: machine).map { String(decoding: $0, as: UTF8.self) }
  }

  /// The `skillOverrides` of the account's settings.json, from skill name to
  /// a state such as "off".
  public static func overrides(account: String, on machine: any Machine) -> [String: String] {
    guard let text = machine.text("\(account)/settings.json"),
      let overrides = JSON.parse(text)?["skillOverrides"]?.object
    else { return [:] }
    return overrides.compactMapValues(\.string)
  }

  /// A file has frontmatter only when its first line is `---`. The
  /// frontmatter ends at the next `---` line. Its `name` replaces `fallback`
  /// for a skill. A command is always named after its file, as in Claude Code.
  static func skill(_ text: String, named fallback: String, path: String, origin: ScannedSkill.Origin) -> ScannedSkill {
    let isCommand = origin == .accountCommand || origin == .cwdCommand
    let lines = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingPrefix("\u{FEFF}")
      .components(separatedBy: "\n")
    var scalars: [String: String] = [:]
    var body = lines[...]
    if lines.first == "---", let close = lines.dropFirst().firstIndex(of: "---") {
      scalars = YAMLScalars.read(lines[1..<close].joined(separator: "\n"))
      body = lines[(close + 1)...]
    }
    func trimmed(_ text: Substring?) -> String? {
      text.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 }
    }
    let name = isCommand ? nil : trimmed(scalars["name"]?[...])
    let described = trimmed(scalars["description"]?.split(separator: "\n").first)
    return ScannedSkill(
      name: name ?? fallback,
      description: described ?? body.lazy.compactMap { trimmed($0[...]) }.first,
      userInvocable: scalars["user-invocable"]?.lowercased() != "false",
      modelInvocable: scalars["disable-model-invocation"]?.lowercased() != "true", path: path, origin: origin)
  }
}

public enum SlashCommands {
  /// The rows that the user can type. With a listing: its items, less those
  /// whose file says `user-invocable: false`, plus the scanned entries that
  /// the listing leaves out because the model can't call them. Without one:
  /// every scanned entry that the user can call. Then the built-ins whose
  /// names are still free. A name that `skillOverrides` turns off is left
  /// out. Among scanned entries of one name, the first one in scan order
  /// decides.
  public static func merge(
    listing: [SlashCommand]?, scanned: [ScannedSkill], overrides: [String: String]
  ) -> [SlashCommand] {
    var files: [String: ScannedSkill] = [:]
    var winners: [ScannedSkill] = []
    for skill in scanned where files[skill.name] == nil {
      files[skill.name] = skill
      winners.append(skill)
    }
    let typeable = winners.filter(\.userInvocable)

    var rows: [SlashCommand] = []
    var taken: Set<String> = []
    func add(_ command: SlashCommand) {
      guard overrides[command.name] != "off", taken.insert(command.name).inserted else { return }
      rows.append(command)
    }
    func row(_ skill: ScannedSkill) -> SlashCommand {
      SlashCommand(name: skill.name, description: skill.description, source: .scan)
    }

    if let listing {
      for item in listing where files[item.name]?.userInvocable != false {
        add(
          SlashCommand(
            name: item.name, description: item.description ?? files[item.name]?.description, source: .listing))
      }
      // The override "user-invocable-only" hides a skill from the listing and keeps it in the `/` menu.
      for skill in typeable where !skill.modelInvocable || overrides[skill.name] == "user-invocable-only" {
        add(row(skill))
      }
    } else {
      typeable.forEach { add(row($0)) }
    }
    SlashCommand.builtIns.forEach(add)
    return rows
  }

  private static let separators: Set<Character> = [":", "-", "_"]

  /// The commands whose names hold `query`, ignoring case: first the names
  /// that start with it, then those where a part after ":", "-", or "_"
  /// starts with it, then the rest. Each group sorts by name.
  public static func rank(_ commands: [SlashCommand], query: String) -> [SlashCommand] {
    let query = query.lowercased()
    func tier(_ name: String) -> Int? {
      let name = name.lowercased()
      if name.hasPrefix(query) { return 0 }
      if name.indices.contains(where: {
        separators.contains(name[$0]) && name[name.index(after: $0)...].hasPrefix(query)
      }) {
        return 1
      }
      return name.contains(query) ? 2 : nil
    }
    return commands.compactMap { c in tier(c.name).map { (c, $0) } }
      .sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.name < $1.0.name }
      .map(\.0)
  }
}
