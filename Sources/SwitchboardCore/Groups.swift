import Foundation

/// A named set of sessions. Each session names its group. The group record
/// holds no member list.
public struct SessionGroup: Codable, Equatable, Sendable, Identifiable {
  public var id: String
  public var name: String
  /// One short statement of what the group is for.
  public var description: String?
  /// Who wrote the description. Nil reads as `you`, which covers every description that an older sbd stored.
  public var descriptionBy: Author?
  /// False while the description waits for the user's approval in the app. Nil in a group without a description and
  /// in a description that an older sbd stored. A nil approval reads as approved, so the description reaches prompts
  /// unless Claude wrote it.
  public var descriptionApproved: Bool?
  public var notes: [Note]
  /// Milliseconds since the epoch.
  public var created: Int64
  /// The normalized config folder of the Claude account that the group's
  /// sessions run under, or nil when they use the account Switchboard picks.
  public var account: String?
  /// Artifact rows that outlive their session on this group: those of removed sessions and of a merged group's
  /// chat. Nil in a group that an older sbd stored.
  public var keptArtifacts: [GroupArtifact]?
  /// The links that the user added, in the order they were added. A merge puts the other group's links after this
  /// group's. Nil in a group that has none.
  public var links: [ExternalLink]?

  /// The longest description, in characters.
  public static let descriptionLimit = 280

  public init(
    id: String, name: String, description: String? = nil, descriptionBy: Author? = nil,
    descriptionApproved: Bool? = nil, notes: [Note] = [], created: Int64, account: String? = nil,
    links: [ExternalLink]? = nil
  ) {
    self.id = id
    self.name = name
    self.notes = notes
    self.created = created
    self.account = account
    self.links = links
    describe(description, by: descriptionBy, approved: descriptionApproved)
  }

  /// Sets the description, its author, and its approval together. A nil description has neither an author nor an
  /// approval.
  public mutating func describe(_ text: String?, by author: Author?, approved: Bool?) {
    description = text
    descriptionBy = text == nil ? nil : author
    descriptionApproved = text == nil ? nil : approved
  }

  /// Adds `link` after the group's links, under a new id when the group already uses its id. It adds nothing and
  /// returns false when the group already has a link to the same URL, or to the same claude.ai artifact in another
  /// form.
  @discardableResult public mutating func addLink(_ link: ExternalLink) -> Bool {
    var all = links ?? []
    let target = link.target
    guard !all.contains(where: { $0.target == target }) else { return false }
    var link = link
    if all.contains(where: { $0.id == link.id }) { link.id = shortId("l", taken: all.map(\.id)) }
    all.append(link)
    links = all
    return true
  }

  /// The link with the id and its index in `links`. It throws when the group has no such link.
  public func link(id: String) throws -> (index: Int, link: ExternalLink) {
    guard let links, let index = links.firstIndex(where: { $0.id == id }) else {
      throw APIError("\(name) has no link \(id)")
    }
    return (index, links[index])
  }

  /// Removes the link with the id. It returns false when the group has no such link.
  public mutating func removeLink(id: String) -> Bool {
    guard let all = links, all.contains(where: { $0.id == id }) else { return false }
    let rest = all.filter { $0.id != id }
    links = rest.isEmpty ? nil : rest
    return true
  }

  /// The text as a one-line Markdown quote. A line break would end the quote, so every whitespace run becomes one
  /// space.
  static func quoted(_ text: String) -> String { "> " + collapsingWhitespace(text) }

  /// The text on one line, or nil when nothing remains. It refuses text over `limit` characters.
  /// The refusal names the text as `noun`.
  static func cleanLine(_ text: String?, limit: Int, noun: String) throws -> String? {
    guard let text else { return nil }
    let clean = collapsingWhitespace(text)
    guard clean.count <= limit else {
      throw APIError("\(noun) has at most \(limit) characters, and this one has \(clean.count)")
    }
    return clean.isEmpty ? nil : clean
  }

  /// The description with its whitespace runs joined into single spaces, or
  /// nil when nothing remains. It refuses text over `descriptionLimit`.
  public static func cleanDescription(_ text: String?) throws -> String? {
    try cleanLine(text, limit: descriptionLimit, noun: "a project description")
  }

  /// The group with `rows` added after its kept artifact rows. No rows leave the group unchanged.
  public func keeping(_ rows: [GroupArtifact]) -> SessionGroup {
    guard !rows.isEmpty else { return self }
    var kept = self
    kept.keptArtifacts = (keptArtifacts ?? []) + rows
    return kept
  }

  /// This group with `other`'s notes added, oldest first. A note of `other`
  /// whose id this group already uses gets a new id. This group keeps its
  /// description. Without one, it takes `other`'s with its author, or a line
  /// that names both groups when neither has one. When both have one,
  /// `other`'s becomes a note at `now` by its author, so no text is lost.
  /// This group keeps its account and never takes `other`'s. It adds
  /// `other`'s kept artifact rows after its own, and `other`'s links after
  /// its own, leaving out each link that `addLink` refuses. A link that
  /// `GroupContext` trusts replaces Claude's link to the same artifact, so the
  /// merge keeps your title. It also approves this group's waiting link with the
  /// same URL and title, so the merge keeps the approval. The description and
  /// each other link keep their approval.
  public func absorbing(_ other: SessionGroup, now: Int64) -> SessionGroup {
    var kept = keeping(other.keptArtifacts ?? [])
    for var note in other.notes {
      if kept.notes.contains(where: { $0.id == note.id }) { note.id = shortId("n", taken: kept.notes.map(\.id)) }
      kept.notes.append(note)
    }
    for link in other.links ?? [] {
      guard !kept.addLink(link), GroupContext.trusts(link) else { continue }
      if let waiting = kept.links?.firstIndex(where: {
        $0.waitsForApproval && $0.url.hasSameBytes(as: link.url) && $0.title.hasSameBytes(as: link.title)
      }) {
        kept.links?[waiting].approved = true
      } else if let claudes = kept.links?.first(where: { $0.by == .claude && $0.target == link.target }) {
        _ = kept.removeLink(id: claudes.id)
        kept.addLink(link)
      }
    }
    if kept.description == nil {
      if let theirs = other.description {
        kept.describe(theirs, by: other.descriptionBy, approved: other.descriptionApproved)
      } else {
        // Sessions can choose both group names.
        kept.describe(
          try? Self.cleanDescription("Merged from \(name) and \(other.name)"), by: .claude, approved: nil)
      }
    } else if let theirs = other.description, theirs != kept.description {
      kept.notes.append(
        Note(
          id: shortId("n", taken: kept.notes.map(\.id)), text: "Description of \(other.name): \(theirs)",
          by: other.descriptionBy ?? .you, t: now))
    }
    kept.notes.sort { $0.t < $1.t }
    return kept
  }
}

/// A group and the ids of its sessions, follow-ups included.
public struct GroupSummary: Codable, Equatable, Sendable, Identifiable {
  public var id: String
  public var name: String
  public var description: String?
  public var descriptionBy: Author?
  public var descriptionApproved: Bool?
  public var notes: [Note]
  public var created: Int64
  public var account: String?
  public var sessions: [String]
  /// The plans attached to the group, or nil when it has none.
  public var plans: [PlanSummary]?
  /// The artifacts of the group's sessions, its chat, its removed sessions, and its links to claude.ai artifacts,
  /// newest first, or nil when it has none.
  public var artifacts: [GroupArtifact]?
  public var links: [ExternalLink]?
  /// The sessions that the group's account doesn't apply to, and why. Only the answer to `group-account` sets it.
  public var unaffected: [AccountMove.Blocked]?

  public init(_ group: SessionGroup, sessions: [String]) {
    id = group.id
    name = group.name
    description = group.description
    descriptionBy = group.descriptionBy
    descriptionApproved = group.descriptionApproved
    links = group.links
    notes = group.notes
    created = group.created
    account = group.account
    self.sessions = sessions
  }

  /// Whether the app offers Approve for the description: `GroupContext` doesn't trust it, because Claude wrote it
  /// or it waits for the user's approval.
  public var descriptionNeedsApproval: Bool {
    description != nil && !GroupContext.trustsDescription(by: descriptionBy, approved: descriptionApproved)
  }

  /// Whether the description is the user's text from outside the app and waits for the user's approval there. A
  /// description that Claude wrote never reaches prompts, so it does not count as waiting.
  public var descriptionWaitsForApproval: Bool { descriptionNeedsApproval && descriptionBy != .claude }

  /// Sets the description, its author, and its approval together, as `SessionGroup.describe` does. A nil
  /// description has neither an author nor an approval.
  public mutating func describe(_ text: String?, by author: Author?, approved: Bool?) {
    description = text
    descriptionBy = text == nil ? nil : author
    descriptionApproved = text == nil ? nil : approved
  }

  /// How many of the group's changes wait for the user's approval: the description and each link.
  public var pendingApprovals: Int {
    (descriptionWaitsForApproval ? 1 : 0) + (links ?? []).count(where: \.waitsForApproval)
  }
}

/// The answer to `group-ls`: the groups sorted by name, and the sessions in no group.
public struct GroupList: Codable, Equatable, Sendable {
  public var groups: [GroupSummary]
  public var ungrouped: [String]

  public init(groups: [GroupSummary], ungrouped: [String]) {
    self.groups = groups
    self.ungrouped = ungrouped
  }
}

/// A group that sbd proposes: a new one, more sessions for an existing one,
/// or a merge of two groups.
public struct GroupSuggestion: Codable, Equatable, Sendable, Identifiable {
  /// The group whose sessions a merge moves into `group`. sbd deletes it
  /// when accepting leaves no session in it.
  public struct Merge: Codable, Equatable, Sendable {
    public var group: String
    public var name: String
  }

  /// Stays the same while the groups, sessions, and key it names stay, so
  /// `--accept` and `--decline` can name it. sbd stores declined ids, so a
  /// change to an id's format brings back the suggestions the user declined.
  public var id: String
  public var name: String
  /// The group to join, or nil for a new group.
  public var group: String?
  /// The sessions that accepting moves.
  public var sessions: [String]
  public var reason: String
  public var merge: Merge?
  /// The sessions of the merged group that the user placed by hand. Accepting
  /// leaves them where they are.
  public var stays: [String]?
  /// The description that a new group gets on accept, or nil for a join or a merge.
  public var description: String?

  public init(
    id: String, name: String, group: String?, sessions: [String], reason: String, merge: Merge? = nil,
    stays: [String]? = nil, description: String? = nil
  ) {
    self.id = id
    self.name = name
    self.group = group
    self.sessions = sessions
    self.reason = reason
    self.merge = merge
    self.stays = stays
    self.description = description
  }

  /// What accepting does, such as `join Flags`.
  public var action: String {
    if let merge { return "merge \(merge.name) into \(name)" }
    return group == nil ? "new project \(name)" : "join \(name)"
  }

  /// Such as `s1, s2 stay, placed by hand`. Nil when no session stays.
  public func staying() -> String? {
    guard let stays, !stays.isEmpty else { return nil }
    return "\(stays.joined(separator: ", ")) \(stays.count == 1 ? "stays" : "stay"), placed by hand"
  }
}

/// The answer to `send-group`.
public struct GroupSend: Codable, Equatable, Sendable {
  public struct Target: Codable, Equatable, Sendable {
    public var id: String
    public var name: String

    public init(id: String, name: String) {
      self.id = id
      self.name = name
    }
  }

  public struct Result: Codable, Equatable, Sendable {
    public var session: String
    public var delivery: Delivery?
    public var error: String?

    public init(session: String, delivery: Delivery? = nil, error: String? = nil) {
      self.session = session
      self.delivery = delivery
      self.error = error
    }
  }

  public var group: String
  public var targets: [Target]
  /// False when the request was not confirmed, so nothing was sent.
  public var sent: Bool
  public var deliveries: [Result]?
  /// The id of the card that waits for the user's decision, for a request from inside Claude.
  public var pending: Int64?
  public var decision: SendDecision?
  /// When the pending message expires, in ms since the epoch.
  public var expires: Int64?

  public init(
    group: String, targets: [Target], sent: Bool, deliveries: [Result]? = nil, pending: Int64? = nil,
    decision: SendDecision? = nil, expires: Int64? = nil
  ) {
    self.group = group
    self.targets = targets
    self.sent = sent
    self.deliveries = deliveries
    self.pending = pending
    self.decision = decision
    self.expires = expires
  }
}

/// Proposes groups from dependencies between sessions, branch name prefixes, and PR title scopes.
public enum GroupSuggestions {
  public struct Candidate: Sendable {
    public var id: String
    public var branch: String?
    public var prTitle: String?
    public var group: String?
    /// True once the user chose the session's group, or chose no group.
    public var placedByHand: Bool
    /// The repo of the session's PR.
    public var repo: String?
    /// The number of the session's PR.
    public var pr: Int?
    public var dependencies: [Dependency]
    /// True once the session's work is over: its state is Done or its PR
    /// merged. A join or a new group never moves it.
    public var finished: Bool

    public init(
      id: String, branch: String?, prTitle: String?, group: String?, placedByHand: Bool, repo: String? = nil,
      pr: Int? = nil, dependencies: [Dependency] = [], finished: Bool = false
    ) {
      self.id = id
      self.branch = branch
      self.prTitle = prTitle
      self.group = group
      self.placedByHand = placedByHand
      self.repo = repo
      self.pr = pr
      self.dependencies = dependencies
      self.finished = finished
    }

    /// In no group, not placed there by hand, and not finished.
    var open: Bool { group == nil && !placedByHand && !finished }
  }

  /// Ranked from the strongest signal to the weakest.
  enum Kind: Comparable {
    case prefix
    case scope
  }

  struct Key: Hashable {
    var kind: Kind
    var text: String
  }

  static let stopWords: Set<String> = [
    "about", "adds", "after", "also", "back", "before", "bump", "change", "changes", "chore", "clean", "cleanup",
    "does", "draft", "feat", "feature", "first", "from", "handle", "into", "just", "make", "more", "move", "only",
    "other", "over", "refactor", "remove", "rename", "revert", "some", "support", "than", "that", "then", "this",
    "update", "updates", "when", "with", "without", "work",
  ]

  static func words(_ text: String) -> [String] {
    text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
  }

  /// The words of `text`, lowercased and joined with dashes.
  static func slug(_ text: String) -> String { words(text).joined(separator: "-") }

  static func significant(_ word: String) -> Bool {
    word.count >= 4 && !stopWords.contains(word) && !word.allSatisfy(\.isNumber)
  }

  /// The branch without its first segment, such as the owner in
  /// `haacked/flag-cache`, split into words. A branch without a `/` is split
  /// whole.
  static func branchWords(_ branch: String) -> [String] {
    words(branch.split(separator: "/", maxSplits: 1).last.map(String.init) ?? branch)
  }

  /// The scope of a conventional title such as `feat(flags): …`.
  static func scope(_ title: String) -> String? {
    guard let open = title.firstIndex(of: "("), let close = title[open...].firstIndex(of: ")"),
      title[close...].dropFirst().hasPrefix(":") || title[close...].dropFirst().hasPrefix("!:")
    else { return nil }
    let scope = title[title.index(after: open)..<close].lowercased().trimmingCharacters(in: .whitespaces)
    return scope.isEmpty ? nil : scope
  }

  /// A one-word prefix such as `board` matches sessions that have nothing
  /// else in common.
  static let minPrefixWords = 2

  /// The most suggestions shown at once.
  public static let defaultLimit = 3

  static func keys(branch: String?, prTitle: String?) -> Set<Key> {
    var keys: Set<Key> = []
    if let branch {
      let w = branchWords(branch)
      for n in stride(from: minPrefixWords, to: w.count, by: 1) where w.prefix(n).contains(where: significant) {
        keys.insert(Key(kind: .prefix, text: w.prefix(n).joined(separator: "-")))
      }
    }
    if let scope = prTitle.flatMap(scope) { keys.insert(Key(kind: .scope, text: scope)) }
    return keys
  }

  static func reason(_ key: Key) -> String {
    switch key.kind {
    case .prefix: "branches start with \(key.text)"
    case .scope: "PR titles have the scope \(key.text)"
    }
  }

  /// The description of a new group made from the key, or nil when it is over the length limit.
  static func description(_ key: Key) -> String? {
    try? SessionGroup.cleanDescription(
      key.kind == .prefix ? "Sessions on the \(key.text) branch prefix" : "Sessions whose \(reason(key))")
  }

  /// The suggestions, strongest first: merges of groups that a dependency
  /// links, then joins from a dependency, then joins and new groups from
  /// keys. A session in no group that the user didn't place there by hand
  /// appears in at most one join or new group, and a finished session in
  /// none. A suggestion whose id is in `declined` is left out. At most
  /// `limit` suggestions come back, so declining one lets the next appear.
  public static func make(
    candidates: [Candidate], groups: [SessionGroup], declined: Set<String> = [], limit: Int = defaultLimit
  ) -> [GroupSuggestion] {
    let links = Links(candidates: candidates, groups: groups)
    let merges = links.merges(declined: declined)
    let kept = keptGroups(merges)
    let joins = links.joins(declined: declined, kept: kept)
    let taken = Set(joins.flatMap(\.sessions))
    let open = candidates.filter { $0.open && !taken.contains($0.id) }
    return Array((merges + joins + keyed(open, candidates, groups, declined: declined, kept: kept)).prefix(limit))
  }

  /// Joins and new groups from keys. A join to a group in `kept` goes to the
  /// group that `kept` names.
  static func keyed(
    _ open: [Candidate], _ candidates: [Candidate], _ groups: [SessionGroup], declined: Set<String>,
    kept: [String: String]
  ) -> [GroupSuggestion] {
    var openByKey: [Key: [String]] = [:]
    for c in open {
      for key in keys(branch: c.branch, prTitle: c.prTitle) { openByKey[key, default: []].append(c.id) }
    }
    // How many members of each group have each key.
    var groupsByKey: [Key: [String: Int]] = [:]
    let names = Dictionary(uniqueKeysWithValues: groups.map { ($0.id, $0.name) })
    for c in candidates {
      guard let group = c.group, names[group] != nil else { continue }
      for key in keys(branch: c.branch, prTitle: c.prTitle) { groupsByKey[key, default: [:]][group, default: 0] += 1 }
    }
    // A group whose name has the key's text counts it once, whatever the key's
    // kind, so a suggestion never makes a second group with that name.
    var named: [String: [String]] = [:]
    for g in groups { named[slug(g.name), default: []].append(g.id) }

    struct Option {
      var key: Key
      var group: String?
      var members: Int
      var sessions: [String]
    }
    var options: [Option] = []
    for (key, sessions) in openByKey {
      var joins = groupsByKey[key] ?? [:]
      for id in named[slug(key.text)] ?? [] { joins[id, default: 0] += 1 }
      // Ties go to the group whose name sorts first.
      let best = joins.max { a, b in (a.value, names[b.key] ?? "") < (b.value, names[a.key] ?? "") }
      options.append(
        Option(key: key, group: best.map { kept[$0.key] ?? $0.key }, members: best?.value ?? 0, sessions: sessions))
    }
    options.sort { a, b in
      let (sizeA, sizeB) = (a.sessions.count + a.members, b.sessions.count + b.members)
      if sizeA != sizeB { return sizeA > sizeB }
      if a.key.kind != b.key.kind { return a.key.kind < b.key.kind }
      if a.key.text.count != b.key.text.count { return a.key.text.count > b.key.text.count }
      return (a.key.text, a.group ?? "") < (b.key.text, b.group ?? "")
    }

    var taken: Set<String> = []
    var out: [GroupSuggestion] = []
    for option in options {
      let id = "\(option.key.kind):\(option.key.text)" + (option.group.map { ":\($0)" } ?? "")
      let sessions = option.sessions.filter { !taken.contains($0) }.sorted()
      guard sessions.count >= (option.group == nil ? 2 : 1), !declined.contains(id) else { continue }
      taken.formUnion(sessions)
      out.append(
        GroupSuggestion(
          id: id, name: option.group.flatMap { names[$0] } ?? option.key.text, group: option.group,
          sessions: sessions, reason: reason(option.key),
          description: option.group == nil ? description(option.key) : nil))
    }
    return out
  }
}

/// The board's rows: one per group, then Ungrouped.
public enum BoardRows {
  public struct Row: Equatable, Sendable, Identifiable {
    public var title: String
    /// Nil for the Ungrouped row.
    public var group: String?
    public var sessions: [SessionSummary]
    public var id: String { group ?? "" }
  }

  public static let ungroupedTitle = "No Project"

  /// Every group in the order of `groups`, with its sessions in the order of
  /// `sessions`. A session whose group is not in `groups` counts as
  /// ungrouped. The Ungrouped row comes last, and only when it has sessions.
  public static func make(sessions: [SessionSummary], groups: [GroupSummary]) -> [Row] {
    let known = Set(groups.map(\.id))
    var rows = groups.map { g in Row(title: g.name, group: g.id, sessions: sessions.filter { $0.group == g.id }) }
    let ungrouped = sessions.filter { group(of: $0, known: known) == nil }
    if !ungrouped.isEmpty { rows.append(Row(title: ungroupedTitle, group: nil, sessions: ungrouped)) }
    return rows
  }

  /// The group of the session's row, or nil for the Ungrouped row. A group
  /// that is not in `known` counts as no group.
  public static func group(of session: SessionSummary, known: Set<String>) -> String? {
    session.group.flatMap { known.contains($0) ? $0 : nil }
  }
}

extension String {
  /// Whether the two strings have the same UTF-8 bytes. Swift's `==` treats canonically equivalent strings as equal,
  /// such as "é" and "e" followed by a combining accent. A URL built from them names a different page, so an
  /// approval compares bytes.
  public func hasSameBytes(as other: String) -> Bool { utf8.elementsEqual(other.utf8) }
}
