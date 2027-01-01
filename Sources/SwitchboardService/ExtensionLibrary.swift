import Foundation
import SwitchboardCore
import os

/// The installed extensions. config.json says which ones there are, and `~/.sb/extensions/<id>/` holds the manifest of
/// each and the cache of its items. Every method runs off the state queue.
final class ExtensionLibrary: Sendable {
  /// Saves an extension's entry in config.json, or removes it for nil.
  typealias Save = (_ id: String, _ entry: InstalledExtension?) throws -> Void

  private struct Entry {
    var installed: InstalledExtension
    /// The source, or why sbd can't read the manifest.
    var source: Result<ManifestSource, APIError>
    /// The browser sign-in of a manifest with the auth `oauth`. A manifest that sbd can't read keeps the earlier one,
    /// so a removal or a new manifest still ends it.
    var auth: MCPAuth?
  }

  private let root: String
  private let allowLoopback: Bool
  private let security: String
  private let open: String
  private let signInSeconds: Int
  private let entries = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])
  /// config.json's `extensions.order`. It can hold ids that aren't installed.
  private let order: OSAllocatedUnfairLock<[String]>
  /// Held through a change, so two changes of one extension don't mix. A sign-out or a removal can hold it for more
  /// than 30 seconds, while a refresh ends. So nothing that only reads takes it, and neither does a cancel.
  private let changing = NSLock()

  init(root: String, settings: ExtensionSettings) {
    self.root = root
    allowLoopback = settings.allowLoopback
    security = settings.security.expandingTilde
    open = settings.open.expandingTilde
    signInSeconds = settings.signInSeconds
    order = OSAllocatedUnfairLock(initialState: settings.order)
  }

  /// The sources of the extensions that are on, by id.
  var sources: [String: ManifestSource] {
    entries.withLock { $0 }.compactMapValues { $0.installed.enabled ? try? $0.source.get() : nil }
  }

  /// The source of the extension, also while it is off. nil for one that isn't installed, and for one whose manifest sbd
  /// can't read.
  func source(_ id: String) -> ManifestSource? { try? entries.withLock { $0[id] }?.source.get() }

  /// Reads the manifests of config.json's extensions when sbd starts. The keys load in the background, because a
  /// locked Keychain can take 10 seconds to answer.
  func load(_ installed: [String: InstalledExtension]) {
    for (id, entry) in installed {
      if let problem = ExtensionManifest.idProblem(id) {
        logLine("skipping an extension of config.json: \(problem)")
        continue
      }
      put(id, entry)
    }
    // `sb ext` also says whether an extension that is off has its key.
    let sources = entries.withLock { $0.values.compactMap { try? $0.source.get() } }
    DispatchQueue.global(qos: .utility).async { for source in sources { source.loadKey() } }
  }

  // MARK: Reading

  func infos() -> [ExtensionInfo] {
    inOrder(entries.withLock { $0 }.map { Self.info($0.key, $0.value) }, id: \.id)
  }

  /// Sorts by the order that the user chose for the extensions, then by id. An id in that order that isn't installed
  /// moves nothing.
  func inOrder<Value>(_ values: [Value], id: (Value) -> String) -> [Value] {
    let installed = entries.withLock { Set($0.keys) }
    let order = order.withLock { $0 }.filter(installed.contains)
    return values.sorted { a, b in
      let (a, b) = (id(a), id(b))
      return (order.firstIndex(of: a) ?? .max, a) < (order.firstIndex(of: b) ?? .max, b)
    }
  }

  /// config.json's entry of the extension, or nil for one that isn't installed.
  func installed(_ id: String) -> InstalledExtension? { entries.withLock { $0[id] }?.installed }

  private func info(_ id: String) throws -> ExtensionInfo { Self.info(id, try entry(id)) }

  private static func info(_ id: String, _ entry: Entry) -> ExtensionInfo {
    let source: ManifestSource
    switch entry.source {
    case .success(let found): source = found
    case .failure(let error):
      var info = ExtensionInfo(id: id, name: id, enabled: entry.installed.enabled, state: .failed("\(error)"))
      info.source = entry.installed.source
      return info
    }
    let manifest = source.manifest
    let descriptor = WorkItems.cleaned(source.descriptor)
    var info = ExtensionInfo(
      id: id, name: manifest.name, version: manifest.version, description: manifest.description,
      enabled: entry.installed.enabled, approved: source.isApproved, state: descriptor.state,
      signIn: descriptor.signIn, permissions: manifest.permissions,
      settings: manifest.settings.map {
        let own = $0.secret ? nil : entry.installed.settings[$0.key]
        let value = $0.secret ? nil : source.settings[$0.key]
        return .init(
          key: $0.key, label: $0.label, secret: $0.secret, optional: $0.optional, value: value,
          isSet: $0.secret ? source.hasKey : own != nil,
          isUnknown: $0.secret && source.isKeyUnknown ? true : nil,
          isDefault: value != nil && own == nil ? true : nil)
      })
    info.source = entry.installed.source
    return info
  }

  private func entry(_ id: String) throws -> Entry {
    guard let entry = entries.withLock({ $0[id] }) else {
      throw APIError("no extension \(id). sb ext lists the installed ones")
    }
    return entry
  }

  private func folder(_ id: String) -> String { "\(root)/\(id)" }

  private func manifestFile(_ id: String) -> String { "\(folder(id))/manifest.json" }

  /// Reads the extension's manifest and replaces its source. The old source writes no file after this. The new source
  /// shares the old one's sign-in while the server is the same, so the two never spend one refresh token.
  private func put(_ id: String, _ installed: InstalledExtension) {
    let old = entries.withLock { $0[id] }
    var auth = old?.auth
    let source: Result<ManifestSource, APIError>
    do {
      let manifest = try manifest(cached(id, installed.source))
      guard manifest.id == id else { throw APIError("the manifest in \(folder(id)) has the id \(manifest.id)") }
      if auth?.server != manifest.server { auth = makeAuth(for: manifest) }
      let origin = manifest.server.origin
      let security = security
      let key = manifest.server.apiKey.map {
        APIKeyCredential($0) { try ExtensionKey.read(id: id, origin: origin, security: security) }
      }
      source = .success(ManifestSource(manifest, installed, folder: folder(id), credential: auth ?? key))
    } catch {
      let why = ExtensionManifest.plainError(error)
      logLine("can't load the extension \(id): \(why)")
      source = .failure(APIError(why))
    }
    let replaced = old?.auth === auth ? nil : old?.auth
    // `add` already deleted this sign-in, unless someone changed the manifest's file in the folder.
    do { try replaced?.signOut() } catch { logLine("can't delete the old sign-in of \(id): \(error)") }
    let entry = Entry(installed: installed, source: source, auth: auth)
    entries.withLock { $0[id] = entry }
    try? old?.source.get().retire()
    replaced?.close()
    if let problem = Self.signInProblem(id, entry) { auth?.cancel(problem.description) }
  }

  /// nil for a manifest without a browser sign-in.
  private func makeAuth(for manifest: ExtensionManifest) -> MCPAuth? {
    guard manifest.server.oauth != nil else { return nil }
    let open = open
    return MCPAuth(
      id: manifest.id, name: manifest.name, server: manifest.server, security: security,
      open: { try Browser.open($0, with: open) }, seconds: signInSeconds, allowLoopback: allowLoopback)
  }

  /// The bytes of the installed manifest. For an extension from a marketplace, it throws unless they are the pinned
  /// ones, so bytes that the user didn't approve never become a source, also after a crash in an update.
  private func cached(_ id: String, _ source: ExtensionOrigin?) throws -> Data {
    let data: Data
    do {
      data = try Self.read(manifestFile(id), "\(id)'s manifest")
    } catch let error where source != nil {
      throw APIError("\(error). Run sb ext update \(id) to install it again")
    }
    if let source, sha256Hex(data) != source.pin.sha256 {
      throw APIError("\(id)'s manifest isn't the one that you installed. Run sb ext update \(id) to install it again")
    }
    return data
  }

  private static func read(_ path: String, _ what: String) throws -> Data {
    try BoundedFile.contents(of: path, maxBytes: ExtensionManifest.maxBytes) { APIError("\(what) \($0)") }
  }

  /// The manifest that the bytes hold. Its text has exactly these bytes.
  func manifest(_ data: Data) throws -> ExtensionManifest {
    do {
      return try ExtensionManifest(text: try Marketplaces.text(data, "the manifest"), allowLoopback: allowLoopback)
    } catch {
      throw APIError(ExtensionManifest.plainError(error))
    }
  }

  // MARK: Changes

  /// The bytes of the manifest file that `sb ext add` names.
  static func file(at path: String) throws -> Data { try read(path, "the path \(path)") }

  /// Installs a local manifest without an approval. An installed extension with the same id gets the new manifest and
  /// keeps its approval, its switch, and the settings that the new manifest still has. The approval counts only while
  /// the new manifest asks for the same permissions. A sign-in goes when the server or how to sign in to it changes.
  /// When sbd can't delete the sign-in, the old manifest stays. An extension from a marketplace becomes a local one.
  func add(_ data: Data, save: Save) throws -> ExtensionInfo {
    try install(data, save: save) { _, old in
      var installed = old ?? InstalledExtension()
      installed.source = nil
      return installed
    }
  }

  /// What the user approved: the bytes and the permissions of the manifest that they saw.
  struct Approval {
    let sha256: String
    let permissions: String
  }

  /// Why the extension can't come from the marketplace, or nil. An installed extension changes only from its own
  /// source, so another marketplace can't take over its id.
  static func problem(_ id: String, from marketplace: MarketplaceRef, over old: InstalledExtension?) -> APIError? {
    guard let old, old.source?.marketplace != marketplace else { return nil }
    let from = old.source.map { "the marketplace \($0.marketplace.text)" } ?? "a local file"
    return APIError(
      "\(id) is installed from \(from). Run sb ext rm \(id) before you install it from \(marketplace.text)")
  }

  /// What an install of the bytes would put in place. It changes nothing. `source` is nil for a local file, and `id`
  /// is the one that the marketplace names.
  func offer(_ data: Data, from source: ExtensionOrigin?, as id: String? = nil) throws -> ExtensionOffer {
    let manifest = try manifest(data, as: id)
    let entry = entries.withLock { $0[manifest.id] }
    if let source, let problem = Self.problem(manifest.id, from: source.marketplace, over: entry?.installed) {
      throw problem
    }
    return ExtensionOffer(
      manifest: manifest, source: source, sha256: sha256Hex(data), installed: entry?.installed,
      installedPermissions: try? entry?.source.get().manifest.permissions)
  }

  private func manifest(_ data: Data, as id: String?) throws -> ExtensionManifest {
    let manifest = try manifest(data)
    guard id == nil || manifest.id == id else {
      throw APIError("the marketplace offers this manifest as \(id ?? ""), but its id is \(manifest.id)")
    }
    return manifest
  }

  /// Installs a local file's bytes as approved. It refuses others than the ones that the user saw.
  func install(file data: Data, _ approval: Approval, save: Save) throws -> ExtensionInfo {
    try install(data, save: save) { manifest, old in try Self.approved(old, manifest, data, approval, from: nil) }
  }

  /// Installs the bytes that `source` pins as approved. It refuses others than the ones that the user saw. `before` is
  /// the extension's entry from before the download, and it refuses when the entry has changed since.
  func install(
    _ data: Data, from source: ExtensionOrigin, as id: String, _ approval: Approval, before: InstalledExtension?,
    save: Save
  ) throws -> ExtensionInfo {
    try install(data, as: id, save: save) { manifest, old in
      guard old == before else { throw APIError("\(id) changed during the download. Try again") }
      if let problem = Self.problem(id, from: source.marketplace, over: old) { throw problem }
      return try Self.approved(old, manifest, data, approval, from: source)
    }
  }

  /// The entry of an approved manifest, with the switch and the settings of the old entry.
  private static func approved(
    _ old: InstalledExtension?, _ manifest: ExtensionManifest, _ data: Data, _ approval: Approval,
    from source: ExtensionOrigin?
  ) throws -> InstalledExtension {
    guard sha256Hex(data) == approval.sha256 else {
      throw APIError("this isn't the manifest that you looked at: its SHA-256 differs. Look at it again")
    }
    guard manifest.permissions.hash == approval.permissions else {
      throw APIError("\(manifest.id) asks for other permissions than the ones you approved. Look at them again")
    }
    var installed = old ?? InstalledExtension()
    installed.approved = approval.permissions
    installed.source = source
    return installed
  }

  /// Writes the manifest's bytes and saves the entry that `edit` makes from the installed one, which is nil for a new
  /// extension. `edit` runs before anything changes, so it can refuse. It runs while `changing` is held, so
  /// it must not call a method that takes the lock.
  private func install(
    _ data: Data, as id: String? = nil, save: Save,
    edit: (_ manifest: ExtensionManifest, _ old: InstalledExtension?) throws -> InstalledExtension
  ) throws -> ExtensionInfo {
    let manifest = try manifest(data, as: id)
    return try changing.withLock {
      let id = manifest.id
      let old = entries.withLock { $0[id] }
      var installed = try edit(manifest, old?.installed)
      let keys = Set(manifest.settings.filter { !$0.secret }.map(\.key))
      installed.settings = installed.settings.filter { keys.contains($0.key) }
      let signsOut = old?.auth.map { $0.server != manifest.server } ?? false
      if signsOut {
        try old?.auth?.signOut()
        dropItems(id)
      } else if let old, old.auth == nil, case .failure = old.source,
        old.installed.approved != manifest.permissions.hash
      {
        try dropOtherSignIns(than: manifest)
      }
      let file = URL(fileURLWithPath: manifestFile(id))
      let oldData = try? Self.read(file.path, "")
      var isWritten = false
      do {
        try FileManager.default.createDirectory(atPath: folder(id), withIntermediateDirectories: true)
        // The entry comes last. After a crash in between, config.json doesn't name a new extension's folder, and the
        // old entry of an extension from a marketplace pins other bytes. Neither loads.
        try data.write(to: file, options: .atomic)
        isWritten = true
        return try update(id, installed, save)
      } catch {
        do {
          if isWritten {
            if let oldData {
              try oldData.write(to: file, options: .atomic)
            } else {
              try FileManager.default.removeItem(at: file)
            }
          }
        } catch {
          logLine("can't put back the old manifest of \(id): \(error)")
        }
        // `dropItems` retired the source, and a retired one makes no more calls for a link.
        if let old { load(id, old.installed) }
        throw error
      }
    }
  }

  /// Deletes the API key and the sign-in of the extension, unless the Keychain holds one for the manifest's server. It
  /// is for an extension whose old manifest sbd can't read, so sbd doesn't know the server that the user signed in to.
  /// What sbd can't read from the Keychain goes too.
  ///
  /// When it keeps one, it changes nothing in the Keychain. An item of another server beside it stays until `remove`,
  /// and sbd never sends it, because each read names the server's origin.
  private func dropOtherSignIns(than manifest: ExtensionManifest) throws {
    let (id, server) = (manifest.id, manifest.server)
    if server.oauth != nil,
      (try? MCPAuth.saved(id, for: server, security: security, allowLoopback: allowLoopback)) != nil
    {
      return
    }
    if server.apiKey != nil, (try? ExtensionKey.read(id: id, origin: server.origin, security: security)) != nil {
      return
    }
    try ExtensionKey.delete(id: id, security: security)
    dropItems(id)
  }

  /// Approves the permission set whose hash is `permissions`. It refuses another hash than the manifest's own, because
  /// the user then approves a set that they didn't see.
  func approve(_ id: String, permissions: String, save: Save) throws -> ExtensionInfo {
    try changing.withLock {
      let entry = try entry(id)
      guard try entry.source.get().manifest.permissions.hash == permissions else {
        throw APIError("\(id) now asks for other permissions than the ones you approved. Look at them again")
      }
      var installed = entry.installed
      installed.approved = permissions
      return try update(id, installed, save)
    }
  }

  func enable(_ id: String, _ enabled: Bool, save: Save) throws -> ExtensionInfo {
    try changing.withLock {
      var installed = try entry(id).installed
      installed.enabled = enabled
      return try update(id, installed, save)
    }
  }

  /// Sets each setting that `values` names, and clears the ones whose value is null. It checks every value before it
  /// saves the first. No error holds a value.
  func set(_ id: String, _ values: [String: JSON], save: Save) throws -> ExtensionInfo {
    try changing.withLock {
      let entry = try entry(id)
      let manifest = try entry.source.get().manifest
      var installed = entry.installed
      /// The API key's new value, where null deletes the key. nil when `values` doesn't name it.
      var secret: JSON?
      for (key, value) in values.sorted(by: { $0.key < $1.key }) {
        guard let setting = manifest.settings.first(where: { $0.key == key }) else {
          throw APIError("\(id) has no setting \(key)")
        }
        guard value == .null || value.string != nil else { throw APIError("the value of \(key) isn't text") }
        if setting.secret {
          if let text = value.string { try ExtensionKey.check(text) }
          secret = value
        } else {
          if let text = value.string, !ExtensionManifest.Setting.takes(text) {
            throw APIError("the value of \(key) needs \(ExtensionManifest.Setting.valueRule)")
          }
          installed.settings[key] = value.string
        }
      }
      guard let secret else { return try update(id, installed, save) }
      do {
        try ExtensionKey.delete(id: id, security: security)
      } catch {
        // `security` can have deleted the key before it failed. The items stay, because no other key can be there.
        load(id, entry.installed)
        throw error
      }
      dropItems(id)
      do {
        if let key = secret.string {
          try ExtensionKey.add(key, id: id, origin: manifest.server.origin, security: security)
        }
        return try update(id, installed, save)
      } catch {
        // The retired source makes no more calls for a link, and only a new one reads the key again. The add can have
        // failed before or after it saved the key.
        load(id, entry.installed)
        throw error
      }
    }
  }

  /// Saves the order of the extensions: `ids`, and then the ids of the old order that `ids` doesn't name.
  func setOrder(_ ids: [String], save: (_ order: [String]) throws -> Void) throws {
    try changing.withLock {
      var seen: Set<String> = []
      for id in ids {
        _ = try entry(id)
        guard seen.insert(id).inserted else { throw APIError("the order names \(id) twice") }
      }
      let new = ids + order.withLock { $0 }.filter { !seen.contains($0) }
      try save(new)
      order.withLock { $0 = new }
    }
  }

  /// Deletes the cached items, because another key or sign-in can belong to another person, whose items differ. The
  /// caller then loads the source again. A read in flight would write the file again, so the source retires first.
  private func dropItems(_ id: String) {
    try? entries.withLock { $0[id] }?.source.get().retire()
    try? FileManager.default.removeItem(atPath: ManifestSource.cacheFile(folder(id)))
  }

  /// Removes the extension, its API key or its sign-in, and its folder. Sessions that started from it keep their
  /// item's reference. It returns the result of `dropLinks`, which runs once no start can find the source any more and
  /// before another extension can get the id. When sbd can't delete the folder, it finishes the rest and then throws.
  /// `check` runs before anything changes, so it can refuse.
  func remove(
    _ id: String, save: Save, check: () throws -> Void = {}, dropLinks: () throws -> Int
  ) throws -> Int {
    try changing.withLock {
      let entry = try entry(id)
      try check()
      // A key that stays in the Keychain has no command that finds it later, so its deletion comes first.
      do {
        if let auth = entry.auth {
          try auth.signOut()
        } else {
          try ExtensionKey.delete(id: id, security: security)
        }
        try save(id, nil)
      } catch {
        // The key can be gone, and the source still has it in memory.
        load(id, entry.installed)
        throw error
      }
      order.withLock { $0.removeAll { $0 == id } }
      let old = entries.withLock { $0.removeValue(forKey: id) }
      try? old?.source.get().retire()
      old?.auth?.close()
      let folderProblem = deleteFolder(id)
      let links = Result { try dropLinks() }
      if let folderProblem {
        if case .failure(let error) = links { throw APIError("\(folderProblem). \(error)") }
        throw folderProblem
      }
      return try links.get()
    }
  }

  /// Why the extension's folder stays, or nil once it is gone.
  private func deleteFolder(_ id: String) -> APIError? {
    do {
      try FileManager.default.removeItem(atPath: folder(id))
      return nil
    } catch {
      // The same error also comes when another process deletes a file in the folder first, and the folder then stays.
      if !FileManager.default.fileExists(atPath: folder(id)) { return nil }
      return APIError(
        "sbd removed \(id), but it can't delete \(folder(id)), which can hold text of its items: \(error.localizedDescription)"
      )
    }
  }

  // MARK: The browser sign-in

  /// Why the user can't sign in to the extension now, or nil.
  private static func signInProblem(_ id: String, _ entry: Entry) -> APIError? {
    switch entry.source {
    case .failure(let error): return error
    case .success(let source):
      let name = source.manifest.name
      if source.manifest.server.oauth == nil { return APIError("\(name) has no sign-in in the browser") }
      if !entry.installed.enabled { return APIError("\(name) is off. Run sb ext on \(id)") }
      return source.isApproved ? nil : APIError("\(name) needs your approval. Run sb ext approve \(id)")
    }
  }

  /// Throws unless the user can sign in to the extension now. The caller holds `changing`.
  private func requireSignIn(_ id: String) throws -> (auth: MCPAuth, installed: InstalledExtension) {
    let entry = try entry(id)
    if let problem = Self.signInProblem(id, entry) { throw problem }
    return (try Self.auth(of: id, entry), entry.installed)
  }

  /// Throws unless the user can still sign in to the extension through `auth`. The caller holds `changing`.
  private func requireSignIn(_ id: String, through auth: MCPAuth) throws -> InstalledExtension {
    let current = try requireSignIn(id)
    guard current.auth === auth else { throw APIError("\(id) changed, so sbd stopped this sign-in") }
    return current.installed
  }

  private func auth(of id: String) throws -> MCPAuth { try Self.auth(of: id, try entry(id)) }

  private static func auth(of id: String, _ entry: Entry) throws -> MCPAuth {
    guard let auth = entry.auth else { throw APIError("\(id) has no sign-in in the browser") }
    return auth
  }

  /// Opens the sign-in page, or answers what the user has to say yes to. `answered` is the user's yes, which is the
  /// value of the question that it answers. The sign-in goes on after this returns. `signedIn` runs once sbd has saved
  /// the tokens and loaded the source again.
  func beginSignIn(
    _ id: String, answered: ApprovedSignIn?, save: Save, signedIn: @escaping @Sendable () -> Void
  ) throws -> SignInAnswer {
    let auth = try changing.withLock { try requireSignIn(id).auth }
    return try auth.begin(
      check: { _ = try changing.withLock { try requireSignIn(id, through: auth) } },
      isAllowed: { asked in
        try changing.withLock {
          let installed = try requireSignIn(id, through: auth)
          if installed.approvedSignIn == asked { return true }
          guard answered == asked else { return false }
          try remember(asked, of: id, installed, save)
          return true
        }
      },
      finish: { [self] in
        try finishSignIn(id, auth, $0, $1)
        signedIn()
      })
  }

  /// Saves the yes before the sign-in goes on, because Open Again begins another one. It keeps the loaded source, which
  /// the sign-in uses. The caller holds `changing`.
  private func remember(_ yes: ApprovedSignIn, of id: String, _ installed: InstalledExtension, _ save: Save) throws {
    var installed = installed
    installed.approvedSignIn = yes
    try save(id, installed)
    entries.withLock { [installed] in $0[id]?.installed = installed }
  }

  /// Saves the tokens of the attempt and loads the source again without the items of an earlier sign-in. An attempt
  /// that ended changes nothing, because `store` comes first and throws.
  private func finishSignIn(_ id: String, _ auth: MCPAuth, _ attempt: String, _ tokens: MCPOAuth.Record) throws {
    try changing.withLock {
      let installed = try requireSignIn(id, through: auth)
      try auth.store(tokens, attempt)
      dropItems(id)
      put(id, installed)
    }
  }

  /// Waits until the sign-in ends, and throws why it failed.
  func waitForSignIn(_ id: String, _ attempt: String) throws -> ExtensionInfo {
    try auth(of: id).outcome(attempt)
    return try info(id)
  }

  /// Ends the sign-in that waits for the browser. An earlier sign-in stays.
  func cancelSignIn(_ id: String) throws -> ExtensionInfo {
    try auth(of: id).cancel("you cancelled the sign-in")
    return try info(id)
  }

  /// Deletes the sign-in and the cached items. It also works while the extension is off or not approved.
  func signOut(_ id: String) throws -> ExtensionInfo {
    try changing.withLock {
      try auth(of: id).signOut()
      dropItems(id)
      put(id, try entry(id).installed)
      return try info(id)
    }
  }

  /// Saves the entry and loads the extension with it.
  private func update(_ id: String, _ installed: InstalledExtension, _ save: Save) throws -> ExtensionInfo {
    try save(id, installed)
    load(id, installed)
    return try info(id)
  }

  private func load(_ id: String, _ installed: InstalledExtension) {
    put(id, installed)
    try? entry(id).source.get().loadKey()
  }
}

/// The API key of an extension in the login Keychain: the item `switchboard-ext-<id>`, whose account is the origin of
/// the server that the user entered the key for. A manifest that moves to another origin finds no key.
enum ExtensionKey {
  static func service(_ id: String) -> String { "switchboard-ext-\(id)" }

  /// Throws unless the text can be a key. sbd cuts every copy of the key out of what a server answers, so a shorter
  /// one would cut words out of items.
  static func check(_ key: String) throws {
    guard (8...2_000).contains(key.utf8.count), key.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else {
      throw APIError("the key needs 8 to 2,000 ASCII characters and no space")
    }
  }

  /// The key, or nil when the Keychain has none for the origin. No error holds the key.
  static func read(id: String, origin: String, security: String) throws -> String? {
    guard let stored = try stored(id: id, account: origin, security: security, what: "key") else { return nil }
    // `security -i` takes only some characters, so the item holds the key in base64.
    let text = stored.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let key = Data(base64Encoded: text).map({ String(decoding: $0, as: UTF8.self) }),
      (try? check(key)) != nil
    else { throw APIError("the Keychain item \(service(id)) doesn't hold a key that sbd saved. Set it again") }
    return key
  }

  /// The text of the extension's item for the account, or nil when the Keychain has none. An error calls it `what`
  /// and doesn't hold it.
  static func stored(id: String, account: String, security: String, what: String) throws -> String? {
    let (read, timedOut) = Keychain.genericPassword(service: service(id), account: account, security: security)
    if timedOut { throw APIError("\(security) did not answer within 10 s") }
    switch read {
    case .notFound: return nil
    case .cannotRun(let error): throw APIError("can't run \(security): \(error.localizedDescription)")
    case .failed(let why, _):
      throw APIError("can't read the \(what) of \(id) from the Keychain: \(oneLine(why, max: 300))")
    case .found(let text): return text
    }
  }

  /// Adds the key and reads it back. The caller deletes the old one and those of other origins first.
  static func add(_ key: String, id: String, origin: String, security: String) throws {
    try Keychain.setGenericPassword(
      service: service(id), account: origin, value: Data(key.utf8).base64EncodedString(), security: security)
    guard try read(id: id, origin: origin, security: security) == key else {
      throw APIError("sbd couldn't save the key to the login Keychain")
    }
  }

  static func delete(id: String, security: String) throws {
    try Keychain.deleteGenericPasswords(service: service(id), security: security)
  }
}
