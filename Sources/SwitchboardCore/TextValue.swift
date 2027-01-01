import Foundation

/// What a manifest gives for one text of an item: a path, a join of paths, a template, or a list of these, whose first
/// one that gives a text counts.
struct TextValue: Equatable, Sendable {
  private enum Source: Equatable, Sendable {
    case path(JSONPath)
    /// The values that aren't empty, with every scalar of a list, and the text between them.
    case join([JSONPath], with: String)
    /// A template over settings and `item.id`.
    case template(String)

    var json: JSON {
      switch self {
      case .path(let path): .string(path.text)
      case .join(let paths, let separator):
        ["join": .array(paths.map { .string($0.text) }), "with": .string(separator)]
      case .template(let text): ["text": .string(text)]
      }
    }
  }

  /// The place's own text, and whether the manifest wrote it and the answer didn't.
  struct Found: Equatable {
    let text: String
    let isTemplate: Bool
  }

  private let sources: [Source]
  private let isList: Bool
  /// Whether a text of a list counts only when it is a plain https URL.
  private let isURL: Bool

  /// `known` holds the placeholders that a template can use.
  init(_ json: JSON, at place: String, known: Set<String>, isURL: Bool = false) throws {
    self.isURL = isURL
    isList = json.array != nil
    guard isList else {
      sources = [try Self.source(json, at: place, known: known)]
      return
    }
    sources = try ManifestReader.someEntries(json, at: place, max: 10).map {
      try Self.source($0.value, at: $0.place, known: known)
    }
  }

  private static func source(_ json: JSON, at place: String, known: Set<String>) throws -> Source {
    if json.string != nil { return .path(try ManifestReader.path(json, at: place)) }
    guard json.object != nil else { throw APIError("\(place) isn't a path, a join, or a text") }
    return try ManifestReader.read(json, at: place) { r in
      if let paths = try r.optionalList("join", max: 10) {
        let separator = r.take("with") ?? " "
        guard let text = separator.string, text.unicodeScalars.count <= 20, !ManifestReader.hidesCharacters(text) else {
          throw APIError("\(r.name("with")) isn't plain text of at most 20 characters")
        }
        return .join(try paths.map { try ManifestReader.path($0.value, at: $0.place) }, with: text)
      }
      guard let text = try r.optionalText("text", max: 2_000) else {
        throw APIError("\(place) needs join or text")
      }
      try ManifestTemplate.check(text, known: known, at: place)
      return .template(text)
    }
  }

  /// A plain path as it is, and any other form as JSON in which one value has one spelling.
  var text: String {
    if let plainPath { return plainPath.text }
    return (isList ? JSON.array(sources.map(\.json)) : sources[0].json).text
  }

  /// Whether the manifest writes a part of the text itself: a template, or a join with its separator.
  var writesText: Bool { sources.contains { if case .path = $0 { false } else { true } } }

  private var plainPath: JSONPath? {
    if !isList, case .path(let path) = sources[0] { path } else { nil }
  }

  /// The text in the answer. `values` has the values of the placeholders, and a template that lacks one gives nothing.
  /// Only a plain path gives an empty text.
  func find(in answer: JSON, _ values: [String: String]) -> Found? {
    if let plainPath { return plainPath.text(in: answer).map { Found(text: $0, isTemplate: false) } }
    return sources.lazy.compactMap { Self.find($0, in: answer, values) }
      .first { !isURL || WorkItems.plainHTTPS($0.text) }
  }

  func text(in answer: JSON, _ values: [String: String]) -> String? { find(in: answer, values)?.text }

  private static func find(_ source: Source, in answer: JSON, _ values: [String: String]) -> Found? {
    let text: String?
    var isTemplate = false
    switch source {
    case .path(let path): text = path.text(in: answer)
    case .join(let paths, let separator):
      text = paths.flatMap { $0.texts(in: answer) }.joined(separator: separator)
    case .template(let template):
      text = try? ManifestTemplate.expand(template, values)
      isTemplate = true
    }
    return text?.nilIfEmpty.map { Found(text: $0, isTemplate: isTemplate) }
  }

  /// Whether the answer holds something that `find` passed over because it isn't a text, up to the entry that counts.
  /// Two such answers can differ although `find` gives one text for both.
  func isUnreadable(in answer: JSON, _ values: [String: String]) -> Bool {
    var unread: [JSONPath] = []
    for source in sources {
      switch source {
      case .path(let path): if path.isUnreadable(in: answer) { unread.append(path) }
      case .join(let paths, _): unread += paths.filter { $0.holdsUnreadable(in: answer) }
      case .template: break
      }
      guard Self.find(source, in: answer, values) != nil else { continue }
      // A path that goes on from the one that counts stopped at the very text that counts.
      if case .path(let counted) = source { return unread.contains { !$0.goesOn(from: counted) } }
      break
    }
    return !unread.isEmpty
  }
}

extension ManifestReader {
  mutating func textValue(_ key: String, known: Set<String>) throws -> TextValue {
    try TextValue(try require(key), at: name(key), known: known)
  }

  mutating func optionalTextValue(_ key: String, known: Set<String>, isURL: Bool = false) throws -> TextValue? {
    try take(key).map { try TextValue($0, at: name(key), known: known, isURL: isURL) }
  }
}
