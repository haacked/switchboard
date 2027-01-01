import Foundation

/// An extension: a JSON file that maps the tools of one MCP server to a source of work items. sbd calls only the tools
/// that it names, and only on its server.
public struct ExtensionManifest: Equatable, Sendable {
  public static let maxBytes = 64 * 1024
  /// The ids that Switchboard's own views use or will use.
  static let reservedIds: Set<String> = ["issues", "selfdriving"]

  public struct Server: Equatable, Sendable {
    public struct APIKey: Equatable, Sendable {
      public let header: String
      /// What goes before the key in the header's value, such as `Bearer ` with its space.
      public let prefix: String
      /// The key of the manifest's one secret setting.
      public let setting: String
    }

    /// A sign-in in the browser. Both values are nil when the manifest names no client.
    public struct SignIn: Codable, Equatable, Sendable {
      public let clientId: String?
      /// The port of the redirect URI, for a server that matches it exactly.
      public let callbackPort: Int?
    }

    public let url: URL
    /// nil unless the auth is `apiKey`.
    public let apiKey: APIKey?
    /// nil unless the auth is `oauth`.
    public let oauth: SignIn?

    /// The URL's scheme, host, and port, in characters that a Keychain account can hold.
    public var origin: String {
      let scheme = url.scheme ?? ""
      return "\(scheme):\(url.host ?? ""):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }
  }

  /// What sbd adds to its MCP requests. It isn't part of `Server`, because another `Server` ends the browser sign-in.
  public struct Requests: Equatable, Sendable {
    /// The tool that runs every tool that the manifest names, for a server that lists only this one.
    public struct Command: Codable, Equatable, Sendable {
      public let tool: String
      /// The one argument of `tool`.
      public let argument: String
      public let prefix: String?

      /// The arguments of the call of `tool` that runs `inner`. The command is one line.
      public func arguments(running inner: String, _ args: JSON) -> JSON {
        var json = args.text
        // JSON leaves these line breaks as they are. They stand only inside strings, where the escape means the same.
        for (character, escape) in [("\u{85}", "\\u0085"), ("\u{2028}", "\\u2028"), ("\u{2029}", "\\u2029")] {
          json = json.replacingOccurrences(of: character, with: escape, options: .literal)
        }
        return [argument: .string([prefix, inner, json].compactMap { $0 }.joined(separator: " "))]
      }
    }

    /// nil when the manifest names none. sbd then gives its own.
    public let clientName: String?
    /// The headers of every request, each with a template over settings.
    public let headers: [String: String]
    /// The headers that only the requests of a read have besides `headers`.
    public let readHeaders: [String: String]
    public let command: Command?
  }

  public struct Setting: Equatable, Sendable {
    public let key: String
    public let label: String
    public let secret: Bool
    public let optional: Bool
    /// What counts as the value while the user set none. nil for a secret.
    public let defaultValue: String?

    /// Whether the text can be the value of a setting that isn't secret. A list of ids makes a long one.
    public static func takes(_ value: String) -> Bool { WorkItems.isPlainLine(value, max: 2_000) }

    public static let valueRule = "1 to 2,000 characters on one line, without a space at either end"
  }

  public struct Paging: Equatable, Sendable {
    public let offset: String
    public let limit: String
    public let pageSize: Int
  }

  public struct View: Equatable, Sendable {
    public let id: String
    public let title: String
    /// The list's args with the view's own args over them.
    public let args: [String: JSON]
    /// The optional settings that the view reads.
    public let needs: [String]
  }

  public struct List: Equatable, Sendable {
    /// The places of the rows, and how the manifest writes them. The first place that holds a list counts.
    struct Rows: Equatable, Sendable {
      let paths: [JSONPath]
      let text: String
    }

    public let tool: String
    let rows: Rows
    public let total: JSONPath?
    public let paging: Paging?
    public let pollSeconds: Int
    /// The first view is the default.
    public let views: [View]
  }

  struct Item: Equatable, Sendable {
    struct Badge: Equatable, Sendable {
      let value: TextValue
      let tones: [String: WorkItem.Badge.Tone]
    }
    struct Rank: Equatable, Sendable {
      let value: TextValue
      let order: [String]
    }
    struct Section: Equatable, Sendable {
      let value: TextValue
      let titles: [String: String]
    }

    let id: JSONPath
    /// Whether an id is 1 to 64 hex digits and hyphens.
    let hasHexId: Bool
    let idIgnoresCase: Bool
    let title: TextValue
    /// Whether sbd names a session after the title without its conventional-commit prefix.
    let plainTitle: Bool
    let url: TextValue?
    let repo: TextValue?
    let status: TextValue?
    let createdAt: TextValue?
    let updatedAt: TextValue?
    let newestFirst: Bool
    let caption: [TextValue]
    let badges: [Badge]
    let rank: Rank?
    let section: Section?
  }

  /// The text that a place in the detail tool's answer has to hold.
  struct Condition: Equatable, Sendable {
    let path: JSONPath
    let equals: String

    func holds(in answer: JSON) -> Bool { path.text(in: answer) == equals }
  }

  public struct Detail: Equatable, Sendable {
    struct Field: Equatable, Sendable {
      let label: String
      let value: TextValue
    }

    public let tool: String
    public let args: JSON
    let body: TextValue?
    let fields: [Field]
    let holder: Holder?
  }

  public struct Action: Equatable, Sendable {
    /// The places in the action's answer of what it started, and of why that doesn't work.
    struct Result: Equatable, Sendable {
      let url: JSONPath
      let problem: JSONPath?
    }

    public let id: String
    public let title: String
    public let confirm: String?
    public let tool: String
    public let args: JSON
    /// What the item needs before the action runs.
    let when: Condition?
    let result: Result?

    public var hasCondition: Bool { when != nil }
    public var hasResult: Bool { result != nil }
  }

  /// What the manifest says about a session that starts from an item.
  struct Start: Equatable, Sendable {
    var branch: String?
    var prompt: String?
    /// What the item needs before a session starts on it. A takeover doesn't need it.
    var when: Condition?
    /// What every first message says, whatever preset it has.
    var note: String?
  }

  public let id: String
  public let name: String
  public let version: String
  public let description: String
  /// The name of an SF Symbol. The app draws its own for a name that it doesn't have.
  public let icon: String
  public let server: Server
  public let requests: Requests
  public let settings: [Setting]
  public let list: List
  let item: Item
  public let detail: Detail?
  let start: Start
  public let actions: [Action]
  /// Whether a session that starts from an item gets the server too.
  public let sessionMcp: Bool
  /// Whether a session on a remote host can read the items.
  public let hostsMayRead: Bool
  /// nil for an extension whose server hears nothing about sessions.
  public let link: Link?
  /// The file as written.
  public let text: String

  /// Why `id` can't name an extension, or nil. The id names the extension's folder, its Keychain item, and the branches
  /// of its sessions. It starts with a letter, because `Issues.branchNumber` reads a number at the start of a
  /// branch's last part as an issue.
  public static func idProblem(_ id: String) -> String? {
    if reservedIds.contains(id) { return "\(id) is the id of a built-in view" }
    let label = "[a-z0-9]([a-z0-9-]*[a-z0-9])?"
    // `\z` and not `$`, which also matches before a last line break.
    guard id.utf8.count <= 64,
      id.range(of: "\\A(?=[a-z])\(label)(\\.\(label))+\\z", options: .regularExpression) != nil
    else {
      return
        "\(id) isn't an extension's id, which has at most 64 lowercase letters, digits, dots, and hyphens, starts with a letter, and has at least one dot, such as acme.tickets"
    }
    return nil
  }

  /// The error on one line, without the characters that a person can't see. An error about a manifest or a marketplace
  /// holds parts of the file as the file spells them.
  public static func plainError(_ error: any Error) -> String {
    var plain = WorkItems.cleanedError("\(error)")
    plain.unicodeScalars.removeAll { ManifestReader.hidesCharacters(String($0)) }
    return plain
  }
}

// MARK: - Settings and templates

extension ExtensionManifest {
  /// The settings' values: the user's own, and the default of each setting that the user gave none.
  public func filled(_ own: [String: String]) -> [String: String] {
    settings.reduce(into: own) { values, setting in
      if values[setting.key] == nil { values[setting.key] = setting.defaultValue }
    }
  }

  /// The values of the placeholders for a call about the item. `item` is what `named(_:)` gives. It is nil for an item
  /// that sbd has no row of, and only its id then has a value.
  public static func values(id: String, item: WorkItem?, settings: [String: String]) -> [String: String] {
    var values = self.values(settings: settings)
    values["item.id"] = id
    values["item.shortId"] = shortId(id)
    values["item.slug"] = item.map(WorkItems.titleSlug)
    values["item.url"] = item?.url
    values["item.repo"] = item?.repo
    return values
  }

  /// The last 12 ASCII letters and digits of the id, in lowercase.
  public static func shortId(_ id: String) -> String {
    String(id.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.suffix(12)).lowercased()
  }

  public static func values(settings: [String: String]) -> [String: String] {
    Dictionary(uniqueKeysWithValues: settings.map { ("setting.\($0.key)", $0.value) })
  }

  /// A tool's arguments with their placeholders filled in. It throws when one has no value.
  public static func arguments(_ args: JSON, _ values: [String: String]) throws -> JSON {
    try ManifestTemplate.expand(args, values)
  }

  /// The headers of a request, filled in. It leaves out a header that names an optional setting without a value. It
  /// throws when a required setting has none, and when a value would hold a character that a header can't.
  ///
  /// `values` can be a link's own, from before an update gave an optional setting its default. The start then sent no
  /// such header, so the later calls leave it out too.
  public func headers(isRead: Bool, _ values: [String: String]) throws -> [String: String] {
    try filled(requests.headers.merging(isRead ? requests.readHeaders : [:], uniquingKeysWith: { $1 }), values)
  }

  /// `server.headers` and `server.readHeaders`, each filled in as `headers(isRead:_:)` does, for the record of a start.
  public func startHeaders(_ values: [String: String]) throws -> (all: [String: String], reads: [String: String]) {
    (try filled(requests.headers, values), try filled(requests.readHeaders, values))
  }

  private func filled(_ templates: [String: String], _ values: [String: String]) throws -> [String: String] {
    let required = Set(settings.filter { !$0.optional }.map { "setting.\($0.key)" })
    var filled: [String: String] = [:]
    for (name, template) in templates.sorted(by: { $0.key < $1.key }) {
      let missing = ManifestTemplate.placeholders(in: template).filter { values[$0] == nil }
      if let setting = missing.intersection(required).min() {
        throw APIError("the header \(name) needs {\(setting)}, which has no value")
      }
      guard missing.isEmpty else { continue }
      let value = try ManifestTemplate.expand(template, values)
      guard Self.isPrintableASCII(value) else {
        throw APIError(
          "the header \(name) can hold only printable ASCII, and a setting in \(template) has another character")
      }
      filled[name] = value
    }
    return filled
  }

  /// The branch of a session on the item, or nil when the manifest has no template or the template gives no letters or
  /// digits. A branch whose last part would start with a digit gets the source's id in front, because
  /// `Issues.branchNumber` reads such a number as an issue.
  public func branch(for item: WorkItem, prefix: String) -> String? {
    let values = Self.values(id: item.id, item: named(item), settings: [:]).merging(["item.url": "", "item.repo": ""]) {
      a, _ in a
    }
    guard let branch = start.branch, let text = try? ManifestTemplate.expand(branch, values) else { return nil }
    let slug = Followup.slug(text, max: 80)
    guard let first = slug.first else { return nil }
    return prefix + (first.isNumber ? "\(id)-\(slug)" : slug)
  }

  /// The name of a session on the item. `branch` is its branch without the prefix, which names the session when
  /// `item.plainTitle` is set and the title has no ASCII letters or digits.
  public func sessionName(for item: WorkItem, branch: String) -> String {
    let named = named(item)
    return self.item.plainTitle && WorkItems.titleSlug(named).isEmpty ? branch : WorkItems.sessionName(for: named)
  }

  public var startHasCondition: Bool { start.when != nil }

  /// What every first message says, or nil when the manifest has no note.
  public var note: String? { start.note }

  /// The manifest's own prompt as a preset, or nil when it has none.
  public var preset: IssuePreset? { start.prompt.map { IssuePreset(name: id, prompt: $0) } }
}
