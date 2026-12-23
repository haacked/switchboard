import Foundation

/// What a session asked sbd to do to it once its turn ends: pause it or remove it. Neither can happen during the
/// turn, because each stops the claude that asked. The session works as usual until then.
public struct TurnEndAction: Codable, Equatable, Sendable {
  /// A removal of the session and its worktree, with the branches that the request named.
  public struct SelfRemoval: Codable, Equatable, Sendable {
    public var branch: Bool
    public var remoteBranch: Bool
    /// The session's `SessionFacts.outsidePrompts` when it asked. A prompt since then cancels the removal.
    public var prompts: Int

    public init(branch: Bool, remoteBranch: Bool, prompts: Int) {
      self.branch = branch
      self.remoteBranch = remoteBranch
      self.prompts = prompts
    }
  }

  /// When the session asked, in ms since the epoch.
  public private(set) var requested: Int64
  public private(set) var pause: Pause?
  public private(set) var removal: SelfRemoval?

  private init(requested: Int64, pause: Pause? = nil, removal: SelfRemoval? = nil) {
    self.requested = requested
    self.pause = pause
    self.removal = removal
  }

  public static func pause(_ pause: Pause, requested: Int64) -> TurnEndAction {
    TurnEndAction(requested: requested, pause: pause)
  }

  public static func removal(_ removal: SelfRemoval, requested: Int64) -> TurnEndAction {
    TurnEndAction(requested: requested, removal: removal)
  }

  enum CodingKeys: String, CodingKey { case requested, pause, removal }

  /// It never throws, because a session whose row doesn't decode stops sbd from loading every session. A value that
  /// this version can't read, or one that holds both actions, decodes to no action.
  public init(from decoder: Decoder) {
    self.init(requested: 0)
    guard let c = try? decoder.container(keyedBy: CodingKeys.self),
      let requested = try? c.decode(Int64.self, forKey: .requested)
    else { return }
    let pause = try? c.decode(Pause.self, forKey: .pause)
    let removal = try? c.decode(SelfRemoval.self, forKey: .removal)
    guard c.contains(.pause) != c.contains(.removal) else { return }
    self.init(requested: requested, pause: pause, removal: removal)
  }

  public var isEmpty: Bool { pause == nil && removal == nil }

  /// "pauses itself: <reason>; resumes when <condition>", or "removes itself and its worktree", with the branches
  /// that go too.
  public var line: String {
    if let pause { return "pauses itself\(pause.detail)" }
    guard let removal else { return "" }
    var parts = ["itself", "its worktree"]
    if removal.branch { parts.append("its branch") }
    if removal.remoteBranch { parts.append("its remote branch") }
    return "removes " + englishList(parts)
  }
}

extension GroupPauseMember {
  /// The pause that the session asked for and that starts when its turn ends.
  public var pendingPause: Pause? { atTurnEnd?.value.pause }
}

extension Session {
  /// Why sbd holds the session's messages, or nil: a pause, or one that starts when the turn ends. `Pause.blocker`
  /// covers only the first, because the tick stops claude for it.
  public var messageHold: String? {
    Pause.blocker(self) ?? pendingPause.map { _ in "the session pauses when its turn ends" }
  }

  /// `resolvableWaits`, then the condition of a pause that starts when the turn ends. sbd keeps that condition's id
  /// and data, but no resolver checks it yet.
  public var trackedWaits: [Wait] { resolvableWaits + [pendingPause?.until].compactMap { $0 } }
}
