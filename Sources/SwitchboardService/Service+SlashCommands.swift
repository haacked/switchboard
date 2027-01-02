import Foundation
import SwitchboardCore

extension Service {
  /// The `slash-commands` request: the commands that the user can type in
  /// the session's claude. It reads the transcript and the folders off the
  /// state queue. A repeat request on the same transcript reads only the
  /// lines added since the last one. For a Manager conversation or the
  /// operator, each row carries the label of the hook's decision, and the
  /// rows include the plugin skills that only the user can call.
  ///
  /// It fails when the reads take longer than `slashReadSeconds`, when a host left one of them without an answer,
  /// and when a read of the transcript that it found on a host failed, because the list could then lack commands. A
  /// transcript on this Mac that can't be read fails no request. A failed read of a host leaves what it got in
  /// `slashProgress` for the next request. A request that starts while another one has that progress reads
  /// everything from the host and saves nothing. After its reads, the request does not wait for the state queue.
  func slashCommands(_ args: JSON) throws -> JSON {
    let limit = HostReadLimit(seconds: slashReadSeconds, work: work)
    guard try queue.sync(execute: { supports(.slashCommands, entries[try lookup(args)]!.session) }) else {
      return ["commands": [], "listing": false]
    }
    let (id, findTranscript, findAccount, cwd, site, cached, decide, progress) = try queue.sync {
      () -> (
        String, ((any Machine, String?) -> (any Conversation)?)?, (any SessionSite) throws -> String, String,
        any SessionSite, (path: String, state: SkillListing.State)?, SkillDecider?, SlashReadProgress?
      ) in
      let id = try lookup(args)
      let session = entries[id]!.session
      let site = try self.site(of: id)
      return (
        id, transcriptLookup(id), accountLookup(of: session), session.cwd, site, slashListings[id],
        managerSkillDecider(id), site.siteKey.flatMap { slashProgress(of: id, on: $0) }
      )
    }
    let what = "the read of \(id)'s commands"
    var answered = false
    defer { if !answered { progress?.giveBack() } }
    let read = try limit.run(what) { [self] () -> (commands: [SlashCommand], listed: Bool, readTranscript: Bool) in
      try site.scoped(what) { scope in
        let machine = limit.gate(scope.site.machine)
        let account = try findAccount(scope.site)
        let search = progress.map { limit.gate($0.savingSearch(in: scope)) } ?? machine
        let (listing, readTranscript) = skillListing(
          id, findTranscript: { findTranscript?(search, account) }, cached: cached, within: limit,
          saved: progress?.walk)
        let files = progress.map { limit.gate($0.savingHeads(in: scope)) } ?? machine
        // Claude Code's listing leaves out a skill that the model can't call. So the gate's plugin skills come from a
        // scan.
        var scanned = SkillFolders.scan(account: account, cwd: cwd, on: files)
        if decide != nil {
          scanned += SkillCatalog.pluginSkills(account: account, cwd: cwd, listing: listing, machine: machine)
        }
        var commands = SlashCommands.merge(
          listing: listing, scanned: scanned,
          overrides: SkillFolders.overrides(account: account, on: machine))
        if let decide {
          for i in commands.indices { commands[i].label = decide(commands[i].name).label }
        }
        return (commands, listing != nil, readTranscript)
      }
    }
    if site.siteKey != nil, !read.readTranscript { throw APIError("\(what) could not read the session's transcript") }
    answered = true
    // An answer removes what the session's earlier reads saved, also when another request has it. A wait for the
    // state queue here would keep the answer past the limit.
    if site.siteKey != nil { queue.async { [self] in slashProgress[id] = nil } }
    return ["commands": try JSON(encoding: read.commands), "listing": .bool(read.listed)]
  }

  /// The progress of the session's reads on the site `key`, taken for the calling request. It is new when the session
  /// has none there, and nil while another request has it. It runs on the state queue.
  private func slashProgress(of id: String, on key: SiteKey) -> SlashReadProgress? {
    if let progress = slashProgress[id], progress.site == key { return progress.take() ? progress : nil }
    let progress = SlashReadProgress(site: key)
    _ = progress.take()
    slashProgress[id] = progress
    return progress
  }

  /// The session's latest transcript skill listing, or nil when the
  /// transcript holds none or can't be found. It reads off the state queue
  /// and saves the folded state in `slashListings[id]`, so that a later read
  /// of the same transcript from `cached` reads only the lines added since.
  /// The caller takes `findTranscript` and `cached` (the
  /// session's `slashListings` entry) on the state queue.
  ///
  /// A read that ends after `limit` saves nothing, because a retry of its request may have read a newer file. A
  /// read that found the file shorter than `cached`'s offset removes that entry unless it saves its own state,
  /// because a later read from that offset would skip the new file's first listing. Any other failed read keeps
  /// the entry.
  ///
  /// A read can go on from the walk in `saved`, as `SkillListing.read` says.
  ///
  /// `read` is false when the transcript was found and a read of it failed. The commands can then lack a listing
  /// that the transcript holds.
  func skillListing(
    _ id: String, findTranscript: () -> (any Conversation)?, cached: (path: String, state: SkillListing.State)?,
    within limit: HostReadLimit? = nil, saved walk: SkillListing.SavedWalk? = nil
  ) -> (commands: [SlashCommand]?, read: Bool) {
    dispatchPrecondition(condition: .notOnQueue(queue))
    guard let transcript = findTranscript() else { return (nil, true) }
    let path = transcript.path
    let usable = Self.state(of: cached, at: path)
    var state = usable ?? SkillListing.State()
    let read = transcript.skillListing(from: usable?.offset, into: &state, saved: walk)
    // Only a read that started over leaves an offset below the one it started from.
    let outgrown = usable.map { state.offset < $0.offset } ?? false
    queue.sync {
      guard entries[id] != nil else { return }
      if read, limit?.hasPassed != true {
        slashListings[id] = (path, state)
      } else if outgrown, let saved = Self.state(of: slashListings[id], at: path), saved == cached?.state {
        slashListings[id] = nil
      }
    }
    return (state.commands, read)
  }

  /// The state of a cached listing when its path has the bytes of `path`. A Linux host can hold two paths that Swift
  /// compares as equal strings.
  private static func state(
    of cached: (path: String, state: SkillListing.State)?, at path: String
  ) -> SkillListing.State? {
    cached.flatMap { $0.path.utf8.elementsEqual(path.utf8) ? $0.state : nil }
  }
}
