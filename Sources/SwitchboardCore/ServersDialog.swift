import Foundation

/// Claude Code's dialog that asks which servers of the checkout's `.mcp.json` to enable. Claude Code shows it as it
/// starts, after the folder trust dialog and before SessionStart, while the project has servers that nobody enabled
/// or rejected. The rules come from Claude Code 2.1.358.
public struct ServersDialog: Equatable, Sendable {
  /// How many servers the dialog's title counts, or nil when sbd can't read the title.
  public var count: Int?
  /// The names of the ticked servers that sbd read, in the dialog's order.
  public var servers: [String]

  public init(count: Int?, servers: [String]) {
    self.count = count
    self.servers = servers
  }

  /// Whether `servers` names every server that the dialog offers. sbd answers no other dialog, because Enable would
  /// also decide about a server that the card doesn't name.
  public var isComplete: Bool { !servers.isEmpty && servers.count == count }

  /// Whether both dialogs are complete and offer the same servers in the same order.
  func offersTheSame(as other: ServersDialog) -> Bool {
    isComplete && other.isComplete && servers.elementsEqual(other.servers, by: ClaudeScreen.sameBytes)
  }
}

extension ClaudeScreen {
  /// The item that enables the ticked servers in the dialog for several servers.
  public static let enableSelectedItem = "Enable selected"

  /// The item that enables the server in the dialog for one server.
  public static let enableOneItem = "Use this MCP server"

  /// The last menu item of each form of the dialog, and the footer below it.
  static let serversDialogEnds = ServersMenu.allCases.map { (item: $0.lastItem, footer: $0.footer) }

  /// The new MCP servers dialog at the bottom of the screen, or nil when the screen doesn't end with its footer. A
  /// pane that cuts the dialog or wraps a server's name still gives one, which isn't complete, so that the session gets
  /// a card. The dialog is complete only when all of its text is what Claude Code draws, every box is ticked, and every
  /// name is whole. The position of the highlight doesn't matter.
  public static func serversDialog(_ screen: String) -> ServersDialog? {
    let lines = screen.split(separator: "\n", omittingEmptySubsequences: false).map(trimmedEnd)
    // A narrow pane wraps the footer, so this reads more than its last row.
    let end = squeezed(lines.filter { !$0.isEmpty }.suffix(4).joined()).lowercased()
    guard let kind = ServersMenu.allCases.first(where: { end.hasSuffix(squeezed($0.footer)) }),
      squeezed(lines.joined()).contains("MCPserver")
    else { return nil }
    var parts = lines.split(whereSeparator: \.isEmpty).suffix(4).map(Array.init)
    // A short pane cuts the dialog's top, so the parts count from its end.
    while parts.count < 4 { parts.insert([], at: 0) }
    if parts[0].first.map(isRule) == true { parts[0].removeFirst() }
    let (count, named) = kind.title(parts[0])
    let (servers, whole) = kind.menu(parts[2], named: named)
    let dialog = ServersDialog(count: count, servers: servers)
    let exact =
      whole && squeezed(parts[1].joined()) == squeezed(serversRisk)
      && squeezed(parts[3].joined()) == squeezed(kind.footer)
    return dialog.isComplete && !exact ? ServersDialog(count: count, servers: []) : dialog
  }

  private static let serversRisk =
    "MCP servers may execute code or access system resources. All tool calls require approval. Learn more in the MCP documentation."

  private static func trimmedEnd(_ line: Substring) -> String {
    String(line[..<(line.lastIndex { !$0.isWhitespace }.map(line.index(after:)) ?? line.startIndex)])
  }

  /// The two forms of the dialog.
  private enum ServersMenu: CaseIterable {
    case several, one

    var footer: String {
      switch self {
      case .several: "space to select · esc to reject all"
      case .one: "enter to confirm · esc to reject"
      }
    }

    var lastItem: String {
      switch self {
      case .several: enableSelectedItem
      case .one: "Continue without using this MCP server"
      }
    }

    /// The count in the title's rows, and the server that the title of the dialog for one server names. A name that
    /// Claude Code wrapped is nil, because its rows don't show whether a space ended a row.
    func title(_ rows: [String]) -> (count: Int?, server: String?) {
      switch self {
      case .several:
        let title = ClaudeScreen.squeezed(rows.joined())
        let ending = "newMCPserversfoundinthisprojectSelectanyyouwishtoenable."
        return (title.hasSuffix(ending) ? Int(title.dropLast(ending.count)) : nil, nil)
      case .one:
        let label = "  New MCP server found in this project:"
        guard let first = rows.first, first.hasPrefix(label) else { return (nil, nil) }
        let rest = String(first.dropFirst(label.count))
        let names = (rest.isEmpty ? [] : [rest]) + rows.dropFirst()
        // The name follows one space on the title's row, or the indent of two spaces on a row of its own.
        let indent = rest.isEmpty ? "  " : " "
        guard names.count == 1, names[0].hasPrefix(indent) else { return (1, nil) }
        return (1, ClaudeScreen.serverName(names[0].dropFirst(indent.count)))
      }
    }

    /// The servers that the menu's rows name, and whether the rows are a whole menu with one highlight.
    func menu(_ rows: [String], named: String?) -> (servers: [String], whole: Bool) {
      let highlights = rows.count { $0.hasPrefix("  ❯ ") }
      switch self {
      case .several:
        var servers: [String] = []
        var whole =
          highlights == 1
          && rows.last.map { ["       ", "  ❯    "].map { $0 + enableSelectedItem }.contains($0) } == true
        for row in rows.dropLast(whole ? 1 : 0) {
          if let box = row.range(of: "^  [❯↑↓ ] \\[✔\\] ", options: .regularExpression),
            let name = ClaudeScreen.serverName(row[box.upperBound...])
          {
            servers.append(name)
          } else {
            // The row can continue the name of the row above it.
            if row.hasPrefix("     "), !servers.isEmpty { servers.removeLast() }
            whole = false
          }
        }
        return (servers, whole)
      case .one:
        let text = ClaudeScreen.squeezed(rows.map { $0.hasPrefix("  ❯ ") ? String($0.dropFirst(4)) : $0 }.joined())
        let items = [
          enableOneItem, "Use this and all future MCP servers in this project",
          ServersMenu.one.lastItem,
        ]
        return (named.map { [$0] } ?? [], highlights == 1 && text == ClaudeScreen.squeezed(items.joined()))
      }
    }
  }

  /// The server's name, or nil when Claude Code cut it with "…" or it holds a character that doesn't show.
  private static func serverName(_ text: Substring) -> String? {
    let hidden = AlwaysAllow.misleading.union([.privateUse, .surrogate, .unassigned])
    guard let first = text.first, !first.isWhitespace, !text.contains("…"),
      !text.unicodeScalars.contains(where: { hidden.contains($0.properties.generalCategory) })
    else { return nil }
    return String(text)
  }
}

extension Card {
  /// The card for the new MCP servers dialog, from a `servers_dialog` event. Its input holds the servers, the count,
  /// the prompt that the launch carried, and the id of the prompt's `sent` event.
  init(serversDialog event: Event) {
    self.init(decision: event, kind: .projectServers, tool: "mcp servers", summary: "")
    input = .object((event.data.object ?? [:]).filter { $0.key != "launch" && $0.value != .null })
    summary = serversDialog?.title() ?? ""
  }

  /// The dialog that a `.projectServers` card answers.
  public var serversDialog: ServersDialog? {
    guard kind == .projectServers else { return nil }
    return ServersDialog(
      count: input["count"]?.int, servers: input["servers"]?.array?.compactMap(\.string) ?? [])
  }
}

extension ServersDialog {
  /// The count, such as "2 new MCP servers", or "new MCP servers" when sbd can't read it.
  public var counted: String {
    count.map { $0 == 1 ? "1 new MCP server" : "\($0) new MCP servers" } ?? "new MCP servers"
  }

  /// The count and the names, such as "2 new MCP servers: alpha and beta". `format` writes a name.
  public func title(name format: (String) -> String = { $0 }) -> String {
    guard !servers.isEmpty else { return counted }
    return "\(counted)\(isComplete ? ": " : ", including ")\(englishList(servers.map(format)))"
  }

  /// The labels of the card's answers.
  public var enableLabel: String { count == 1 ? "Enable" : "Enable selected" }
  public var rejectLabel: String { count == 1 ? "Reject" : "Reject all" }

  /// What the answers do, or why only the terminal can answer.
  public var note: String {
    guard isComplete else {
      return "Switchboard can't read every server from the dialog. Answer it in the terminal."
    }
    let some = count == 1 ? "" : " To enable only some of them, answer in the terminal."
    return "\(enableLabel) lets Claude Code run the \(count == 1 ? "server" : "servers") as .mcp.json configures "
      + "\(count == 1 ? "it" : "them"). \(rejectLabel) starts Claude Code without \(count == 1 ? "it" : "them").\(some)"
  }
}

/// What `servers_dialog` and `servers_closed` recorded for a launch.
public struct ServersLaunch: Codable, Equatable, Sendable {
  /// The launch whose new MCP servers dialog opened a card. sbd opens no second card for it, unless `servers_closed`
  /// with `left` cleared the record and the dialog shows again.
  public var launch: Int64?
  /// Whether claude exited at that dialog.
  public var exited = false
}

extension SessionFacts {
  /// The open card for Claude Code's new MCP servers dialog.
  public var serversCard: Card? { cards.first { $0.kind == .projectServers } }

  /// The launch whose new MCP servers dialog opened a card.
  public var serversLaunch: Int64? { serversRecord?.value.launch }

  /// Whether claude exited at the new MCP servers dialog since its last launch.
  public var exitedAtServers: Bool { serversRecord?.value.exited == true }
}
