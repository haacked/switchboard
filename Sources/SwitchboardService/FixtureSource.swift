import Foundation
import SwitchboardCore
import os

/// Reads work items from the JSON file that config.json's `extensions.fixture` names, for tests and for work on the
/// app without a tracker. It reads the file when sbd starts and on each refresh. A read that fails keeps the items of
/// the last one that worked.
final class FixtureSource: WorkItemSource {
  static let id = "fixture"
  static let maxBytes = 2 * 1024 * 1024
  private static let defaultViews = [SourceDescriptor.View(id: "all", title: "All")]

  private struct File: Decodable {
    var views: [SourceDescriptor.View]?
    var actions: [SourceDescriptor.Action]?
    var items: [Row]
  }

  private struct Row: Decodable {
    var id: String
    var title: String
    var url: String?
    var caption: [String]?
    var badges: [WorkItem.Badge]?
    var status: String?
    var section: String?
    var rank: Int?
    var repo: String?
    var createdAt: String?
    var updatedAt: String?
    /// The views that list the item. Without it, every view does.
    var views: [String]?
    var fields: [WorkItemDetail.Field]?
    var body: String?
    var holder: WorkItemHolder?
  }

  private struct Cache {
    var views = FixtureSource.defaultViews
    var actions: [SourceDescriptor.Action] = []
    var rows: [(detail: WorkItemDetail, views: [String]?)] = []
    /// How many rows the first view lists.
    var count = 0
    var polledAt: Int64?
    var error: String?

    func rows(in view: String) -> [WorkItemDetail] { rows.filter { $0.views?.contains(view) ?? true }.map(\.detail) }
  }

  private let path: String
  private let now: @Sendable () -> Int64
  private let cache = OSAllocatedUnfairLock(initialState: Cache())
  /// Held through a read, so two refreshes at once store their results in the order that they read the file.
  private let reading = NSLock()

  init(path: String, now: @escaping @Sendable () -> Int64 = { nowMs() }) {
    self.path = path.expandingTilde
    self.now = now
    read()
  }

  var descriptor: SourceDescriptor {
    let c = cache.withLock { $0 }
    let state = c.polledAt == nil ? c.error.map(SourceDescriptor.State.failed) : nil
    return SourceDescriptor(
      id: Self.id, title: "Fixture", symbol: "list.bullet", kind: .extension, views: c.views, actions: c.actions,
      state: state ?? .ready, count: c.count)
  }

  func list(view: String) -> WorkItemList {
    let c = cache.withLock { $0 }
    return WorkItemList(
      source: Self.id, view: view, items: c.rows(in: view).map(\.item), polledAt: c.polledAt, error: c.error)
  }

  func refresh(olderThan ms: Int64) {
    let polledAt = cache.withLock { $0.polledAt }
    // A last read in the future means that the clock went back, so its age is unknown.
    if polledAt.map({ !(0..<ms).contains(now() - $0) }) ?? true { read() }
  }

  func detail(id: String) throws -> WorkItemDetail {
    guard let row = cache.withLock({ $0.rows.first { $0.detail.item.id == id } }) else {
      throw APIError("no item \(id) in \(Self.id)")
    }
    return row.detail
  }

  /// One read of the file must hold both the action and the item, because a refresh can replace either between
  /// sbd's check of the descriptor and this call.
  func perform(action: String, id: String) throws -> JSON {
    let c = cache.withLock { $0 }
    guard c.actions.contains(where: { $0.id == action }) else { throw APIError("\(Self.id) has no action \(action)") }
    guard c.rows.contains(where: { $0.detail.item.id == id }) else { throw APIError("no item \(id) in \(Self.id)") }
    return ["action": .string(action), "id": .string(id)]
  }

  private func read() {
    reading.withLock {
      do {
        var fresh = try Self.parse(Self.contents(of: path))
        fresh.polledAt = now()
        cache.withLock { [fresh] in $0 = fresh }
      } catch {
        let why = "\(error)"
        cache.withLock { $0.error = why }
      }
    }
  }

  // MARK: The file

  /// An error leaves out the path, because a host's session can read it.
  private static func failure(_ why: String) -> APIError { APIError("extensions.fixture \(why)") }

  /// The bytes of a regular file of at most `maxBytes`. `O_NONBLOCK` keeps a FIFO from blocking the open.
  private static func contents(of path: String) throws -> Data {
    // `open` reads the path only up to a NUL, so it would open another file.
    guard !path.utf8.contains(0) else { throw failure("names a path with a NUL character") }
    let fd = open(path, O_RDONLY | O_NONBLOCK)
    guard fd >= 0 else { throw failure("names a file that sbd can't open: \(UnixSocket.errnoText())") }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw failure("doesn't name a file") }
    // The file can grow after a check of its size, so the read itself is limited.
    let data: Data?
    do {
      data = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).read(upToCount: maxBytes + 1)
    } catch {
      throw failure("names a file that sbd can't read")
    }
    guard let data, !data.isEmpty else { throw failure("names an empty file") }
    guard data.count <= maxBytes else { throw failure("names a file over 2 MB") }
    return data
  }

  private static func parse(_ data: Data) throws -> Cache {
    let file: File
    do {
      file = try JSONDecoder().decode(File.self, from: data)
    } catch {
      throw failure("names a file that isn't valid: \(reason(error))")
    }
    var cache = Cache()
    if let views = file.views {
      guard !views.isEmpty, distinct(views.map(\.id)) else {
        throw failure("needs at least one view, and each view needs its own id in plain text")
      }
      cache.views = views
    }
    cache.actions = file.actions ?? []
    guard distinct(cache.actions.map(\.id)) else { throw failure("needs its own id in plain text for each action") }
    let viewIds = Set(cache.views.map(\.id))
    for row in file.items {
      guard WorkItems.validId(row.id) else {
        throw failure("holds an item whose id is empty, too long, not plain text, or has a space at either end")
      }
      if let views = row.views, views.isEmpty || !viewIds.isSuperset(of: views) {
        throw failure("holds an item that names no view, or a view that the file doesn't have")
      }
      let item = WorkItem(
        source: id, id: row.id, title: row.title, url: row.url, caption: row.caption ?? [], badges: row.badges ?? [],
        status: row.status, section: row.section, rank: row.rank, repo: row.repo, createdAt: row.createdAt,
        updatedAt: row.updatedAt)
      let detail = WorkItemDetail(item: item, fields: row.fields ?? [], body: row.body, holder: row.holder)
      cache.rows.append((detail, row.views))
    }
    guard distinct(cache.rows.map(\.detail.item.id)) else { throw failure("holds two items with one id") }
    cache.count = cache.rows(in: cache.views[0].id).count
    return cache
  }

  private static func distinct(_ ids: [String]) -> Bool {
    ids.allSatisfy(WorkItems.validId) && Set(ids).count == ids.count
  }

  private static func reason(_ error: Error) -> String {
    switch error {
    case DecodingError.keyNotFound(let key, let context): "\(place(context)) has no \(key.stringValue)"
    case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context):
      "\(place(context)) has the wrong type"
    case DecodingError.dataCorrupted(let context) where !context.codingPath.isEmpty:
      "\(place(context)) has a value that sbd doesn't know"
    default: "it isn't JSON"
    }
  }

  private static func place(_ context: DecodingError.Context) -> String {
    let path = context.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
    return path.isEmpty ? "the file" : path
  }
}
