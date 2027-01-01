import Foundation

/// What the answers of the server say about items.
extension ExtensionManifest {
  /// The id as sbd keeps and compares it, or nil when it can't name an item of this extension.
  public func itemId(_ id: String) -> String? {
    guard WorkItems.validId(id), !item.hasHexId || WorkItems.isHexId(id) else { return nil }
    let own = caseless(id)
    guard own != id else { return id }
    return WorkItems.validId(own) ? own : nil
  }

  private func caseless(_ id: String) -> String { item.idIgnoresCase ? id.lowercased() : id }

  /// The rows of the list tool's answer, or nil when it holds no list where `list.rows` says.
  public func rows(in answer: JSON) -> [JSON]? {
    list.rows.paths.lazy.compactMap { $0.value(in: answer)?.array }.first
  }

  /// The items in the manifest's own order, which `WorkItems.ranked` keeps within a rank.
  public func sorted(_ items: [WorkItem]) -> [WorkItem] {
    guard item.newestFirst else { return items }
    let dated: [(item: WorkItem, at: Int64)] = items.map {
      ($0, $0.createdAt.flatMap(GitHubEventStream.milliseconds) ?? 0)
    }
    let sorted = dated.sorted { a, b in
      if a.at != b.at { return a.at > b.at }
      return a.item.id < b.item.id
    }
    return sorted.map(\.item)
  }

  /// The item with the title that names its session and its branch. A second call can drop a second prefix.
  public func named(_ item: WorkItem) -> WorkItem {
    guard self.item.plainTitle else { return item }
    var named = item
    // An item without a title shows its id, which is no text for a branch or a name.
    named.title = item.title == item.id ? "" : ConventionalCommit.plainTitle(item.title)
    return named
  }

  /// The item of one row, cleaned as sbd cleans every item, or nil when the row has no id that can name an item. A row
  /// without a title gets its id as the title. `values` holds what `values(settings:)` gives for the settings that
  /// `filled(_:)` gives.
  public func item(from row: JSON, values: [String: String]) -> WorkItem? {
    guard let id = item.id.text(in: row).flatMap(itemId) else { return nil }
    var values = values
    values["item.id"] = id
    return item(id: id) { $0.text(in: row, values) }
  }

  /// `read` gives the text of each place.
  private func item(id: String, _ read: (TextValue) -> String?) -> WorkItem? {
    let rank = item.rank.flatMap { rank in read(rank.value).flatMap(rank.order.firstIndex) }
    let section = item.section.flatMap { section in read(section.value).map { section.titles[$0] ?? $0 } }
    return WorkItems.cleaned(
      WorkItem(
        source: self.id, id: id, title: read(item.title) ?? id, url: item.url.flatMap(read),
        caption: item.caption.compactMap(read), badges: badges(read).compactMap { $0 },
        status: item.status.flatMap(read), section: section, rank: rank, repo: item.repo.flatMap(read),
        createdAt: item.createdAt.flatMap(read), updatedAt: item.updatedAt.flatMap(read)))
  }

  private func badges(_ read: (TextValue) -> String?) -> [WorkItem.Badge?] {
    item.badges.map { badge in read(badge.value).map { .init(text: $0, tone: badge.tones[$0] ?? .neutral) } }
  }

  /// The detail in the detail tool's answer. `cached` is the item's row, which fills what the answer doesn't say. A
  /// template says nothing about the item, so the row wins over it too. It throws when the answer has the id of another
  /// item, and when neither names the item. `settings` holds the values that `filled(_:)` gives.
  public func detail(
    id: String, answer: JSON, cached: WorkItem?, settings: [String: String]
  ) throws -> WorkItemDetail {
    let answered = self.item.id.text(in: answer)
    if namesAnother(than: id, in: answer) {
      throw APIError("\(self.id) answered another item for \(id)")
    }
    let unnamed = APIError("\(self.id)'s answer for \(id) doesn't name the item")
    // Without an id in the answer, only the row shows that the item exists.
    guard answered != nil || cached != nil, let own = itemId(answered ?? id) else { throw unnamed }
    let values = Self.values(id: own, item: nil, settings: settings)
    let read = { (value: TextValue) in value.text(in: answer, values) }
    let said = { (value: TextValue) in
      value.find(in: answer, values).flatMap { $0.isTemplate ? nil : $0.text }
    }
    guard var item = self.item(id: own, cached == nil ? read : said) else { throw unnamed }
    if let cached {
      if said(self.item.title) == nil { item.title = cached.title }
      item.url = item.url ?? cached.url
      item.repo = item.repo ?? cached.repo
      item.status = item.status ?? cached.status
      item.section = item.section ?? cached.section
      item.rank = item.rank ?? cached.rank
      item.createdAt = item.createdAt ?? cached.createdAt
      item.updatedAt = item.updatedAt ?? cached.updatedAt
      item.caption = Self.filled(self.item.caption.map(said), from: cached.caption)
      item.badges = Self.filled(badges(said), from: cached.badges)
      item = WorkItems.cleaned(item) ?? item
    }
    var detail = detail(of: item)
    detail.fields =
      self.detail?.fields.compactMap { field in
        read(field.value).map { .init(label: field.label, value: $0) }
      } ?? []
    detail.body = self.detail?.body.flatMap(read)
    detail.holder = holderReading(of: answer, values)?.holder
    detail.startRefusal = start.when.flatMap { refusal($0, in: answer) }
    let refused = actions.reduce(into: [String: String]()) { refused, action in
      refused[action.id] = action.when.flatMap { refusal($0, in: answer) }
    }
    detail.actionRefusals = refused.nilIfEmpty
    return detail
  }

  /// Names the state that the answer has instead of the one that the condition needs, or nil when the condition holds.
  private func refusal(_ condition: Condition, in answer: JSON) -> String? {
    guard !condition.holds(in: answer) else { return nil }
    let state = condition.path.text(in: answer)?.nonBlank
    return "\(name) says the item is \(state ?? "in no known state")"
  }

  /// What the action's answer says that it started, or nil for an action whose manifest names no result. It throws when
  /// the answer has no plain https URL there, because the tool answered and can have run.
  public func actionResult(of action: String, in answer: JSON) throws -> WorkItemActionResult? {
    guard let action = actions.first(where: { $0.id == action }), let result = action.result else { return nil }
    let problem = result.problem?.text(in: answer).map(WorkItems.cleanedError)?.nilIfEmpty
    guard let url = result.url.text(in: answer), WorkItems.plainHTTPS(url) else {
      throw APIError(
        "\(name)'s answer has no https URL where result.url says, so \(action.title) may have run. Check the item in \(name)"
          + (problem.map { ". \(name) says: \($0)" } ?? ""))
    }
    return WorkItemActionResult(url: url, problem: problem)
  }

  /// The detail that the item's row alone gives.
  public func detail(of item: WorkItem) -> WorkItemDetail {
    let heading = named(item).title
    return WorkItemDetail(item: item, heading: self.item.plainTitle && !heading.isEmpty ? heading : nil)
  }

  /// The entries of the answer, with the gaps filled from the row. A row that lacks a value itself doesn't say which
  /// entry each of its values is, so then the longer list counts.
  private static func filled<Entry>(_ said: [Entry?], from cached: [Entry]) -> [Entry] {
    if said.count == cached.count { return zip(said, cached).map { $0 ?? $1 } }
    let given = said.compactMap { $0 }
    return given.count < cached.count ? cached : given
  }

  /// Whether the answer has an id that isn't `id`. An answer without an id can still be about the item.
  func namesAnother(than id: String, in answer: JSON) -> Bool {
    (item.id.value(in: answer) ?? .null) != .null && item.id.text(in: answer).map(caseless) != caseless(id)
  }
}
