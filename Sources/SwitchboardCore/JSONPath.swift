import Foundation

/// A place in a JSON value: `$`, then `.name` and `[index]` steps. It has no filters, wildcards, or expressions.
public struct JSONPath: Equatable, Sendable {
  private enum Step: Equatable, Sendable {
    case name(String)
    case index(Int)
  }

  private let steps: [Step]

  public init(_ text: String) throws {
    let bad = APIError("\(text) is not a path. A path is $, then .name or [index] steps, such as $.items[0].id")
    guard text.first == "$" else { throw bad }
    var steps: [Step] = []
    var rest = text.dropFirst()
    while !rest.isEmpty {
      if let match = rest.prefixMatch(of: #/\.([A-Za-z0-9_][A-Za-z0-9_-]*)/#) {
        steps.append(.name(String(match.1)))
        rest = rest[match.range.upperBound...]
      } else if let match = rest.prefixMatch(of: #/\[([0-9]{1,6})\]/#), let index = Int(match.1) {
        steps.append(.index(index))
        rest = rest[match.range.upperBound...]
      } else {
        throw bad
      }
    }
    self.steps = steps
  }

  /// The path as a manifest writes it, without the leading zeros of an index.
  public var text: String {
    steps.reduce(into: "$") { text, step in
      switch step {
      case .name(let name): text += ".\(name)"
      case .index(let index): text += "[\(index)]"
      }
    }
  }

  /// The value at the path, or nil when a step finds nothing.
  public func value(in json: JSON) -> JSON? {
    if case .value(let value) = find(in: json) { value } else { nil }
  }

  private enum Found {
    case value(JSON)
    case nothing
    /// A step met a value that can't have it, such as a name in a text.
    case wrongType
  }

  private func find(in json: JSON) -> Found {
    var value = json
    for step in steps {
      let next: JSON?
      switch (step, value) {
      case (_, .null): return .nothing
      case (.name(let name), .object(let object)): next = object[name]
      case (.index(let i), .array(let array)): next = array.indices.contains(i) ? array[i] : nil
      default: return .wrongType
      }
      guard let next else { return .nothing }
      value = next
    }
    return .value(value)
  }

  /// The scalar at the path as text, or nil for null, an array, an object, or nothing. A whole number has no decimal
  /// point. A whole number at or above `JSON.idLimit` gives nil, because a `Double` can hold another number than the
  /// one that was written, and an id would then name another item.
  public func text(in json: JSON) -> String? {
    switch value(in: json) {
    case .string(let s): s
    case .bool(let b): b ? "true" : "false"
    case .number(let n):
      if n.magnitude >= Double(JSON.idLimit) { nil } else { Int(exactly: n).map(String.init) ?? "\(n)" }
    case .null, .array, .object, nil: nil
    }
  }

  /// Whether the answer holds something at the path or on the way to it that `text(in:)` can't give. A key that is
  /// missing or null holds nothing.
  func isUnreadable(in json: JSON) -> Bool {
    switch find(in: json) {
    case .value(let value): value != .null && text(in: json) == nil
    case .nothing: false
    case .wrongType: true
    }
  }
}
