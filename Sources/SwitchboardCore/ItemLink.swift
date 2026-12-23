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

  public var source: String
  public var itemId: String
  /// The MCP endpoint at the start. No later step of the link goes to another one.
  public var server: String
  /// The PostHog project of a Self-driving link. It is nil for every other source.
  public var project: Int?
  public var session: String?
  public var state: State
  /// The PR URLs that the tracker has.
  public var sentPRs: [String] = []
  /// The PR of the removed session, which sbd sends before the end.
  public var finalPR: String?
  /// The tracker's id of the link, or nil until the tracker answers the start.
  public var token: String?
  /// When sbd wrote the `starting` record, by sbd's clock in ms. Nil reads as long ago.
  public var createdMs: Int64?

  public init(source: String, itemId: String, server: String, state: State, createdMs: Int64?) {
    self.source = source
    self.itemId = itemId
    self.server = server
    self.state = state
    self.createdMs = createdMs
  }

  /// Whether sbd still has to send the PR to the tracker. sbd sends only a github.com PR.
  public func needsSending(_ pr: String) -> Bool { SelfDriving.isAttachablePR(pr) && !sentPRs.contains(pr) }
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
