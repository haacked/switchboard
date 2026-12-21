import Foundation
import SwitchboardCore

extension Service {
  /// How long `slash-commands` waits for its reads. A host with many skills needs one command for each skill's file,
  /// so this is longer than `Config.hostReadSeconds`. It stays below the 60 s that `sb slash` waits.
  static let slashReadSeconds = 50.0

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
    let limit = HostReadLimit(seconds: Service.slashReadSeconds)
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
      let listing = skillListing(id, findTranscript: findTranscript, cached: cached)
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
  func skillListing(
    _ id: String, findTranscript: () -> (any Conversation)?, cached: (path: String, state: SkillListing.State)?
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
    // A failed read drops the entry, so that the next request reads the transcript from the end again.
    queue.sync {
      if entries[id] != nil { slashListings[id] = read ? (path, state) : nil }
    }
    return state.commands
  }
}
