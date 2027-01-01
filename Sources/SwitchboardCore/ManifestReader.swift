import Foundation

/// One object of a manifest or a marketplace, whose keys `finish()` requires to have been read. Every error names the
/// place, such as `list.views[1].args`.
struct ManifestReader {
  let place: String
  private var object: [String: JSON]

  init(_ json: JSON, at place: String) throws {
    guard let object = json.object else { throw APIError("\(place.isEmpty ? "it" : place) isn't an object") }
    self.place = place
    self.object = object
  }

  /// Reads the whole text of a file of schema 1. `what` names the file in an error.
  init(file text: String, _ what: String, maxBytes: Int) throws {
    guard text.utf8.count <= maxBytes else { throw APIError("\(what) is over \(maxBytes / 1024) KB") }
    guard let json = JSON.parse(text) else { throw APIError("\(what) isn't JSON") }
    guard json.object != nil else { throw APIError("\(what) isn't an object") }
    try self.init(json, at: "")
    // A later schema can have other keys, so this check comes before every other one.
    guard try require("schema").int == 1 else { throw APIError("schema isn't 1. It needs a newer Switchboard") }
  }

  func name(_ key: String) -> String { place.isEmpty ? key : "\(place).\(key)" }

  /// The key's value, or nil when the manifest leaves it out. A null counts as a value, and no key takes one.
  mutating func take(_ key: String) -> JSON? { object.removeValue(forKey: key) }

  mutating func require(_ key: String) throws -> JSON {
    guard let value = take(key) else { throw APIError("\(name(key)) is missing") }
    return value
  }

  /// Text of 1 to `max` characters, with none that is a control character or invisible.
  mutating func text(_ key: String, max: Int = 200) throws -> String {
    try Self.text(try require(key), at: name(key), max: max)
  }

  mutating func extensionId() throws -> String {
    let id = try text("id")
    if let problem = ExtensionManifest.idProblem(id) { throw APIError("\(name("id")): \(problem)") }
    return id
  }

  mutating func optionalText(_ key: String, max: Int = 200) throws -> String? {
    try take(key).map { try Self.text($0, at: name(key), max: max) }
  }

  static func text(_ value: JSON, at place: String, max: Int) throws -> String {
    guard let text = value.string else { throw APIError("\(place) isn't text") }
    guard (1...max).contains(text.unicodeScalars.count), !hidesCharacters(text) else {
      throw APIError("\(place) needs 1 to \(max) characters of plain text on one line")
    }
    return text
  }

  /// Whether the text holds a character that a person who approves the manifest can't see. `misleads` knows no
  /// variation selector and no filler letter, because Unicode counts them as marks and letters.
  static func hidesCharacters(_ text: String) -> Bool {
    AlwaysAllow.misleads(text) || text.unicodeScalars.contains { $0.properties.isDefaultIgnorableCodePoint }
  }

  mutating func bool(_ key: String, default value: Bool) throws -> Bool {
    guard let given = take(key) else { return value }
    guard let bool = given.bool else { throw APIError("\(name(key)) isn't true or false") }
    return bool
  }

  mutating func int(_ key: String, in range: ClosedRange<Int>, default value: Int? = nil) throws -> Int {
    guard let given = try optionalInt(key, in: range) ?? value else { throw APIError("\(name(key)) is missing") }
    return given
  }

  mutating func optionalInt(_ key: String, in range: ClosedRange<Int>) throws -> Int? {
    guard let given = take(key) else { return nil }
    guard let int = given.int, range.contains(int) else {
      throw APIError("\(name(key)) isn't a whole number from \(range.lowerBound) to \(range.upperBound)")
    }
    return int
  }

  mutating func path(_ key: String) throws -> JSONPath { try Self.path(try require(key), at: name(key)) }

  mutating func optionalPath(_ key: String) throws -> JSONPath? {
    try take(key).map { try Self.path($0, at: name(key)) }
  }

  static func path(_ value: JSON, at place: String) throws -> JSONPath {
    guard let text = value.string else { throw APIError("\(place) isn't a path") }
    do {
      return try JSONPath(text)
    } catch {
      throw APIError("\(place): \(error)")
    }
  }

  /// The key's list of at most `max` values, each with its place. A key left out gives an empty list.
  mutating func list(_ key: String, max: Int) throws -> [(value: JSON, place: String)] {
    try take(key).map { try Self.entries($0, at: name(key), max: max) } ?? []
  }

  /// The list's values, each with its place.
  private static func entries(_ list: JSON, at place: String, max: Int) throws -> [(value: JSON, place: String)] {
    guard let values = list.array else { throw APIError("\(place) isn't a list") }
    guard values.count <= max else { throw APIError("\(place) holds more than \(max) entries") }
    return values.enumerated().map { ($0.element, "\(place)[\($0.offset)]") }
  }

  /// `entries` of a list that can't be empty.
  static func someEntries(_ list: JSON, at place: String, max: Int) throws -> [(value: JSON, place: String)] {
    let entries = try entries(list, at: place, max: max)
    guard !entries.isEmpty else { throw APIError("\(place) needs at least one entry") }
    return entries
  }

  /// The key's list of 1 to `max` values, each with its place, or nil when the manifest leaves the key out.
  mutating func optionalList(_ key: String, max: Int) throws -> [(value: JSON, place: String)]? {
    try take(key).map { try Self.someEntries($0, at: name(key), max: max) }
  }

  /// The key's object read by `body`, which must read every key of it. nil when the manifest leaves the key out.
  mutating func object<T>(_ key: String, _ body: (inout ManifestReader) throws -> T) throws -> T? {
    try take(key).map { try Self.read($0, at: name(key), body) }
  }

  static func read<T>(_ json: JSON, at place: String, _ body: (inout ManifestReader) throws -> T) throws -> T {
    var reader = try ManifestReader(json, at: place)
    let result = try body(&reader)
    try reader.finish()
    return result
  }

  func finish() throws {
    guard let key = object.keys.sorted().first else { return }
    throw APIError("unknown key \(name(key))")
  }
}
