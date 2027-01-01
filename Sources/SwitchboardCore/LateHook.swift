import Foundation

extension Event {
  public static let raisedFromKey = "host_t"

  /// The kind under which sbd records a host's hook that belongs to an earlier turn than the newest prompt, with the
  /// hook's payload in `hook`. The reducer reads some fields, such as `permission_mode`, from an event of any kind, so
  /// the payload's fields are not at the top level.
  public static let lateHook = "late-hook"

  /// When claude ran the hook, on sbd's clock. `t` is later for an event of a host that arrived after later ones.
  public var ranAt: Int64 { data[Event.raisedFromKey]?.int.map(Int64.init) ?? t }

  /// The hook that a `lateHook` event holds, under the hook's own kind, or nil for an event of another kind. It is
  /// always a hook of the main session. Only the outer event has the right `ranAt`.
  public var late: Event? {
    guard kind == Event.lateHook, let hook = data["hook"], let kind = HostHook.kind(hook) else { return nil }
    return Event(id: id, session: session, t: t, kind: kind, data: hook)
  }

  /// The text of the prompt that a `lateHook` event holds, or nil.
  public var latePrompt: String? { late.flatMap { $0.kind == "UserPromptSubmit" ? $0.data["prompt"]?.string : nil } }
}

extension SessionFacts {
  /// Applies what a late hook says about its own message or its own call. The newer turn's state stays as it is, so
  /// every other kind of hook changes nothing. `ranAt` is the outer event's.
  mutating func applyLate(_ hook: Event, ranAt: Int64) {
    switch hook.kind {
    case "UserPromptSubmit":
      let prompt = hook.data["prompt"]?.string ?? ""
      // This takes the prompt's text from `sbdMessages`. A later prompt of the user with that text then counts as theirs.
      _ = isUserPrompt(hook)
      changeInterventions { $0.applyLatePrompt(prompt, at: hook.t) }
      applyLinks(hook)
      endClarifying(byLatePrompt: prompt, ranAt: ranAt)
    case "PostToolUse", "PostToolUseFailure":
      applyArtifact(hook)
      applyLinks(hook)
      applyOpenCalls(hook)
      // The hook names its own call, so only the running tool with that id ended.
      if let id = hook.data["tool_use_id"]?.string, runningTool?.id == id { runningTool = nil }
    default:
      break
    }
  }
}
