import Foundation
import SwitchboardCore

extension Service {
  /// Who wrote a request's message or made its choice. A request comes from a Claude Code when it names a sending
  /// session in `from`, even one that sbd no longer knows, or when it carries `insideClaude`. Every other request
  /// comes from the user.
  static func author(_ args: JSON) -> MessageAuthor {
    args["from"] != nil || args["insideClaude"]?.bool == true ? .claude : .you
  }

  /// The group requests whose `by` records who wrote what they store. A user-written description and the user's links
  /// go into the system prompt of every session in the group.
  private static let groupAuthorOps: Set<String> = [
    "group-add", "group-describe", "group-note", "group-link-add", "group-link-rm",
  ]

  /// The request with `by` set to `claude` when its client on this Mac runs below a session's pane or below sbd's
  /// tmux server, where every session runs, or when sbd can't read the client's parents. `sb` sends `by: claude` only
  /// while CLAUDECODE is set, and a session can unset it. A shell pane counts too, because Claude can type into it
  /// with `tmux send-keys`. It never changes `claude` to `you`. It runs off the state queue, because it takes a
  /// snapshot.
  func withCallerAuthor(_ request: Request, origin: RequestOrigin, caller: Caller) -> Request {
    guard origin == .mac, Self.groupAuthorOps.contains(request.op), case .client(let pid, _) = caller,
      var args = request.args.object, args["by"]?.string != Author.claude.rawValue
    else { return request }
    guard !isOutsideSessions(pid: pid) else { return request }
    args["by"] = .string(Author.claude.rawValue)
    return Request(op: request.op, args: .object(args))
  }

  /// Whether the client with `pid` runs below no session's pane or tracked run and outside sbd's tmux server. It is
  /// false when sbd can't read the client's parents up to launchd or can't read the panes. It runs off the state
  /// queue, because it takes a snapshot.
  func isOutsideSessions(pid: Int?) -> Bool {
    // A walk that stops before launchd (pid 1) read only part of the chain.
    guard let ancestry = pid.flatMap(Processes.ancestors(of:)), ancestry.contains(1), let fresh = buildSnapshot()
    else { return false }
    return queue.sync {
      install(fresh)
      let place = callerPlace(ancestry)
      return place.inside.isEmpty && !place.inServer
    }
  }

  /// Throws `refusal` unless the request's `by` names the user. A missing `by` means the user.
  func requireUser(_ args: JSON, _ refusal: String) throws {
    guard try Author(parsing: args["by"]?.string) == .you else { throw APIError(refusal) }
  }

  /// Throws unless the user sent the request, as `scriptAuthority` decides: the app, or `sb` in a terminal outside
  /// every session pane. It refuses a host, sbd's own code, and a client below a session's pane. A card whose kind
  /// `needsUser` is allowed only through it. It runs on the state queue, after `install` of a fresh snapshot.
  func requireUser(_ args: JSON, origin: RequestOrigin, caller: Caller) throws {
    guard try scriptAuthority(args, origin: origin, caller: caller) == .user else {
      throw APIError("only you can allow a script, from the app or from sb in a terminal outside Switchboard")
    }
  }

  /// Throws unless the request comes from the user or from Claude in session `id`: a request whose `by` is
  /// `claude` must name `id` in `caller`. `act` names what the request does, such as "add or remove links".
  func requireOwnSession(_ id: String, _ args: JSON, _ act: String) throws {
    guard try Author(parsing: args["by"]?.string) == .claude else { return }
    guard args["caller"]?.string != nil else {
      throw APIError("Claude can \(act) only in a session that Switchboard started, which sets SB_SESSION_ID")
    }
    guard isCaller(id, args) else { throw APIError("Claude can \(act) only on its own session") }
  }

  /// Refuses a request from a Claude Code that would act for the user. `act` names what the request does.
  static func refuseClaude(_ args: JSON, _ act: String) throws {
    guard author(args) == .claude else { return }
    throw APIError("\(act) for you, so it doesn't run inside Claude Code")
  }
}
