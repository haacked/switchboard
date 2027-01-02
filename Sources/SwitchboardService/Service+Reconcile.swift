import CryptoKit
import Foundation
import SwitchboardCore

/// What sbd does when it can't read a host, and when it can again. While a host's link is down, each of its
/// sessions that may run a claude gets a `link_down`, which keeps the session's state. On each new connection
/// the reconcile reads what the session did meanwhile, in this order: the hook spool, `claude agents`, and
/// each transcript's tail. It then cuts the recorded lines from the spool, reads the panes, and records
/// `link_up`. Until it finishes on a connection, the host's sessions read `.unknown`.
extension Service {
  /// A spool above this size fails the reconcile.
  static let spoolLimitBytes = 64 * 1024 * 1024
  /// The timeout of the spool read and of the spool cut.
  static let spoolSeconds = 60.0
  /// How long the tick waits after a failed reconcile before it runs another on the same connection.
  static let reconcileRetryMs: Int64 = 30_000
  /// How often the tick cuts the recorded lines from the spool of a host that stays connected and reconciled.
  static let spoolCutIntervalMs: Int64 = 600_000

  // MARK: Link down

  /// Records `link_down` for each of the sessions that may have a running claude on record and whose facts
  /// hold none yet. So one drop gives one event, however long the link retries. It runs on the state queue.
  func recordLinkDown(_ sessions: [Entry], host: String, link: LinkState?, error: String?) {
    for e in sessions.sorted(by: { $0.session.id < $1.session.id }) where mayRunClaude(e) && e.facts.unread == nil {
      var data: [String: JSON] = ["host": .string(host)]
      if let link { data["link"] = .string(link.rawValue) }
      if let error { data["error"] = .string(error) }
      record(e.session.id, "link_down", .object(data))
    }
  }

  /// Whether a reconcile failed on the link's current connection less than `reconcileRetryMs` ago. It runs on
  /// the state queue.
  func reconcileFailedLately(_ key: SiteKey, now: Int64) -> Bool {
    guard let failed = siteStates[key]?.reconcileFailure, failed.connection == sites.link(key)?.status.connection
    else { return false }
    return (0..<Service.reconcileRetryMs).contains(now - failed.at)
  }

  // MARK: The reconcile

  /// Brings sbd up to date with the host on the link's current connection, unless a reconcile already finished
  /// on it. It runs setup first when the connection has none. It throws, and records no `link_up`, when a step
  /// got no answer from the host or failed. The next call starts again from the spool, and the recorded event
  /// ids stop sbd from recording an event twice. It runs on the host's queue, off the state queue.
  func reconcile(_ key: SiteKey) throws {
    let site = try remoteSite(key)
    var connection: Int?
    do {
      let facts = try site.prepare()
      connection = facts.epoch
      if queue.sync(execute: { isReconciled(key, on: facts.epoch) }) { return }
      try reconcileSpool(key, site, facts)
      try reconcileTurns(key, site, facts)
      try reconcileTranscripts(key, site)
      try finishReconcile(key, site, facts)
    } catch {
      logLine("host \(key.folder): \(error)")
      if let connection {
        site.noteReconcile(failure: "\(error)", on: connection)
        queue.sync { siteStates[key, default: SiteState()].reconcileFailure = (connection, nowMs()) }
      }
      throw error
    }
  }

  // MARK: The spool

  /// Prints the first `$2` bytes of the file `$1` in base64. Before it prints, it exits 3 when the file is missing,
  /// 4 when it is not a regular file that the host can read or its size can't be read, and 5 when the file has `$2`
  /// bytes or more. It also exits 4 when `head` or `base64` fails, and part of the file can then be in the output.
  static let spoolReadScript =
    #"[ -e "$1" ] || [ -L "$1" ] || exit 3; [ -f "$1" ] && [ -r "$1" ] || exit 4; "#
    + #"size=$(wc -c <"$1") || exit 4; [ "$size" -lt "$2" ]; case $? in 0) ;; 1) exit 5 ;; *) exit 4 ;; esac; exec <"$1"; "#
    + RemoteShellProtocol.pipe(#"head -c "$2""#, into: "base64") + " || exit 4"

  /// The bytes of the host's spool, read in one command. A missing file is an empty spool. It throws for a
  /// spool above `spoolLimitBytes` and for a file that it can't read.
  static func readSpool(_ machine: any Machine, facts: BoxFacts, host: String) throws -> Data {
    let path = "\(facts.folder)/spool.jsonl"
    let r = try machine.run(
      "/bin/sh", ["-c", spoolReadScript, "sb", path, String(spoolLimitBytes + 1)], env: nil, input: nil,
      timeout: spoolSeconds)
    if r.status == 3 { return Data() }
    if r.status == 5 { throw oversizedSpool(path, host) }
    // `Data(base64Encoded:)` gives nil for text with no base64 digit, which is what an empty file prints.
    let text = r.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    guard r.status == 0, let data = text.isEmpty ? Data() : Data(base64Encoded: text, options: .ignoreUnknownCharacters)
    else { throw APIError("can't read \(path) on \(host): \(r.problem)") }
    // The script refuses a larger file before it prints, but the file can grow between `wc` and `head`.
    guard data.count <= spoolLimitBytes else { throw oversizedSpool(path, host) }
    return data
  }

  private static func oversizedSpool(_ path: String, _ host: String) -> APIError {
    APIError(
      "\(path) on \(host) holds more than \(spoolLimitBytes / (1024 * 1024)) MB, so sbd did not load it. "
        + "Move the file away on \(host) to let its sessions reconnect")
  }

  /// Step 1: records the events of the spool's lines, then cuts the recorded lines from the spool, and moves the
  /// lines of sessions that sbd doesn't know to a file beside it, as `spoolCut` decides. Every other line stays. With
  /// `recording` false, it records nothing and cuts the lines that the store already holds. The hooks of a reconciled
  /// host arrive on its socket, so only the reconcile records. A spool can hold tens of thousands of lines, so each step
  /// takes the state queue for one line at a time, and other work runs between two lines.
  func reconcileSpool(_ key: SiteKey, _ site: RemoteSite, _ facts: BoxFacts, recording: Bool = true) throws {
    let host = key.host
    queue.sync { siteStates[key, default: SiteState()].spoolReadFloor = .some(nil) }
    defer { queue.sync { siteStates[key]?.spoolReadFloor = nil } }
    let data = try site.confirmed("the read of the spool") { try Service.readSpool($0, facts: facts, host: host) }
    let parsed = Spool.parse(data)
    if !data.isEmpty { logLine("host \(host): read \(data.count) bytes of spool in \(parsed.lines.count) lines") }
    if recording { recordSpool(parsed.lines, from: key) }
    let cut = spoolCut(parsed.lines, from: key.folder)
    setSpoolFloor(key, keeping: parsed.lines)
    let staying = cut.staying(parsed.lines)
    if recording,
      let note = Service.stayNote(
        staying, unreadable: parsed.unreadable, firstUnreadable: parsed.firstUnreadable, host: host)
    {
      logLine(note)
    }
    guard cut.length > 0 else { return }
    let digest = SHA256.hash(data: data.prefix(cut.length)).map { String(format: "%02x", $0) }.joined()
    let drop = BoxShim.drop(cut, digest: digest)
    // sbd names the lines before the cut, because after a cut with no answer the next read of the spool can lack them.
    if !cut.setAside.isEmpty {
      let numbers = Set(cut.setAside)
      logLine(Service.setAsideNote(parsed.lines.filter { numbers.contains($0.number) }, host: key.folder))
    }
    // An unanswered cut throws here. The cut may then have run, which the next reconcile finds out.
    let r = try site.confirmed("the spool cut") { machine in
      try machine.run(
        facts.python, [BoxShim.shimPath(for: facts)] + drop.arguments,
        env: ["HOME": facts.home, "SB_HOME": facts.folder, "PATH": "/usr/bin:/bin"], input: drop.input,
        timeout: Service.spoolSeconds)
    }
    guard r.status == 0 else {
      logLine(
        "host \(host): the shim refused to cut \(cut.length) bytes from the spool, so the spool is as it was: "
          + Service.logQuoted(r.problem, max: 200))
      return
    }
    // Without the numbers, any line can still be in the spool, so the floor from before the cut stands. The shim
    // keeps only lines that sbd asked it to take out, so another number is not an answer to this cut.
    let leaving = Set(parsed.lines.map(\.number)).subtracting(staying.map(\.number))
    guard let unread = try? JSONCoding.decoder.decode(Set<Int>.self, from: Data(r.stdout.utf8)),
      unread.isSubset(of: leaving)
    else {
      logLine("host \(host): the shim cut the spool and did not say which lines it kept")
      return
    }
    if !unread.isEmpty {
      logLine("host \(host): the shim kept \(unread.count) more lines in the spool, because it can't read them")
    }
    let moved = cut.setAside.count { !unread.contains($0) }
    if moved > 0 { logLine("host \(key.folder): moved the \(moved) spool lines to \(BoxShim.unknownSpool)") }
    setSpoolFloor(key, keeping: staying + parsed.lines.filter { unread.contains($0.number) })
  }

  /// What the log says before the cut of a read that records: the count of the read's whole lines that sbd doesn't ask
  /// the shim to take out, and the byte and the reason of the first. The shim can keep more lines, which sbd logs after
  /// the cut. `staying` holds the spool lines among them. `unreadable` counts the lines that are not spool lines, and
  /// `firstUnreadable` is the offset of the first. The result is nil when sbd leaves no line.
  static func stayNote(_ staying: [SpoolLine], unreadable: Int, firstUnreadable: Int?, host: String) -> String? {
    guard let first = [staying.first?.bytes.lowerBound, firstUnreadable].compactMap({ $0 }).min() else { return nil }
    let why = first == firstUnreadable ? "is not a spool line" : "holds an event that sbd did not record"
    return
      "host \(host): sbd leaves \(staying.count + unreadable) lines in the spool. The first, at byte \(first), \(why)"
  }

  /// Sets the host's spool floor after a read of its spool. `lines` are the read's lines that are still in the
  /// spool. The floor is at or below the id of each of them, because a floor above a recorded id lets the prune
  /// forget that id while its line is still in the spool. The ids recorded since the read began count as well, because
  /// the read may not hold their lines. It runs off the state queue.
  func setSpoolFloor(_ key: SiteKey, keeping lines: [SpoolLine]) {
    let lowest = lines.map(\.id).min()
    queue.sync {
      let ids = [lowest, siteStates[key]?.spoolReadFloor ?? nil].compactMap { $0 }
      siteStates[key, default: SiteState()].spoolFloor = .some(ids.min())
    }
  }

  /// Lowers the host's spool floors to an id that sbd just recorded. The shim appended the id's line to the
  /// spool before it sent the hook, and only a later read of the spool shows that the line is gone. It runs on
  /// the state queue.
  func lowerSpoolFloors(_ id: HostEventID, site key: SiteKey) {
    if let floor = siteStates[key]?.spoolFloor {
      siteStates[key, default: SiteState()].spoolFloor = .some(min(floor ?? id, id))
    }
    if let floor = siteStates[key]?.spoolReadFloor {
      siteStates[key, default: SiteState()].spoolReadFloor = .some(min(floor ?? id, id))
    }
  }

  /// Records each line's event, lowest id first within a session, merged with the session's events that
  /// arrived on the socket and still wait for their turn. A line that fails a check of `recordSpoolLine` is logged and
  /// not recorded. When sbd can't tell whether a line is recorded, or the site no longer has the session, the
  /// session's lines behind it are not recorded either. Each event takes its own block of the state queue. The
  /// recording ends in the block of `releaseAfterSpool` that finds no waiting event to apply. It runs on the host's
  /// queue, off the state queue.
  private func recordSpool(_ lines: [SpoolLine], from key: SiteKey) {
    queue.sync { siteStates[key, default: SiteState()].recordsSpool = true }
    // A host can fill its spool with lines that sbd refuses, so the log gets their count and the first reason.
    var refused = 0
    var reason: Error?
    for (_, unsorted) in Dictionary(grouping: lines, by: \.session).sorted(by: { $0.key < $1.key }) {
      let lines = unsorted.sorted { $0.id < $1.id }
      for (number, line) in lines.enumerated() {
        do {
          var done = false
          while !done {
            let step = try queue.sync { try recordSpoolLine(line, from: key) }
            done = step.done
            guard let error = step.error else { continue }
            refused += 1
            reason = reason ?? error
          }
        } catch {
          refused += lines.count - number
          reason = reason ?? error
          break
        }
      }
    }
    while queue.sync(execute: { releaseAfterSpool(key) }) {}
    if let reason {
      logLine("host \(key.folder): sbd did not record \(refused) spool lines. The first reason: \(reason)")
    }
  }

  /// Records one event: the session's waiting event with the lowest id when that id is below the line's, else the
  /// line's event. `done` says whether it was the line's turn, and `error` is set when it could not record the
  /// event. The line passes the checks of a hook from the host's socket: `hostSession(_:on:)`, which throws, then
  /// `applyHostEvent`. It runs on the state queue.
  private func recordSpoolLine(_ line: SpoolLine, from key: SiteKey) throws -> (done: Bool, error: Error?) {
    let session = try hostSession(["session": .string(line.session)], on: key)
    guard try !store.hasHostEvent(line.id) else { return (true, nil) }
    var buffer = hostEvents[session.id] ?? HostEventBuffer(windowMs: hostEventWindowMs)
    if buffer.order.lowest.map({ $0 > line.id }) ?? true { buffer.add(line.id, line.payload, at: 0) }
    guard let (id, payload) = buffer.releaseLowest() else { return (true, nil) }
    hostEvents[session.id] = buffer
    do { try applyReleasedHostEvent(session.id, id, payload) } catch { return (id == line.id, error) }
    return (id == line.id, nil)
  }

  /// Applies one waiting event of the site's sessions: the lowest id of a session, when it is due or a hook that
  /// waits for an answer has that id or a higher one. When no session has one, it ends the recording in the same
  /// block, so the tick sees no site that is past its spool with a due event still waiting. A hook that still waits
  /// then is one whose event left the buffer unapplied. It gets the error of `hostSession` when the site no longer has
  /// its session, else an empty answer. It returns whether it applied an event. It runs on the state queue.
  private func releaseAfterSpool(_ key: SiteKey) -> Bool {
    let now = work.uptimeMs()
    for session in hostEvents.keys.sorted() where entries[session]?.session.siteKey == key {
      guard var buffer = hostEvents[session] else { continue }
      let asked = buffer.payloads.keys.contains { hostAsks[HostAsk.Key(session: session, event: $0)] != nil }
      guard let (id, payload) = buffer.releaseLowest(dueAt: asked ? nil : now) else { continue }
      hostEvents[session] = buffer
      applyWaitingHostEvent(session, id, payload)
      return true
    }
    siteStates[key]?.recordsSpool = false
    for (id, ask) in hostAsks where ask.site == key {
      hostAsks[id] = nil
      ask.finish(
        Result {
          _ = try hostSession(["session": .string(ask.session)], on: key)
          return ([:], nil)
        })
    }
    return false
  }

  /// Whether sbd records the spool of the session's site now. It runs on the state queue.
  func recordsSpool(of id: String) -> Bool {
    entries[id]?.session.siteKey.flatMap { siteStates[$0]?.recordsSpool } ?? false
  }

  /// The lines that sbd takes out of the spool. sbd removes a line when the store holds its id for this
  /// site and its session, or when the store lists its session as one that sbd removed from this site and sbd holds
  /// no session of that id. It sets aside a line of a session that sbd neither holds nor removed from this site. A
  /// line of a session that sbd holds, on any site, stays until its id is recorded. `host` is the site's
  /// `SiteKey.folder`, which the store records, so two boxes of one host never share the records. When the store
  /// can't answer for a line, the line stays. It runs off the state queue.
  func spoolCut(_ data: Data, from host: String) -> SpoolCut { spoolCut(Spool.parse(data).lines, from: host) }

  /// `spoolCut` of the spool whose `Spool.parse` gave `lines`.
  func spoolCut(_ lines: [SpoolLine], from host: String) -> SpoolCut {
    Spool.cut(lines) { line in queue.sync { spoolLineFate(line, from: host) } }
  }

  /// It runs on the state queue.
  private func spoolLineFate(_ line: SpoolLine, from host: String) -> SpoolLineFate {
    guard let recorded = try? store.hasHostEvent(line.id, host: host, session: line.session) else { return .stay }
    if recorded { return .remove }
    guard entries[line.session] == nil, let removed = try? store.isRemovedHostSession(line.session, host: host) else {
      return .stay
    }
    return removed ? .remove : .setAside
  }

  /// What the log says before a cut that sets lines aside: their count, and the sessions that they name. The host
  /// chooses the names, so the text escapes them, shortens them, and lists only the first few. The host also chooses
  /// the path of its folder, so the text names only the file.
  static func setAsideNote(_ lines: [SpoolLine], host: String) -> String {
    let counts = Dictionary(grouping: lines, by: \.session).mapValues(\.count).sorted { $0.key < $1.key }
    var names = counts.prefix(5).map { "\(logQuoted($0.key, max: 40)) (\($0.value))" }
    if counts.count > names.count { names.append("\(counts.count - names.count) more") }
    return "host \(host): moving \(lines.count) spool lines to \(BoxShim.unknownSpool), because sbd holds "
      + "no session of their ids: \(names.joined(separator: ", "))"
  }

  /// The text for one line of the log, in quotes and cut to `max` scalars. A host chooses the text, so every scalar
  /// that is not printable ASCII is escaped. `String.debugDescription` leaves U+0085, U+2028, and U+2029 as they are,
  /// and each of them ends a line.
  static func logQuoted(_ text: String, max: Int) -> String {
    // `escaped` also puts a backslash before an apostrophe, which Python's errors put around each path.
    let scalars = cappedScalars(text, max: max).unicodeScalars.map { $0 == "'" ? "'" : $0.escaped(asASCII: true) }
    return "\"" + scalars.joined() + "\""
  }

  // MARK: claude agents

  /// Step 2: asks `claude agents` on the host about the sessions whose facts show a running turn, and ends
  /// the turns that it reports idle, as `endIdleTurns` does. A run that failed on a link that is still up is
  /// logged and changes nothing.
  private func reconcileTurns(_ key: SiteKey, _ site: RemoteSite, _ facts: BoxFacts) throws {
    let checks = queue.sync {
      entries.values.filter { $0.session.siteKey == key && $0.session.started && $0.facts.turnRunning }.map {
        TurnCheck(id: $0.session.id, claudeSessionId: $0.session.claudeSessionId, activity: $0.facts.lastActivity)
      }.sorted { $0.id < $1.id }
    }
    guard !checks.isEmpty else { return }
    let rows: [ClaudeSession]
    do {
      rows = try agentRows(at: site, seen: nowMs(), timeout: Service.turnCheckTimeout)
    } catch {
      let status = site.link.status
      guard status.state == .connected, status.connection == facts.epoch else { throw error }
      logLine("can't check the turns on \(key.host): \(error)")
      return
    }
    let idle = Service.idleTurns(rows)
    queue.sync {
      for check in checks where idle.contains(check.claudeSessionId) {
        endTurn(check, account: claudeAccount(of: check.id).key)
      }
    }
  }

  // MARK: Transcripts

  private struct TranscriptCheck {
    var session: Session
    var named: String?
    var pastes: [UncertainPaste]
    var known: KnownReply
  }

  /// What sbd held of a session's last reply when a read of its transcript began. The read runs off the state queue,
  /// so sbd can record a Stop before it applies the read.
  struct KnownReply {
    /// The id of the conversation whose transcript sbd reads.
    var conversation: String
    var facts: Box<SessionFacts>
    /// `Entry.replies` at that time.
    var replies: Int
    /// The id and the time of the `summary` event of the session's card.
    var card: (id: Int64, t: Int64)?

    /// The id of the card when the tail holds a new reply and a prompt came between the card and that reply, so the
    /// reply is not of the card's turn. A hookless Codex can write the card, other text, and its reply in one turn, so
    /// a new reply alone shows nothing. Text that sbd has read can be a new reply while a prompt has no reply yet, and
    /// `applyTail` uses the id only when it is one. It is nil too when sbd can't tell, as when the reply or the prompt
    /// has no time. `offset` is what the tail's caller adds to a time of the conversation's machine to get sbd's time.
    func endedCard(_ tail: TranscriptTail?, in conversation: (any Conversation)?, offset: Int64) -> Int64? {
      guard let card, let conversation, let reply = tail?.lastReply, let at = tail?.lastReplyAt,
        !facts.value.hasRead(reply) || facts.value.promptSinceReply,
        (try? conversation.hasPrompt(since: card.t - offset, beforeReplyAt: at)) == true
      else { return nil }
      return card.id
    }
  }

  /// Whether sbd recorded a reply after it started the read that gave `tail`, and the tail's reply is no newer than
  /// that one. `offset` is what turns the machine's time into sbd's. It runs on the state queue.
  func isOvertaken(_ tail: TranscriptTail, _ known: KnownReply, _ e: Entry, offset: Int64) -> Bool {
    guard e.replies != known.replies else { return false }
    guard let at = tail.lastReplyAt, let recorded = e.lastReplyAt else { return true }
    return at + offset <= recorded
  }

  /// It runs on the state queue.
  func knownReply(_ e: Entry) -> KnownReply {
    var known = KnownReply(conversation: e.session.claudeSessionId, facts: Box(e.facts), replies: e.replies)
    if e.facts.sessionSummary != nil, let card = try? store.event(id: e.facts.sessionSummaryId) {
      known.card = (card.id, card.t)
    }
    return known
  }

  /// Step 3: reads the tail of the transcript of each started session on the host, and settles the messages
  /// whose paste may have landed before sbd stopped.
  private func reconcileTranscripts(_ key: SiteKey, _ site: RemoteSite) throws {
    let checks = try queue.sync {
      try entries.values.filter { $0.session.siteKey == key && $0.session.started }.sorted {
        $0.session.id < $1.session.id
      }.map { e in
        TranscriptCheck(
          session: e.session, named: e.facts.transcriptPath,
          pastes: try unsettled[e.session.id].map { try uncertainPastes(e.session.id, $0) } ?? [],
          known: knownReply(e))
      }
    }
    let terminals = try site.terminals()
    for check in checks {
      let id = check.session.id
      let offset = site.clockOffsetMs ?? 0
      let (tail, landed, endedCard): (TranscriptTail?, [Bool], Int64?) = try site.confirmed("the transcript of \(id)") {
        machine in
        let transcript = try transcriptFile(check.session, named: check.named, on: machine)
        let tail = transcript?.tail()
        return (
          tail,
          check.pastes.map { paste in
            // The transcript shows no built-in command and no message that waits in claude's own queue.
            let entered = paste.mark.flatMap { try? terminals.entered(paneName(id, .claude), mark: $0, on: machine) }
            return entered == true || paste.landed(in: paste.transcript ?? transcript?.path, on: machine)
          },
          check.known.endedCard(tail, in: transcript, offset: offset)
        )
      }
      queue.sync {
        guard entries[id] != nil else { return }
        for (paste, landed) in zip(check.pastes, landed) {
          settle(id, paste, landed: landed)
        }
        unsettled[id] = nil
        if let tail { applyTail(tail, to: id, offset: offset, endedCard: endedCard, known: check.known) }
      }
    }
  }

  /// Records what the transcript's tail shows and the events did not. `reconciled` carries the tail's last reply and
  /// last activity when the tail's activity is after the session's, or when no turn runs and the tail holds a new
  /// reply. The tail ends no turn, because claude also writes text in the middle of a turn. Only `claude agents` ends a
  /// turn whose Stop never reached sbd. The tail's time is the host's clock, moved to this Mac's clock and held at now.
  /// Newer activity alone counts only when it is more than `quietMs` newer. An `ack` and an `unack` write nothing to
  /// the transcript, so the tail's time is compared with the session's last activity besides them. `endedCard` is the
  /// id that `KnownReply.endedCard` gave. The event names it, and the facts then drop that card. `known` is what sbd
  /// held when the read began, and the tail's reply is ignored when `isOvertaken` says so. So is a reply for which
  /// `replyFollowsNewestPrompt` is false. The whole tail is ignored when the session moved to another conversation
  /// after the read began, as after a `/resume` in the pane.
  ///
  /// A reply that the facts have not read, as `SessionFacts.hasRead` says, is new. A reply can also have the same text
  /// as the last one that sbd read. It is a new reply when a prompt has no reply yet and `replyFollowsNewestPrompt` is
  /// true, also while a turn runs, because no later step reads the transcript again. The event then has
  /// `SessionFacts.repeatedReplyKey`, because the facts can't tell it from the old reply. After a Stop without text,
  /// the same text can be what an earlier Stop of that turn reported, so it counts as read. It runs on the state queue.
  func applyTail(
    _ tail: TranscriptTail, to id: String, offset: Int64, quietMs: Int64 = 0, endedCard: Int64? = nil,
    known: KnownReply? = nil
  ) {
    guard let e = entries[id] else { return }
    if let known, known.conversation != e.session.claudeSessionId { return }
    var tail = tail
    if let known, isOvertaken(tail, known, e, offset: offset) { tail.lastReply = nil }
    var isNew = false
    var repeated = false
    if let reply = tail.lastReply {
      if e.facts.hasRead(reply) {
        repeated = e.facts.promptSinceReply && replyFollowsNewestPrompt(tail, of: id) == true
        isNew = repeated
      } else if replyFollowsNewestPrompt(tail, of: id) == false {
        tail.lastReply = nil
      } else {
        isNew = true
      }
    }
    let before = e.facts.lastActivity
    let activity = tail.lastActivity.map { min($0 &+ offset, nowMs()) } ?? 0
    let newer = activity - e.facts.lastActivityBesidesAck > quietMs
    guard newer || (isNew && !e.facts.turnRunning) else { return }
    var data: [String: JSON] = [
      "lastReply": (tail.lastReply ?? e.facts.lastReply).map(JSON.string) ?? .null,
      "lastActivity": .number(Double(max(before, activity))),
      "transcriptActivity": .number(Double(activity)),
    ]
    if repeated { data[SessionFacts.repeatedReplyKey] = true }
    if isNew, let endedCard { data[Triage.endedCardKey] = .number(Double(endedCard)) }
    record(id, "reconciled", .object(data))
  }

  // MARK: link_up

  /// Step 4: reads the panes and processes, then records `link_up` for each session whose facts still hold a
  /// `link_down`'s unread host or a `box` event's fact, which `link_up` clears. It then installs the read and delivers
  /// the queued messages of each running claude. It throws, and changes nothing, unless the link is still on the
  /// connection that every step ran on.
  private func finishReconcile(_ key: SiteKey, _ site: RemoteSite, _ facts: BoxFacts) throws {
    let host = key.host
    let read = try readSnapshot(onSite: key)
    try queue.sync {
      let status = site.link.status
      guard status.state == .connected, status.connection == facts.epoch, read.connection == facts.epoch else {
        throw HostUnread(hostName: host, why: site.link.status.error ?? "the link dropped during the reconcile")
      }
      siteStates[key, default: SiteState()].reconciledOn = facts.epoch
      siteStates[key, default: SiteState()].spoolCutAt = nowMs()
      siteStates[key]?.reconcileFailure = nil
      site.noteReconcile(failure: nil, on: facts.epoch)
      let ids = entries.values.filter { $0.session.siteKey == key }.map(\.session.id).sorted()
      for id in ids where entries[id]?.facts.unread != nil || entries[id]?.facts.box != nil {
        record(id, "link_up", ["host": .string(host)])
      }
      install(read, onSite: key)
      // A migrated session holds its queued messages, so its pause comes before the deliveries.
      migrateSnoozes(pendingSnoozes, now: nowMs())
      deliverPending(onSite: key)
    }
  }

  /// Delivers the queued messages of each running claude on the site, and checks each paste there that has no known
  /// outcome. It runs on the state queue.
  func deliverPending(onSite key: SiteKey) {
    for e in entries.values where e.session.siteKey == key {
      let running = if case .running = claudeState(e.session.id) { true } else { false }
      if running || e.awaitsPasteOutcome { deliverPending(e.session.id, after: 0) }
    }
  }
}
