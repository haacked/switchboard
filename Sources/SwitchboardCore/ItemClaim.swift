import Foundation

/// Who holds an item, as an answer of the server says it for a guarded link.
public enum ItemClaim: Equatable, Sendable {
  case free
  case held(Holding)

  public struct Holding: Equatable, Sendable {
    public var holder: WorkItemHolder
    /// Whether a Switchboard made the claim, by `detail.holder.ours`. nil when the answer has something else where that
    /// decides.
    public var isOurs: Bool?
    /// Whether the holder is the user, by `detail.holder.you`. nil when the setting or the answer has no id.
    public var isYou: Bool?

    public init(holder: WorkItemHolder, isOurs: Bool?, isYou: Bool?) {
      self.holder = holder
      self.isOurs = isOurs
      self.isYou = isYou
    }
  }

  /// When sbd reads who holds the item.
  public enum Moment: Equatable, Sendable {
    /// In the answer of the start, or in a read right after the server's error.
    case start
    /// Later. `canLand` says whether a claim that sbd sent can still land.
    case later(canLand: Bool)
  }

  /// What the claim means for a link.
  public enum Verdict: Equatable, Sendable {
    /// The claim with this id is sbd's, so sbd may end it.
    case sbds(id: String)
    /// sbd holds nothing, so the record goes and sbd ends nothing. `holder` has the item.
    case notSbds(holder: WorkItemHolder?)
    /// The record stays, and sbd ends nothing.
    case unclear(String)
  }
}

extension ItemLink {
  /// Decides whose the claim is. `claim` is nil for an answer that doesn't say who holds the item. With a token, only the
  /// token decides. Without one, a claim that meets `ours` is sbd's unless it is another person's, or the one that a
  /// takeover replaces.
  public func verdict(on claim: ItemClaim?, _ moment: ItemClaim.Moment) -> ItemClaim.Verdict {
    guard let claim else { return .unclear("the answer doesn't say who holds the item") }
    let held: ItemClaim.Holding? = if case .held(let held) = claim { held } else { nil }
    let id = held?.holder.claimId
    let usable = id.flatMap { WorkItems.validId($0) ? $0 : nil }
    if let token {
      guard let held else { return .notSbds(holder: nil) }
      if id == token { return .sbds(id: token) }
      if held.holder.claimIsUnusable == true || (held.isOurs != false && usable == nil) {
        return .unclear("the answer holds a claim without an id that sbd can use")
      }
      return .notSbds(holder: held.holder)
    }
    let notYet = ItemClaim.Verdict.unclear("the item shows no claim of sbd's, and sbd's claim may still land")
    guard let held else { return moment == .later(canLand: false) ? .notSbds(holder: nil) : notYet }
    let isNotSbds: ItemClaim.Verdict =
      moment == .later(canLand: true) ? notYet : .notSbds(holder: held.holder)
    if let id, id == takenFrom {
      return moment == .start ? .unclear("the answer still names the claim that sbd takes over") : isNotSbds
    }
    if held.isYou == false { return isNotSbds }
    switch held.isOurs {
    case false?: return isNotSbds
    case nil: return .unclear("the answer doesn't say whether the claim is sbd's")
    case true?:
      return usable.map { .sbds(id: $0) } ?? .unclear("the answer names sbd's claim without an id that sbd can use")
    }
  }
}
