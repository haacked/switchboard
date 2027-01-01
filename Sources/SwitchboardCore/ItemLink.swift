import Foundation

/// sbd's record of a work item that it took in the item's tracker for a session. The record stays until the tracker
/// has taken the end of the session's work or no longer has the item under sbd's name.
public struct ItemLink: Codable, Equatable, Sendable {
  public enum State: String, Codable, Sendable {
    /// sbd is about to send the start, or sent it and hasn't made the session.
    case starting
    /// A live session works on the item.
    case held
    /// sbd sends the end until the tracker takes it.
    case ending
  }

  /// How the session's work ended, which says what sbd tells the tracker.
  public enum End: String, Codable, Sendable {
    case withoutPullRequest, withPullRequest, merged
  }

  /// How far a step that takes several calls got.
  public struct Progress: Codable, Equatable, Sendable {
    /// The step, with the PR's URL for a step that sends one.
    public var step: String
    /// The SHA-256 of the step's calls. `done` counts calls of this list only.
    public var calls: String
    /// How many of the calls worked.
    public var done: Int
    /// Whether the last try of the next call has no known result.
    public var unsure: Bool

    public init(step: String, calls: String, done: Int = 0, unsure: Bool = false) {
      self.step = step
      self.calls = calls
      self.done = done
      self.unsure = unsure
    }
  }

  public var source: String
  public var itemId: String
  /// The MCP endpoint at the start. No later step of the link goes to another one.
  public var server: String
  /// The PostHog project of a Self-driving link. It is nil for every other source.
  public var project: Int?
  public var session: String?
  public var state: State
  /// The PR URLs that sbd doesn't send again: the ones that the tracker has, the ones that sbd skipped because the
  /// manifest has no call or no value for them, and one that the tracker refused while the link was ending.
  public var sentPRs: [String] = []
  /// The PR of the removed session, which sbd sends before the end.
  public var finalPR: String?
  /// The tracker's id of the link, or nil until the tracker answers the start.
  public var token: String?
  /// When sbd wrote the `starting` record, by sbd's clock in ms. Nil reads as long ago.
  public var createdMs: Int64?

  // A Self-driving link has none of the fields below in the store.

  /// The values of the placeholders at the start: the item's, the session's planned name and branch, and the settings
  /// that aren't secret. The item can leave its list later, and a setting can change.
  public var values: [String: String]?
  /// How the item read after the last start call that worked, or nil when sbd doesn't know.
  public var mark: String?
  /// How far the current step got, so a retry goes on after the calls that worked.
  public var progress: Progress?
  /// Whether a start call worked, so the item is taken in the tracker.
  public var took: Bool?
  /// What an `ending` link tells the tracker.
  public var end: End?
  /// true when the tracker refuses a call with the token of a claim that no longer holds the item, and nil otherwise.
  /// sbd sets it at the start, so an update of the manifest doesn't change how sbd ends the claim.
  public var guarded: Bool?
  /// The id of the claim that the takeover of a guarded link replaces. That claim is never sbd's to end.
  public var takenFrom: String?
  /// The headers that the start sent with every call, filled in from `server.headers`. Every later call of the link
  /// sends them, whatever the manifest says then. It is empty for a start without headers. It is nil in a record from
  /// before sbd saved them, and the calls of such a link get the manifest's headers of now. It holds no secret: the
  /// manifest's reader refuses a header that names a secret setting, and sbd adds the credential's header only when it
  /// sends.
  public var headers: [String: String]?
  /// The headers that the start added to each read, filled in from `server.readHeaders`. It is nil when `headers` is.
  public var readHeaders: [String: String]?

  public init(source: String, itemId: String, server: String, state: State, createdMs: Int64?) {
    self.source = source
    self.itemId = itemId
    self.server = server
    self.state = state
    self.createdMs = createdMs
  }

  public var isGuarded: Bool { guarded == true }

  /// The headers of the start for a read or a write, or nil for a record that has none saved.
  public func savedHeaders(isRead: Bool) -> [String: String]? {
    headers.map { isRead ? $0.merging(readHeaders ?? [:]) { $1 } : $0 }
  }

  /// The PR of the session as far as sbd knows: the last one it had, else the last one in `sentPRs`.
  public var lastPR: String? { finalPR ?? sentPRs.last }

  /// Marks the link as ending. `pr` is the session's PR as sbd last saw it.
  public mutating func finish(with pr: PullRequest?) {
    state = .ending
    finalPR = pr?.url
    end = pr?.state == .merged ? .merged : lastPR == nil ? .withoutPullRequest : .withPullRequest
  }

  /// Whether sbd still has to send the PR to the tracker. sbd sends only a github.com PR.
  public func needsSending(_ pr: String) -> Bool { GitHubRef.isPullURL(pr) && !sentPRs.contains(pr) }
}

extension ItemLink {
  init(_ claim: SelfDrivingClaim) {
    let state: State =
      switch claim.state {
      case .claiming: .starting
      case .held: .held
      case .releasing: .ending
      }
    self.init(
      source: SelfDriving.sourceId, itemId: claim.reportId, server: claim.url, state: state, createdMs: claim.createdMs)
    project = claim.projectId
    session = claim.session
    sentPRs = claim.attachedPRs
    finalPR = claim.finalPR
    token = claim.claimId
  }
}

extension SelfDrivingClaim {
  /// Throws for a link that a claim can't hold: one of another source, or one without a project.
  init(_ link: ItemLink) throws {
    guard link.source == SelfDriving.sourceId, let project = link.project else {
      throw APIError("the link of \(link.source) \(link.itemId) is no PostHog claim")
    }
    let state: State =
      switch link.state {
      case .starting: .claiming
      case .held: .held
      case .ending: .releasing
      }
    self.init(
      reportId: link.itemId, projectId: project, url: link.server, claimId: link.token, session: link.session,
      attachedPRs: link.sentPRs, state: state, finalPR: link.finalPR, createdMs: link.createdMs)
  }
}
