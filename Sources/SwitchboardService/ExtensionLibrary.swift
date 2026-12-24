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
  /// Held through a change, so two changes of one extension don't mix. A sign-out or a removal can hold it for more
  /// than 30 seconds, while a refresh ends. So nothing that only reads takes it, and neither does a cancel.
  private let changing = NSLock()

  init(root: String, settings: ExtensionSettings) {
    self.root = root
    allowLoopback = settings.allowLoopback
    security = settings.security.expandingTilde
    open = settings.open.expandingTilde
    signInSeconds = settings.signInSeconds
  }

  /// The sources of the extensions that are on, by id.
  var sources: [String: ManifestSource] {
    entries.withLock { $0 }.compactMapValues { $0.installed.enabled ? try? $0.source.get() : nil }
  }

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
    entries.withLock { $0 }.map { Self.info($0.key, $0.value) }.sorted { $0.id < $1.id }
  }

  private func info(_ id: String) throws -> ExtensionInfo { Self.info(id, try entry(id)) }

  private static func info(_ id: String, _ entry: Entry) -> ExtensionInfo {
    let source: ManifestSource
    switch entry.source {
    case .success(let found): source = found
    case .failure(let error):
      return ExtensionInfo(
        id: id, name: id, enabled: entry.installed.enabled, state: .failed(WorkItems.cleanedError("\(error)")))
    }
    let manifest = source.manifest
    let descriptor = WorkItems.cleaned(source.descriptor)
    return ExtensionInfo(
      id: id, name: manifest.name, version: manifest.version, description: manifest.description,
      enabled: entry.installed.enabled, approved: source.isApproved, state: descriptor.state,
      signIn: descriptor.signIn, permissions: manifest.permissions,
      settings: manifest.settings.map {
        let value = $0.secret ? nil : entry.installed.settings[$0.key]
        return .init(
          key: $0.key, label: $0.label, secret: $0.secret, optional: $0.optional, value: value,
          isSet: $0.secret ? source.hasKey : value != nil)
      })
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
      let manifest = try readManifest(manifestFile(id), "\(id)'s manifest").manifest
      guard manifest.id == id else { throw APIError("the manifest in \(folder(id)) has the id \(manifest.id)") }
      if auth?.server != manifest.server { auth = makeAuth(for: manifest) }
      let origin = manifest.server.origin
      let security = security
      let key = manifest.server.apiKey.map {
        APIKeyCredential($0) { try ExtensionKey.read(id: id, origin: origin, security: security) }
      }
      source = .success(ManifestSource(manifest, installed, folder: folder(id), credential: auth ?? key))
    } catch {
      let why = "\(error)"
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

  private func readManifest(_ path: String, _ what: String) throws -> (manifest: ExtensionManifest, data: Data) {
    let data = try BoundedFile.contents(of: path, maxBytes: ExtensionManifest.maxBytes) { APIError("\(what) \($0)") }
    return (try ExtensionManifest(text: String(decoding: data, as: UTF8.self), allowLoopback: allowLoopback), data)
  }

  // MARK: Changes

  /// Installs the manifest file at `path`. An installed extension with the same id gets the new manifest and keeps its
  /// approval, its switch, and the settings that the new manifest still has. The approval counts only while the new
  /// manifest asks for the same permissions. A sign-in goes when the server or how to sign in to it changes. When sbd
  /// can't delete the sign-in, the old manifest stays.
  func add(path: String, save: Save) throws -> ExtensionInfo {
    let manifest = try readManifest(path, "the path \(path)").manifest
    return try install(manifest, save: save) { $0 ?? InstalledExtension() }
  }

  /// Writes the manifest and saves the entry that `edit` makes from the installed one, which is nil for a new
  /// extension. `edit` runs before anything changes, so it can refuse. It runs while `changing` is held, so
  /// it must not call a method that takes the lock.
  private func install(
    _ manifest: ExtensionManifest, save: Save, edit: (_ old: InstalledExtension?) throws -> InstalledExtension
  ) throws -> ExtensionInfo {
    try changing.withLock {
      let id = manifest.id
      let old = entries.withLock { $0[id] }
      var installed = try edit(old?.installed)
      let keys = Set(manifest.settings.filter { !$0.secret }.map(\.key))
      installed.settings = installed.settings.filter { keys.contains($0.key) }
      let signsOut = old?.auth.map { $0.server != manifest.server } ?? false
      if signsOut {
        try old?.auth?.signOut()
        dropItems(id)
      }
      do {
        try FileManager.default.createDirectory(atPath: folder(id), withIntermediateDirectories: true)
        // The entry comes last, so a crash in between leaves a folder that config.json doesn't name and nothing loads.
        try manifest.text.write(toFile: manifestFile(id), atomically: true, encoding: .utf8)
        return try update(id, installed, save)
      } catch {
        // `dropItems` retired the source, and a retired one makes no more calls for a link.
        if signsOut, let old { load(id, old.installed) }
        throw error
      }
    }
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
          if let text = value.string, !WorkItems.validId(text) {
            throw APIError("the value of \(key) needs 1 to 200 characters on one line, without a space at either end")
          }
          installed.settings[key] = value.string
        }
      }
      guard let secret else { return try update(id, installed, save) }
      if let key = secret.string {
        try ExtensionKey.save(key, id: id, origin: manifest.server.origin, security: security)
      } else {
        try ExtensionKey.delete(id: id, security: security)
      }
      dropItems(id)
      do {
        return try update(id, installed, save)
      } catch {
        // The retired source makes no more calls for a link, and only a new one reads the key again.
        load(id, entry.installed)
        throw error
      }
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
  /// before another extension can get the id.
  func remove(_ id: String, save: Save, dropLinks: () throws -> Int) throws -> Int {
    try changing.withLock {
      // A key that stays in the Keychain has no command that finds it later, so its deletion comes first.
      if let auth = try entry(id).auth {
        try auth.signOut()
      } else {
        try ExtensionKey.delete(id: id, security: security)
      }
      try save(id, nil)
      let old = entries.withLock { $0.removeValue(forKey: id) }
      try? old?.source.get().retire()
      old?.auth?.close()
      try? FileManager.default.removeItem(atPath: folder(id))
      return try dropLinks()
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

  /// Opens the sign-in page. The sign-in goes on after this returns. `signedIn` runs once sbd has saved the tokens and
  /// loaded the source again.
  func beginSignIn(_ id: String, signedIn: @escaping @Sendable () -> Void) throws -> SignInStart {
    let auth = try changing.withLock { try requireSignIn(id).auth }
    return try auth.begin(
      check: { _ = try changing.withLock { try requireSignIn(id, through: auth) } },
      finish: { [self] in
        try finishSignIn(id, auth, $0, $1)
        signedIn()
      })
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

  /// Saves the key and reads it back. It deletes the keys of other origins first.
  static func save(_ key: String, id: String, origin: String, security: String) throws {
    try delete(id: id, security: security)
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
