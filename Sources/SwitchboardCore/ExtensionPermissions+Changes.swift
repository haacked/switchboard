/// The set as a person reads it.
extension ExtensionPermissions {
  /// One value of the set. Two rows are equal when their values are, although the text can leave a difference out, such
  /// as a blank line in the prompt.
  enum Row: Encodable, Equatable, Sendable {
    case server(String)
    case signIn(keyHeader: String?, browser: ExtensionManifest.Server.SignIn?)
    case clientName(String)
    case header(name: String, value: String)
    case command(ExtensionManifest.Requests.Command)
    /// `takesOver` is true for a call that sbd also makes when the user takes an item over from its holder.
    case call(Call, takesOver: Bool)
    case sessionServer(signsIn: Bool)
    case startToken(String)
    /// An entry of `LinkSources`.
    case source(place: String, value: String)
    /// `takesOver` is true when the user can take an item over from its holder, which doesn't need the condition.
    case startCondition(Condition, takesOver: Bool)
    case prompt(String)
    case defaultValue(setting: String, value: String)
    case hiddenFromHosts
    case guarded
    case refusal(String)

    /// Compares what `hash` covers. The `==` of the values calls -0 and 0 equal, and two encodings of one letter with
    /// an accent, although the hash tells them apart.
    static func == (a: Self, b: Self) -> Bool {
      guard let a = try? JSONCoding.encoder.encode(a), let b = try? JSONCoding.encoder.encode(b) else { return false }
      return a == b
    }

    var text: String {
      switch self {
      case .server(let url): url
      case .signIn(let keyHeader?, _): "an API key in the header \(keyHeader)"
      case .signIn(nil, nil): "none"
      case .signIn(nil, let signIn?):
        "in the browser" + (signIn.clientId.map { ", as the client \($0)" } ?? "")
          + (signIn.callbackPort.map { ", with the callback port \($0)" } ?? "")
      case .clientName(let name): name
      case .header(let name, let value): "\(name): \(value)"
      case .command(let command):
        "each tool below runs through \(JSON.string(command.tool).text), whose argument "
          + "\(JSON.string(command.argument).text) is "
          + (command.prefix.map { "\(JSON.string($0).text), the tool's name, and its arguments" }
            ?? "the tool's name and its arguments")
      case .call(let call, let takesOver):
        "\(call.tool) \(call.args.text), when \(call.use.text)"
          + (takesOver ? ", or you take one over from its holder" : "")
          + (call.when.map { ", and only while \($0.text)" } ?? "") + (call.result.map { ". \($0.text)" } ?? "")
      case .sessionServer(let signsIn):
        "each session that you start from it on this Mac gets this server, with every tool that it has"
          + (signsIn ? ", and signs in itself" : "")
      case .startToken(let path):
        "the value at \(path) in the first answer when an item is started or taken over"
      case .source(let place, let value): "\(place): \(value)"
      case .startCondition(let condition, let takesOver):
        condition.text + (takesOver ? ", unless you take the item over from its holder" : "")
      case .prompt(let prompt): prompt
      case .defaultValue(let setting, let value): "\(setting): \(value)"
      case .hiddenFromHosts: "a session on a remote host can't read its items"
      case .guarded:
        "the server refuses a call about a claim that no longer holds the item, so sbd ends its own claims by their id, also while the extension is off"
      case .refusal(let text): JSON.string(text).text
      }
    }
  }

  struct Section: Equatable, Sendable {
    var title: String
    var rows: [Row]
    /// What stands after the title of a section without rows, or nil for the title alone.
    var empty: String?

    fileprivate var lines: [String] {
      switch rows.first {
      case nil: return [empty.map { "\(title): \($0)" } ?? "\(title):"]
      case .server, .signIn, .clientName, .command, .sessionServer, .startToken, .startCondition, .hiddenFromHosts,
        .guarded:
        return rows.map { "\(title): \($0.text)" }
      case .prompt(let prompt): return ["\(title):"] + prompt.split(separator: "\n").map { "  \($0)" }
      case .header, .call, .source, .defaultValue, .refusal: return ["\(title):"] + rows.map { "  \($0.text)" }
      }
    }
  }

  /// The whole set. A part that the set doesn't have gives no section, except that a set without a sign-in or a write
  /// says so.
  var sections: [Section] {
    // A guarded link takes an item over only with the calls of its own takeover.
    let hasTakeover = writes.contains { $0.use == .link(.takeover) }
    let startTakesOver = !hasTakeover && guarded != true
    func calls(_ calls: [Call]) -> [Row] {
      calls.map { .call($0, takesOver: $0.use == .link(.start) && startTakesOver) }
    }
    func places(_ sources: [String: String]) -> [Row] {
      sources.sorted { $0.key < $1.key }.map { .source(place: $0.key, value: $0.value) }
    }
    func headerRows(_ headers: [String: String]) -> [Row] {
      headers.sorted { $0.key < $1.key }.map { .header(name: $0.key, value: $0.value) }
    }
    var sections = [
      Section(title: "server", rows: [.server(server)]),
      Section(title: "sign-in", rows: [.signIn(keyHeader: keyHeader, browser: signIn)]),
    ]
    if let clientName { sections.append(Section(title: "client name", rows: [.clientName(clientName)])) }
    if let headers { sections.append(Section(title: "headers of every request", rows: headerRows(headers))) }
    if let readHeaders { sections.append(Section(title: "headers of every read", rows: headerRows(readHeaders))) }
    if let command { sections.append(Section(title: "command tool", rows: [.command(command)])) }
    sections += [
      Section(title: "tools that read", rows: calls(reads)),
      Section(title: "tools that write", rows: calls(writes), empty: "none"),
    ]
    if sessionServer == true {
      sections.append(Section(title: "sessions", rows: [.sessionServer(signsIn: signIn != nil)]))
    }
    if hostsMayRead == false { sections.append(Section(title: "hosts", rows: [.hiddenFromHosts])) }
    if let defaults {
      sections.append(
        Section(
          title: "values of settings that you leave empty",
          rows: defaults.sorted { $0.key < $1.key }.map { .defaultValue(setting: $0.key, value: $0.value) }))
    }
    if let startToken { sections.append(Section(title: "{link.token}", rows: [.startToken(startToken)])) }
    if guarded == true { sections.append(Section(title: "claims", rows: [.guarded])) }
    if let refusals {
      sections.append(
        Section(title: "errors that say that a start took nothing", rows: refusals.map { .refusal($0) }))
    }
    if let linkSources {
      sections.append(
        Section(title: "where the calls for a session get their values", rows: places(linkSources.values)))
      if let checks = linkSources.checks {
        sections.append(
          Section(title: "what sbd checks before it takes an item or gives it back", rows: places(checks)))
      }
    }
    if let itemURL {
      sections.append(
        Section(title: "where an item's link goes", rows: [.source(place: "item.url", value: itemURL)]))
    }
    if let startWhen {
      // Only a set with a holder and with calls for a start or a takeover has these checks.
      let takesOver = linkSources?.checks != nil && (hasTakeover || startTakesOver)
      sections.append(
        Section(
          title: "what an item needs before it starts", rows: [.startCondition(startWhen, takesOver: takesOver)]))
    }
    if let startNote {
      sections.append(Section(title: "note in the first message of every session", rows: [.prompt(startNote)]))
    }
    if let prompt { sections.append(Section(title: "first message of a session", rows: [.prompt(prompt)])) }
    return sections
  }

  /// The set as lines of text for a person.
  public var lines: [String] { sections.flatMap(\.lines) }

  // MARK: Changes

  /// One row of the set or of the one that it replaces.
  public struct Change: Equatable, Sendable {
    public enum Mark: Equatable, Sendable {
      case same, added, removed

      /// What stands before a row in a list of changes.
      public var sign: String {
        switch self {
        case .same: " "
        case .added: "+"
        case .removed: "-"
        }
      }
    }

    /// The title of the row's section.
    public var section: String
    public var text: String
    public var mark: Mark

    public init(section: String, text: String, mark: Mark = .same) {
      self.section = section
      self.text = text
      self.mark = mark
    }
  }

  /// The rows of both sets, section by section and in the order of their calls. The rows that aren't `removed` are the
  /// whole of this set. Two sets with different hashes always have a row that isn't `same`. A section that is empty in
  /// both sets gives its `empty` text as a row, or no row without one.
  public func changes(from old: Self) -> [Change] {
    markedSections(from: old).flatMap { section, changes in
      changes.isEmpty ? section.empty.map { [Change(section: section.title, text: $0)] } ?? [] : changes
    }
  }

  /// `changes` as lines of text for a person. Each line of a row starts with two spaces and its mark, so no line of
  /// a prompt can look like a title or like another row's mark, unless a terminal wraps it. `String.wrapped` prevents
  /// that.
  public func lines(from old: Self) -> [String] {
    markedSections(from: old).flatMap { section, changes in
      if changes.isEmpty { return section.lines }
      return ["\(section.title):"]
        + changes.flatMap { row in
          row.text.split(separator: "\n", omittingEmptySubsequences: false).map { "  \(row.mark.sign) \($0)" }
        }
    }
  }

  /// The sections of both sets with the rows of both. A section without rows has none in either set.
  private func markedSections(from old: Self) -> [(section: Section, changes: [Change])] {
    let (sections, oldSections) = (sections, old.sections)
    let marked = Self.marked(sections.map(\.title), from: oldSections.map(\.title)).map { title, _ in
      let (new, old) = (sections.first { $0.title == title }, oldSections.first { $0.title == title })
      let changes = Self.marked(new?.rows ?? [], from: old?.rows ?? []).map {
        Change(section: title, text: $0.value.text, mark: $0.mark)
      }
      return (section: new ?? Section(title: title, rows: []), changes: changes)
    }
    // Every field has a row now. This is for a field that a later change adds to the set and not to `sections`.
    guard hash != old.hash, marked.allSatisfy({ $0.changes.allSatisfy { $0.mark == .same } }) else { return marked }
    let other = Change(section: "other", text: "something else changed, which this list doesn't show", mark: .added)
    return marked + [(Section(title: other.section, rows: []), [other])]
  }

  /// The values of both lists with their marks. Without the removed ones they are `new`, and without the added ones
  /// they are `old`.
  private static func marked<Value: Equatable>(
    _ new: [Value], from old: [Value]
  ) -> [(value: Value, mark: Change.Mark)] {
    var removed: Set<Int> = []
    var added: Set<Int> = []
    for change in new.difference(from: old) {
      switch change {
      case .remove(let offset, _, _): removed.insert(offset)
      case .insert(let offset, _, _): added.insert(offset)
      }
    }
    var marked: [(value: Value, mark: Change.Mark)] = []
    var (o, n) = (0, 0)
    while o < old.count || n < new.count {
      if removed.contains(o) {
        marked.append((old[o], .removed))
        o += 1
      } else if added.contains(n) {
        marked.append((new[n], .added))
        n += 1
      } else {
        marked.append((new[n], .same))
        o += 1
        n += 1
      }
    }
    return marked
  }
}

extension ExtensionOrigin {
  /// Where an extension comes from, as rows. `new` is nil for a local file. `old` is nil when nothing is replaced, and
  /// then no row has a mark.
  public static func changes(
    to new: Self?, from old: ExtensionOffer.Replaced?
  ) -> [ExtensionPermissions.Change] {
    let new = values(new)
    let old = old.map { values($0.source) } ?? new
    let titles = new.map(\.title) + old.map(\.title).filter { title in !new.contains { $0.title == title } }
    return titles.flatMap { title -> [ExtensionPermissions.Change] in
      let new = new.first { $0.title == title }?.text
      let old = old.first { $0.title == title }?.text
      if let new, new == old { return [.init(section: title, text: new)] }
      return [
        old.map { .init(section: title, text: $0, mark: .removed) },
        new.map { .init(section: title, text: $0, mark: .added) },
      ].compactMap { $0 }
    }
  }

  private static func values(_ origin: Self?) -> [(title: String, text: String)] {
    guard let origin else { return [("comes from", "Local file")] }
    return [
      ("publisher", origin.publisher), ("marketplace", origin.marketplace.text), ("repository", origin.pin.repo),
      ("path", origin.pin.path), ("commit", origin.pin.commit),
    ]
  }
}

extension ExtensionPermissions.Condition {
  fileprivate var text: String { "the value at \(path) in the item is \(JSON.string(equals).text)" }
}

extension ExtensionPermissions.Result {
  fileprivate var text: String {
    "The app opens the URL at \(url) of the answer" + (problem.map { " and shows the problem at \($0)" } ?? "")
  }
}
