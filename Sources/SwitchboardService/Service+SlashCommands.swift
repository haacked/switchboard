import Foundation
import SwitchboardCore

extension Service {
  /// The `slash-commands` request: the commands that the user can type in
  /// the session's claude. It reads the transcript and the folders off the
  /// state queue. A repeat request on the same transcript reads only the
  /// lines added since the last one. For a Manager conversation or the
  /// operator, each row carries the label of the hook's decision, and the
  /// rows include the plugin skills that only the user can call. It fails
  /// when the reads take longer than `slashReadSeconds`.
  func slashCommands(_ args: JSON) throws -> JSON {
    guard try queue.sync(execute: { supports(.slashCommands, entries[try lookup(args)]!.session) }) else {
      return ["commands": [], "listing": false]
    }
    let limit = HostReadLimit(seconds: slashReadSeconds)
    let (id, findTranscript, account, cwd, machine, cached, decide) = try queue.sync {
      () -> (
        String, () -> (any Conversation)?, String?, String, any Machine, (path: String, state: SkillListing.State)?,
        SkillDecider?
      ) in
      let id = try lookup(args)
      let session = entries[id]!.session
      // Until a host answers, its folder is unknown. The scan then reads only the cwd.
      let account = try? conversationAccount(of: session)
      return (
        id, transcriptFinder(id, within: limit), account, session.cwd, limit.gate(try site(of: id).machine),
        slashListings[id], managerSkillDecider(id)
      )
    }
    let read = try limit.run("the read of \(id)'s commands") { [self] () -> (commands: [SlashCommand], listed: Bool) in
      let listing = skillListing(id, findTranscript: findTranscript, cached: cached, within: limit)
      // Claude Code's listing leaves out a skill that the model can't call. So the gate's plugin skills come from a
      // scan.
      var scanned = SkillFolders.scan(account: account, cwd: cwd, on: machine)
      if decide != nil, let account {
        scanned += SkillCatalog.pluginSkills(account: account, cwd: cwd, listing: listing, machine: machine)
      }
      var commands = SlashCommands.merge(
        listing: listing, scanned: scanned,
        overrides: SkillFolders.overrides(account: account, on: machine))
      if let decide {
        for i in commands.indices { commands[i].label = decide(commands[i].name).label }
      }
      return (commands, listing != nil)
    }
    return ["commands": try JSON(encoding: read.commands), "listing": .bool(read.listed)]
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
  func skillListing(
    _ id: String, findTranscript: () -> (any Conversation)?, cached: (path: String, state: SkillListing.State)?,
    within limit: HostReadLimit? = nil
  ) -> [SlashCommand]? {
    dispatchPrecondition(condition: .notOnQueue(queue))
    guard let transcript = findTranscript() else { return nil }
    let path = transcript.path
    var state = SkillListing.State()
    let read: Bool
    if let cached, cached.path == path {
      state = cached.state
      read = transcript.skillListing(from: state.offset, into: &state)
    } else {
      read = transcript.skillListing(from: nil, into: &state)
    }
    // Only a read that started over leaves an offset below the one it started from.
    let outgrown = cached.map { $0.path == path && state.offset < $0.state.offset } ?? false
    queue.sync {
      guard entries[id] != nil else { return }
      if read, limit?.hasPassed != true {
        slashListings[id] = (path, state)
      } else if outgrown, let saved = slashListings[id], saved.path == path, saved.state == cached?.state {
        slashListings[id] = nil
      }
    }
    return state.commands
  }
}
