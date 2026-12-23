import Foundation

/// Text of a manifest with placeholders such as `{item.id}`. Anything between braces without a space or a brace is a
/// placeholder, so a misspelled one is an error at install and not text in a call.
enum ManifestTemplate {
  private static var placeholder: Regex<(Substring, Substring)> { #/\{([^{}\s]+)\}/# }

  /// Throws when a placeholder isn't one of `known`, and when the text holds a character that a person who approves
  /// the manifest can't see.
  static func check(_ text: String, known: Set<String>, at place: String) throws {
    if ManifestReader.hidesCharacters(text.filter { $0 != "\n" && $0 != "\t" }) {
      throw APIError("\(place) holds a control character or an invisible one")
    }
    if let name = text.matches(of: placeholder).map({ String($0.1) }).first(where: { !known.contains($0) }) {
      throw APIError("\(place) has the placeholder {\(name)}, which has no value there")
    }
  }

  /// Checks every string and every name in a tool's arguments, inside arrays and objects too.
  static func check(_ args: JSON, known: Set<String>, at place: String) throws {
    switch args {
    case .string(let text): try check(text, known: known, at: place)
    case .array(let values): for value in values { try check(value, known: known, at: place) }
    case .object(let object):
      for (key, value) in object.sorted(by: { $0.key < $1.key }) {
        guard !ManifestReader.hidesCharacters(key) else {
          throw APIError("\(place) has an argument whose name holds a control character or an invisible one")
        }
        try check(value, known: known, at: "\(place).\(key)")
      }
    case .null, .bool, .number: break
    }
  }

  /// The names of the placeholders in the text.
  static func placeholders(in text: String) -> Set<String> {
    Set(text.matches(of: placeholder).map { String($0.1) })
  }

  /// The names of the placeholders in a tool's arguments, inside arrays and objects too.
  static func placeholders(in args: JSON) -> Set<String> {
    switch args {
    case .string(let text): placeholders(in: text)
    case .array(let list): list.reduce(into: []) { $0.formUnion(placeholders(in: $1)) }
    case .object(let object): object.values.reduce(into: []) { $0.formUnion(placeholders(in: $1)) }
    case .null, .bool, .number: []
    }
  }

  /// The text with each placeholder replaced by its value. One pass reads the template, so a value that holds a
  /// placeholder's text stays as written. It throws when a placeholder has no value.
  static func expand(_ text: String, _ values: [String: String]) throws -> String {
    try text.replacing(placeholder) { match in
      guard let value = values[String(match.1)] else {
        throw APIError("the manifest needs {\(match.1)}, and this item has none")
      }
      return value
    }
  }

  /// The arguments with every string in them expanded, inside arrays and objects too.
  static func expand(_ args: JSON, _ values: [String: String]) throws -> JSON {
    switch args {
    case .string(let text): .string(try expand(text, values))
    case .array(let list): .array(try list.map { try expand($0, values) })
    case .object(let object): .object(try object.mapValues { try expand($0, values) })
    case .null, .bool, .number: args
    }
  }
}
