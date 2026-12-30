/// A tmux format, as FORMATS in `man tmux` describes it. It holds only the operators that sbd uses, and any other part
/// throws.
struct SimFormat {
  struct Unknown: Error { var what: String }

  private indirect enum Part {
    case text(String)
    case variable(String)
    case any([[Part]])
    case all([[Part]])
    case equal([Part], [Part])
    case choice([Part], [Part], [Part])
  }

  private let parts: [Part]

  init(_ text: String) throws { parts = try Self.parse(text[...]) }

  /// `value` returns nil for a variable that it doesn't know, also in a branch that tmux would leave out.
  func expand(_ value: (String) -> String?) throws -> String { try Self.expand(parts, value) }

  private static func expand(_ parts: [Part], _ value: (String) -> String?) throws -> String {
    try parts.map { part in
      switch part {
      case .text(let text): return text
      case .variable(let name):
        guard let known = value(name) else { throw Unknown(what: name) }
        return known
      case .any(let arguments): return try arguments.map { try isTrue($0, value) }.contains(true) ? "1" : "0"
      case .all(let arguments): return try arguments.map { try isTrue($0, value) }.contains(false) ? "0" : "1"
      case .equal(let a, let b): return try expand(a, value) == expand(b, value) ? "1" : "0"
      case .choice(let condition, let yes, let no):
        let (first, second) = (try expand(yes, value), try expand(no, value))
        return try isTrue(condition, value) ? first : second
      }
    }.joined()
  }

  private static func isTrue(_ parts: [Part], _ value: (String) -> String?) throws -> Bool {
    try !["", "0"].contains(expand(parts, value))
  }

  private static func parse(_ text: Substring) throws -> [Part] {
    var parts: [Part] = []
    var literal = ""
    var rest = text
    while let c = rest.popFirst() {
      // `display-message` also expands the `%` of strftime.
      if c == "%" { throw Unknown(what: String(text)) }
      guard c == "#" else {
        literal.append(c)
        continue
      }
      guard let next = rest.popFirst(), "{#,}".contains(next) else { throw Unknown(what: String(text)) }
      guard next == "{" else {
        literal.append(next)
        continue
      }
      let end = try firstIndex(of: "}", in: rest)
      guard let end else { throw Unknown(what: String(text)) }
      parts += [.text(literal), try replacement(rest[..<end])]
      literal = ""
      rest = rest[rest.index(after: end)...]
    }
    return parts + [.text(literal)]
  }

  /// The part for the text between `#{` and `}`.
  private static func replacement(_ text: Substring) throws -> Part {
    if text.first == "?" {
      let arguments = try split(text.dropFirst())
      guard arguments.count == 3 else { throw Unknown(what: String(text)) }
      // tmux takes a condition without a replacement for the name of a variable.
      let condition = arguments[0].contains("#") ? try parse(arguments[0]) : [try variable(arguments[0])]
      return .choice(condition, try parse(arguments[1]), try parse(arguments[2]))
    }
    for name in ["||", "&&", "=="] where text.hasPrefix("\(name):") {
      let arguments = try split(text.dropFirst(3)).map(parse)
      guard arguments.count == 2 else { throw Unknown(what: String(text)) }
      return name == "||" ? .any(arguments) : name == "&&" ? .all(arguments) : .equal(arguments[0], arguments[1])
    }
    return try variable(text)
  }

  private static func variable(_ name: Substring) throws -> Part {
    guard name.wholeMatch(of: #/@?[a-z][a-z_-]*/#) != nil else { throw Unknown(what: String(name)) }
    return .variable(String(name))
  }

  private static func split(_ text: Substring) throws -> [Substring] {
    var arguments: [Substring] = []
    var rest = text
    while let comma = try firstIndex(of: ",", in: rest) {
      arguments.append(rest[..<comma])
      rest = rest[rest.index(after: comma)...]
    }
    return arguments + [rest]
  }

  /// The first such character that no replacement holds and no `#` escapes.
  private static func firstIndex(of end: Character, in text: Substring) throws -> Substring.Index? {
    var depth = 0
    var i = text.startIndex
    while i < text.endIndex {
      if depth == 0, text[i] == end { return i }
      if text[i] == "#" {
        i = text.index(after: i)
        guard i < text.endIndex else { throw Unknown(what: String(text)) }
        if text[i] == "{" { depth += 1 }
      } else if text[i] == "}" {
        depth -= 1
      }
      i = text.index(after: i)
    }
    return nil
  }
}
