import Foundation
import SwitchboardCore
import os

/// The source of an installed extension. It makes every call to the extension's MCP server itself, and calls only the
/// tools that the manifest names. `list` answers from a cache that a file keeps between runs of sbd.
final class ManifestSource: WorkItemSource {
  /// The longest wait before sbd reads a source that keeps failing again, unless its `pollSeconds` is longer.
  private static let maxBackoffSeconds = 1_800

  private struct Cache: Codable {
    /// `digest` of the source that wrote the cache. Another manifest or other settings can list other items.
    var digest: String
    var views: [String: WorkItemList] = [:]
  }

  private struct State {
    var cache: Cache
    /// When the last read of the server began.
    var attemptedAt: Int64?
    /// How many reads of the server have begun.
    var reads = 0
    /// How many reads in a row had a view that failed.
    var failures = 0
    /// Whether a read that `list` started is on its way.
    var polling = false
  }

  var id: String { manifest.id }
  let manifest: ExtensionManifest
  let installed: InstalledExtension
  let isApproved: Bool
  /// The values of the settings that aren't secret, with the manifest's defaults. Everything that needs a value reads
  /// this and not `installed`, which holds only what the user set.
  let settings: [String: String]
  /// The views whose optional settings all have a value.
  private let views: [ExtensionManifest.View]
  private let folder: String
  /// nil for a server that takes no sign-in.
  private let credential: ExtensionCredential?

  /// What tells the credential that the server refused the secret it has now, which renews a sign-in in the browser.
  func signInRenewal() -> (@Sendable () -> Void)? {
    guard let credential, let secret = (try? credential.header())?.secret else { return nil }
    let id = manifest.id
    return {
      logFailure("\(id): can't renew the sign-in after the refused claim") {
        _ = try credential.rejected(secret, afterRetry: false)
      }
    }
  }
  private let now: @Sendable () -> Int64
  private let state: OSAllocatedUnfairLock<State>
  /// Held through a read of the server, so two reads store their results in the order that they began.
  private let reading = NSLock()
  /// Whether the source may no longer write its cache's file. A write holds the lock.
  private let retired = OSAllocatedUnfairLock(initialState: false)

  /// `folder` holds the cache's file.
  init(
    _ manifest: ExtensionManifest, _ installed: InstalledExtension, folder: String,
    credential: ExtensionCredential?, now: @escaping @Sendable () -> Int64 = { nowMs() }
  ) {
    self.manifest = manifest
    self.installed = installed
    isApproved = installed.approved == manifest.permissions.hash
    let settings = manifest.filled(installed.settings)
    self.settings = settings
    views = manifest.list.views.filter { $0.needs.allSatisfy { settings[$0] != nil } }
    self.folder = folder
    self.credential = credential
    self.now = now
    let digest = Self.digest(manifest, settings)
    let saved = (try? Data(contentsOf: URL(fileURLWithPath: Self.cacheFile(folder))))
      .flatMap { try? JSONCoding.decoder.decode(Cache.self, from: $0) }
    state = OSAllocatedUnfairLock(
      initialState: State(cache: saved.flatMap { $0.digest == digest ? $0 : nil } ?? Cache(digest: digest)))
  }

  static func cacheFile(_ folder: String) -> String { "\(folder)/items.json" }

  private static func digest(_ manifest: ExtensionManifest, _ settings: [String: String]) -> String {
    let parts = [manifest.text, JSON.object(settings.mapValues(JSON.string)).text]
    return sha256Hex(Data(JSON.array(parts.map(JSON.string)).text.utf8))
  }

  /// Stops the source from writing its cache's file again. Its folder can then go away while a read runs.
  func retire() { retired.withLock { $0 = true } }

  /// Whether the extension was turned off, removed, or loaded again since this source was made.
  var isRetired: Bool { retired.withLock { $0 } }

  // MARK: What the source needs

  /// Whether the last read of the Keychain found the credential.
  var hasKey: Bool { credential?.isSet ?? false }

  /// Whether no read of the Keychain has worked, so it can hold the credential although `hasKey` is false.
  var isKeyUnknown: Bool { credential?.isUnknown ?? false }

  /// What keeps the source from calling its server, or nil. It reads no Keychain, because the app asks for it every
  /// few seconds.
  private var blocked: SourceDescriptor.State? {
    if !isApproved { return .needsApproval }
    let missing = manifest.settings.contains { !$0.secret && !$0.optional && settings[$0.key] == nil }
    if missing || views.isEmpty { return .needsSettings }
    return credential?.blocked
  }

  /// Reads the credential unless an earlier read found it.
  func loadKey() { credential?.load() }

  /// Why the source can't call its server, or nil when it can.
  var refusal: APIError? {
    switch blocked {
    case .needsApproval: APIError("\(manifest.name) needs your approval. Run sb ext approve \(manifest.id)")
    case .needsSettings:
      APIError("\(manifest.name) needs settings. sb ext lists them, and sb ext set \(manifest.id) sets one")
    case .needsSignIn: signInNeeded
    case .failed(let why): APIError(why)
    case .ready, nil: nil
    }
  }

  private func requireUsable() throws {
    loadKey()
    if let refusal { throw refusal }
  }

  /// Calls a tool that the manifest names with these arguments, and returns its answer.
  typealias Ask = (_ tool: String, _ args: JSON) throws -> JSON

  /// Opens a session with the server and passes `body` what calls its tools. Every call that the source makes goes
  /// through here, so no call happens without the approval, the settings, and the credential. `values` fills in the
  /// headers.
  ///
  /// The session of a read has `server.readHeaders` too, so a `body` that writes passes false for `isRead`. After a 401
  /// and a renewed sign-in, this opens the session once more. It runs a `body` that got the 401 itself again only for a
  /// read, because the server can have run the tool.
  func connected<T>(isRead: Bool, _ values: [String: String], _ body: (@escaping Ask) throws -> T) throws -> T {
    try requireUsable()
    return try open(isRead: isRead, headers: try manifest.headers(isRead: isRead, values), body)
  }

  /// `connected(isRead:_:_:)` with headers that are filled in already, which a link saved at its start.
  func connected<T>(isRead: Bool, headers: [String: String], _ body: (@escaping Ask) throws -> T) throws -> T {
    try requireUsable()
    return try open(isRead: isRead, headers: headers, body)
  }

  private func open<T>(isRead: Bool, headers: [String: String], _ body: (@escaping Ask) throws -> T) throws -> T {
    let signsIn = manifest.server.oauth != nil
    var isRetry = false
    while true {
      let header = try credential?.header()
      if signsIn, header == nil { throw signInNeeded }
      var isOpen = false
      do {
        let connection = try MCPConnection(
          over: MCPHTTPTransport(
            url: manifest.server.url,
            headers: Self.sent(headers, credential: header.map { ($0.name, $0.value) }),
            secret: header?.secret ?? "",
            sendsVersion: true, transport: signsIn ? MCPHTTPTransport.isolated : MCPHTTPTransport.live),
          params: manifest.requests.clientName.map(MCPClient.initializeParams(clientName:))
            ?? MCPClient.initializeParams)
        isOpen = true
        return try body { try self.answer($0, $1, over: connection) }
      } catch let error as MCPError {
        guard case .http(status: 401, _) = error, let credential, let header,
          try credential.rejected(header.secret, afterRetry: isRetry), !isRetry
        else { throw refusal ?? APIError(error.message(server: manifest.name)) }
        guard isRead || !isOpen else {
          throw APIError("\(manifest.name) refused the sign-in. sbd renewed the sign-in, so try again")
        }
        isRetry = true
      }
    }
  }

  /// The headers of a request. The credential's header replaces one of the same name in any case, because a link's
  /// saved headers can be from a manifest that used the name for something else.
  static func sent(_ headers: [String: String], credential: (name: String, value: String)?) -> [String: String] {
    guard let credential else { return headers }
    var sent = headers.filter { $0.key.lowercased() != credential.name.lowercased() }
    sent[credential.name] = credential.value
    return sent
  }

  private func answer(_ tool: String, _ args: JSON, over connection: MCPConnection) throws -> JSON {
    guard let command = manifest.requests.command else { return try connection.answer(tool, args) }
    let result = try connection.callTool(
      command.tool, command.arguments(running: tool, args), running: tool)
    // The command tool puts the inner tool's output in the text, so this doesn't read `structuredContent`.
    return try connection.textAnswer(of: result, tool: tool)
  }

  private var signInNeeded: APIError {
    APIError("\(manifest.name) needs you to sign in. Run sb ext signin \(manifest.id)")
  }

  // MARK: The list

  var descriptor: SourceDescriptor {
    let blocked = blocked
    let views = views.isEmpty ? manifest.list.views : views
    let lists = state.withLock { $0.cache.views }
    let first = lists[views[0].id]
    var shown = SourceDescriptor.State.ready
    if !lists.values.contains(where: { $0.polledAt != nil }), let error = first?.error { shown = .failed(error) }
    return SourceDescriptor(
      id: manifest.id, title: manifest.name, symbol: manifest.icon, kind: .extension,
      views: views.map { .init(id: $0.id, title: $0.title) },
      actions: manifest.actions.map {
        .init(
          id: $0.id, title: $0.title, confirm: $0.confirm, needsDetail: $0.hasCondition ? true : nil,
          hasResult: $0.hasResult ? true : nil)
      },
      state: blocked ?? shown, count: first.flatMap { $0.polledAt == nil ? nil : $0.total ?? $0.items.count },
      ownPrompt: manifest.preset != nil, links: manifest.link.map { _ in .init(takesOver: manifest.takesOver) },
      signIn: credential?.signIn, sessionMcp: manifest.sessionMcp,
      startNeedsDetail: manifest.startHasCondition ? true : nil)
  }

  /// The view's items from the cache. It starts a read of the server when the cache is older than the manifest's
  /// `pollSeconds`, so sbd polls a source only while something asks for its items. A failed read of the API key keeps
  /// the cached items, and the next due read tries the key again.
  func list(view: String) -> WorkItemList {
    var keyError: String?
    if case .failed(let why)? = blocked {
      keyError = why
    } else if let refusal {
      return WorkItemList(source: manifest.id, view: view, items: [], error: refusal.description)
    }
    pollWhenDue()
    var list =
      state.withLock { $0.cache.views[view] } ?? WorkItemList(source: manifest.id, view: view, items: [])
    if let keyError { list.error = keyError }
    return list
  }

  private func pollWhenDue() {
    let now = now()
    let asked = state.withLock { state -> Int? in
      let last = max(state.attemptedAt ?? 0, state.cache.views.values.compactMap(\.polledAt).min() ?? 0)
      guard !state.polling, !isFresh(last, within: Self.waitMs(manifest.list.pollSeconds, state.failures), now: now)
      else {
        return nil
      }
      state.polling = true
      return state.reads
    }
    guard let asked else { return }
    DispatchQueue.global(qos: .utility).async { [self] in
      read(after: asked)
      state.withLock { $0.polling = false }
    }
  }

  /// How long after a read the next one is due. Each failure in a row doubles it, to at most 30 minutes.
  private static func waitMs(_ pollSeconds: Int, _ failures: Int) -> Int64 {
    Int64(max(pollSeconds, min(pollSeconds << min(failures, 10), maxBackoffSeconds))) * 1000
  }

  func refresh(olderThan ms: Int64) {
    let asked = state.withLock { $0.reads }
    if hasFreshViews(within: ms) { return }
    read(after: asked, unlessWithin: ms)
  }

  /// Whether the last successful read of every view is less than `ms` old.
  private func hasFreshViews(within ms: Int64) -> Bool {
    let now = now()
    let lists = state.withLock { $0.cache.views }
    return !views.isEmpty && views.allSatisfy { isFresh(lists[$0.id]?.polledAt, within: ms, now: now) }
  }

  /// Reads every view, each in a session of its own and all at once, so the slowest one sets the time. A view that
  /// fails keeps its last items. It does nothing when a read has begun since `asked` reads had, or when every view is
  /// less than `ms` old.
  private func read(after asked: Int, unlessWithin ms: Int64 = 0) {
    reading.withLock {
      // The read that held the lock can have begun before the caller counted the reads.
      if hasFreshViews(within: ms) { return }
      let began = now()
      let isFirst = state.withLock { state -> Bool in
        guard state.reads == asked else { return false }
        state.reads += 1
        state.attemptedAt = began
        return true
      }
      guard isFirst else { return }
      loadKey()
      guard blocked == nil else { return }
      let results = concurrentMap(views) { view in Result { try self.read(view) } }
      let polledAt = now()
      let cache = state.withLock { state -> Cache in
        var lists: [String: WorkItemList] = [:]
        for (view, result) in zip(views, results) {
          switch result {
          case .success(var list):
            list.polledAt = polledAt
            lists[view.id] = list
          case .failure(let error):
            var last = state.cache.views[view.id] ?? WorkItemList(source: manifest.id, view: view.id, items: [])
            last.error = "\(error)"
            lists[view.id] = last
          }
        }
        state.cache.views = lists
        state.failures = lists.values.contains { $0.error != nil } ? state.failures + 1 : 0
        return state.cache
      }
      save(cache)
    }
  }

  private func save(_ cache: Cache) {
    retired.withLock { retired in
      guard !retired else { return }
      do {
        try JSONCoding.encoder.encode(cache).write(
          to: URL(fileURLWithPath: Self.cacheFile(folder)), options: .atomic)
      } catch {
        logLine("can't save the items of \(manifest.id): \(error)")
      }
    }
  }

  /// The view's rows, from as many calls as its pages take. The offset and the cap count the server's rows, so a
  /// server that ignores the offset still ends.
  private func read(_ view: ExtensionManifest.View) throws -> WorkItemList {
    let list = manifest.list
    let values = ExtensionManifest.values(settings: settings)
    let args = try ExtensionManifest.arguments(.object(view.args), values).object ?? [:]
    return try connected(isRead: true, values) { ask in
      var items: [WorkItem] = []
      var seen: Set<String> = []
      var count = 0
      var total: Int?
      var more = false
      while true {
        var args = args
        let room = WorkItems.maxItems - count
        let size = min(list.paging?.pageSize ?? 0, room)
        if let paging = list.paging {
          args[paging.offset] = .number(Double(count))
          args[paging.limit] = .number(Double(size))
        }
        let answer = try ask(list.tool, .object(args))
        guard let rows = manifest.rows(in: answer) else {
          throw APIError("\(manifest.name)'s answer to \(list.tool) has no list where list.rows says")
        }
        total = list.total?.value(in: answer)?.int
        for row in rows.prefix(room) {
          if let item = manifest.item(from: row, values: values), seen.insert(item.id).inserted {
            items.append(item)
          }
        }
        count += min(rows.count, room)
        let isFull = count >= WorkItems.maxItems
        if isFull || list.paging == nil || rows.isEmpty || total.map({ count >= $0 }) ?? (rows.count < size) {
          more = rows.count > room || total.map { $0 > count } ?? (isFull && list.paging != nil)
          break
        }
      }
      guard count == 0 || !items.isEmpty else {
        throw APIError("no row of \(manifest.name)'s answer to \(list.tool) has an id where item.id says")
      }
      return WorkItemList(
        source: manifest.id, view: view.id, items: manifest.sorted(items), total: total.map { max($0, items.count) },
        truncated: more)
    }
  }

  // MARK: One item

  var hostsMayRead: Bool { manifest.hostsMayRead }

  func itemId(_ id: String) -> String? { manifest.itemId(id) }

  /// The item's row in the cache, or nil when no view lists it.
  private func cached(_ id: String) -> WorkItem? {
    state.withLock { state in
      state.cache.views.values.lazy.compactMap { $0.items.first { $0.id == id } }.first
    }
  }

  private func values(for id: String) -> [String: String] {
    ExtensionManifest.values(id: id, item: cached(id).map(manifest.named), settings: settings)
  }

  func detail(id: String) throws -> WorkItemDetail {
    let cached = cached(id)
    guard let detail = manifest.detail else {
      try requireUsable()
      guard let cached else { throw APIError("no item \(id) in \(manifest.id)") }
      return manifest.detail(of: cached)
    }
    let values = values(for: id)
    let args = try ExtensionManifest.arguments(detail.args, values)
    let answer = try connected(isRead: true, values) { ask in try ask(detail.tool, args) }
    return try manifest.detail(id: id, answer: answer, cached: cached, settings: settings)
  }

  func perform(action: String, id: String) throws -> JSON {
    guard let action = manifest.actions.first(where: { $0.id == action }) else {
      throw APIError("\(manifest.id) has no action \(action)")
    }
    let values = values(for: id)
    let args = try ExtensionManifest.arguments(action.args, values)
    let answer = try connected(isRead: false, values) { ask in
      do {
        return try ask(action.tool, args)
      } catch MCPError.notJSON(_, let text) {
        // The tool ran, so its prose is an answer and not a failure.
        return JSON.string(text)
      }
    }
    return try manifest.actionResult(of: action.id, in: answer).map { try JSON(encoding: $0) } ?? answer
  }

  func startPlan(_ item: WorkItem, branchPrefix: String) -> StartPlan {
    let named = manifest.named(item)
    let branch = manifest.branch(for: item, prefix: branchPrefix) ?? WorkItems.branch(for: named, prefix: branchPrefix)
    // These two hold only letters, digits, and dashes, so a prompt can have them outside its fences.
    let own = ["item.slug": WorkItems.titleSlug(named), "item.shortId": ExtensionManifest.shortId(item.id)]
    return StartPlan(
      repo: item.repo, branch: branch,
      name: manifest.sessionName(for: item, branch: String(branch.dropFirst(branchPrefix.count))),
      preset: manifest.preset,
      promptValues: ExtensionManifest.values(settings: settings).merging(own) { $1 },
      note: manifest.note)
  }
}
