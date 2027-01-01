import Foundation
import SwitchboardCore

/// Who sbd found sent a request. Only `app`, `sbd`, and `web` act for the user. A request's own fields never add to
/// what its sender may do. They can take away from an `app` or `sbd` request, and `attributed` drops them from a
/// `web` request.
enum Sender: Equatable {
  /// sbd's own code, or a test that calls `handle` directly.
  case sbd
  /// The Switchboard app beside sbd.
  case app
  /// The phone page, for the enrolled device that the associated value names. It may send only a `choose`, and the
  /// `send` or `answer` that the `choose` makes.
  case web(String)
  /// A client on this Mac that runs below the panes or the tracked runs of exactly this session, or a `cli` run for
  /// a host whose shim `HostPlacement` placed in this session.
  case session(String)
  /// Any other client: a terminal, a process that left its session's process tree, a program in sbd's tmux server
  /// outside every pane, or a client whose parents sbd can't read up to launchd. On a host's socket, it is a client
  /// that is not a `cli` run of sbd, or a run whose shim `HostPlacement` didn't place. A session's process can reach
  /// each of these places, so sbd can't tell it from the user's terminal.
  case unverified
}

extension Service {
  /// Ops that read no sender field. The app and the sessions send most of them often. `group-show` and `item` are
  /// here so that a host's request for them doesn't read the host. `sender` gives a client's request of one of them
  /// `.unverified` without reading the client's processes.
  static let unplacedOps: Set<String> = [
    "hook", "ping", "ls", "get", "events", "screen", "terminals", "chat-log", "triage", "item-context", "reply",
    "hosts",
    "snapshots", "activity", "usage", "poll-health", "live", "group-ls", "group-show", "accounts", "repos",
    "followup-ls", "group-suggest", "plan-proposals", "issues", "selfdriving", "items", "items-sources", "item",
    "removal-notices", "removed-ls", "extensions", "slash-commands",
  ]

  static let unreadPlaceRefusal =
    "sbd couldn't read the app's parent processes or tmux's panes, so it can't confirm that the app sent this, and it did nothing. Try again"

  /// The ops that the request made by a phone page's `choose` may have.
  static let webChosenOps: Set<String> = ["send", "answer"]

  /// The ops whose `from` names the session that sends the request.
  static let senderFromOps: Set<String> = [
    "send", "send-group", "chat", "manager", "operator", "operator-chat", "pause", "resume",
  ]

  /// Who sent the request. A client on this Mac is `.app` only when sbd read its pid and audit token at connect, the
  /// token still names a live process whose executable resolves to the same file as `appCode.appPath`, and its parents
  /// reach launchd outside every session pane, tracked run, and sbd's tmux server. On macOS, a client that connects and
  /// then execs the app fails, because the token from its connect names the program that connected. On Linux it passes.
  /// A client below exactly one session is that session while its token names a live process. A request of an op in
  /// `unplacedOps` is `.unverified`. It throws when the client runs the app but sbd can't read its parents up to
  /// launchd or tmux's panes, so a request from the app never runs as Claude's. `hostSender` decides the sender of a
  /// request on a host's socket. `ancestors` reads a pid's parents. It runs off the state queue, because it takes a
  /// snapshot.
  func sender(
    of op: String, origin: RequestOrigin, caller: Caller,
    ancestors: (Int) -> Set<Int>? = Processes.ancestors(of:)
  ) throws -> Sender {
    // A `.web` caller acts for the user. The branches below would place it as sbd.
    if case .web(let device, let chosen) = caller {
      guard case .mac = origin, chosen ? Self.webChosenOps.contains(op) : op == "choose" else {
        throw APIError("`\(op)` can't come from the phone page. Do it on your Mac")
      }
      return .web(device)
    }
    if case .remote(let key) = origin {
      return Self.unplacedOps.contains(op) ? .unverified : try hostSender(key, caller, read: readSnapshot(onSite:))
    }
    guard case .client(let pid, let token) = caller else { return .sbd }
    if Self.unplacedOps.contains(op) { return .unverified }
    // A walk that stops before launchd (pid 1) read only part of the chain.
    guard let ancestry = pid.flatMap(ancestors), ancestry.contains(1), let fresh = buildSnapshot() else {
      if let token, runsApp(token) { throw APIError(Self.unreadPlaceRefusal) }
      return .unverified
    }
    let place = queue.sync {
      install(fresh)
      return callerPlace(ancestry)
    }
    if place.inside.count == 1 {
      // The pid's parents name a session only while the token from the connect still names the live process. A
      // connection that a process passed on outlives it, and the OS can give its pid to a process in a session.
      guard let token, appCode.isLive(token) else { return .unverified }
      return .session(place.inside[0])
    }
    guard place.inside.isEmpty, !place.inServer, let token, runsApp(token) else { return .unverified }
    return .app
  }

  /// The sender of a request on site `key`'s socket. The client is a `cli` run for the site only when its pid is
  /// that of a run's `sb` and its token from the connect names a live process. Every other client, such as a
  /// process on the host that writes to the forward, is `.unverified`. The run is the session that `HostPlacement`
  /// finds for its shim in a fresh read of the site's panes and processes, which sbd installs as the site's. A run
  /// that the read doesn't place is `.unverified`. It throws when the read fails, so a session's request never
  /// runs as no session's because sbd couldn't read the host. `read` reads a site's panes and processes. The
  /// read and its install count as one use of the site, so the idle check doesn't close the link under the read. It
  /// runs off the state queue, because it reads the site.
  func hostSender(_ key: SiteKey, _ caller: Caller, read: (SiteKey) throws -> Snapshot) throws -> Sender {
    guard case .client(let pid?, let token?) = caller, let client = hostCLIRunner.client(pid: pid),
      client.site == key, appCode.isLive(token)
    else { return .unverified }
    let found = try client.session { place in
      do {
        // The install happens inside the use. A box that a removal forgets during the read stays registered until
        // the use ends, and the end then drops what the install wrote.
        return try withSiteUse(try remoteSite(key)) { installAndPlace(place, in: try read(key), on: key) }
      } catch {
        throw APIError(
          "sbd couldn't read \(key.host)'s processes, so it can't tell which session sent this, and it did nothing: \(error). Try again"
        )
      }
    }
    return found.map(Sender.session) ?? .unverified
  }

  /// Installs `read` as site `key`'s snapshot, then answers the session among the site's sessions that
  /// `HostPlacement` finds for `place` in it. It runs off the state queue.
  func installAndPlace(_ place: String, in read: Snapshot, on key: SiteKey) -> String? {
    let ids = queue.sync {
      install(read, onSite: key)
      return entries.values.map(\.session).filter { $0.siteKey == key }.map(\.id)
    }
    return HostPlacement.session(place: place, in: read, sessions: ids)
  }

  /// The request with the sender fields that `sender` supports. A request from the app or sbd stays as it is. A
  /// request from the phone page is the user's. It loses each field that would make it Claude's: `by`,
  /// `insideClaude`, `caller`, and `from`. It gets `via: web` and the `device` that signed it. Every
  /// other request gets `by: claude` and `insideClaude`, so no request field makes it the user's. A session's
  /// request gets the session as its `caller`, and as its `from` for an op in `senderFromOps`. It refuses a
  /// request that names another session in either. An unverified request loses both, because sbd can't tell which
  /// session, if any, sent it. A host's request names its sender by the exact id, which `sb` reads from
  /// `SB_SESSION_ID`, because a lookup of a removed session's id can find the session that sent the request. This
  /// checks no other session that a host's request names. It runs off the state queue.
  func attributed(_ request: Request, by sender: Sender, origin: RequestOrigin = .mac) throws -> Request {
    if sender == .sbd || sender == .app { return request }
    var args = request.args.object ?? [:]
    if case .web(let device) = sender {
      for key in ["by", "insideClaude", "caller", "from"] { args[key] = nil }
      args["via"] = "web"
      args["device"] = .string(device)
      return Request(op: request.op, args: .object(args))
    }
    args["by"] = .string(Author.claude.rawValue)
    args["insideClaude"] = true
    let keys = Self.senderFromOps.contains(request.op) ? ["caller", "from"] : ["caller"]
    switch sender {
    case .session(let id):
      try queue.sync {
        for key in keys {
          if let claim = args[key], claim != .null,
            (origin == .mac ? try? lookup(["session": claim]) : claim.string) != id
          {
            throw APIError(
              "the request names \(claim.string ?? claim.text) as its \(key), but it runs inside \(mention(id))")
          }
          args[key] = .string(id)
        }
      }
    case .unverified:
      for key in keys { args[key] = nil }
    case .sbd, .app, .web:
      break
    }
    return Request(op: request.op, args: .object(args))
  }
}
