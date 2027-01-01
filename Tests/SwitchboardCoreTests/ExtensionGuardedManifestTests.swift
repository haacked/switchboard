import Foundation
import Testing

@testable import SwitchboardCore

private func decode(_ json: JSON) throws -> ExtensionManifest { try ExtensionManifest(text: json.text) }

private func permissions(_ json: JSON) throws -> ExtensionPermissions { try decode(json).permissions }

private let token: JSON = "{link.token}"

/// The events whose every call has to name the claim.
private let laterEvents = ["pullRequest", "endWithPullRequest", "endMerged", "endWithoutPullRequest"]

/// Manifests whose link is guarded.
enum GuardedSamples {
  static let claimPath: [ManifestStep] = ["detail", "holder", "claim"]
  static let ours: [ManifestStep] = ["detail", "holder", "ours"]
  static let guarded: [ManifestStep] = ["link", "guarded"]
  static let refusals: [ManifestStep] = ["link", "refusals"]

  /// The places of the calls about a PR and the end. `pullRequest` has two.
  static let laterCalls: [[ManifestStep]] = laterEvents.flatMap { event -> [[ManifestStep]] in
    let count = HolderSamples.linked["link"]?[event]?.array?.count ?? 0
    return (0..<count).map { ["link", .key(event), .index($0)] }
  }

  /// Every call of `full` that can name the claim names it, and the link isn't guarded.
  static let unguarded = laterCalls.reduce(HolderSamples.linked) {
    $0.replacing($1 + ["args", "claim"], with: token)
  }

  static let full = unguarded.replacing(guarded, with: true)

  static let withRefusals = full.replacing(refusals, with: ["missing the required scope"])
}

/// What `link.guarded` needs from the rest of a manifest, and what its approval covers.
@Suite struct ExtensionGuardedManifestTests {
  private typealias Samples = GuardedSamples

  // MARK: Accepted manifests

  static let accepted: [ManifestChange] = [
    .init("a takeover with its own calls", ["version"], "3.0.0", in: GuardedSamples.full),
    .init("no takeover", ["link", "takeover"], nil, in: GuardedSamples.full),
    .init("no calls for a PR", ["link", "pullRequest"], nil, in: GuardedSamples.full),
    .init("no calls for a merged PR", ["link", "endMerged"], nil, in: GuardedSamples.full),
    .init(
      "the claim inside a longer text", ["link", "endMerged", 0, "args", "claim"], "claim {link.token}",
      in: GuardedSamples.full),
    .init(
      "the claim deep in the arguments", ["link", "endMerged", 0, "args"],
      ["key": "{item.id}", "deep": [["claim": "{link.token}"]]], in: GuardedSamples.full),
    .init(
      "a text that means a refusal", GuardedSamples.refusals, ["missing the required scope"], in: GuardedSamples.full),
    .init(
      "two texts that mean a refusal", GuardedSamples.refusals, ["missing scope", "read-only"], in: GuardedSamples.full),
    .init("guarded false", GuardedSamples.guarded, false, in: HolderSamples.linked),
  ]

  @Test(arguments: accepted)
  func aGuardedLinkWithEveryPartIsAccepted(_ change: ManifestChange) throws {
    #expect(try decode(change.manifest()).link != nil)
  }

  // MARK: Refused manifests

  /// A guarded link without any call that names the claim, so only its own rule can refuse a missing `startToken`.
  private static let startOnly: JSON = GuardedSamples.full.replacing(
    ["link"], with: ["guarded": true, "startToken": "$.claim.id", "start": [["tool": "take_ticket"]]])

  private static let withoutTheClaimInACall = GuardedSamples.full.replacing(
    ["link", "takeover", 0, "args", "claim"], with: nil)

  static let missingParts: [ManifestChange] = [
    .init("no start token", ["link", "startToken"], nil, names: ["startToken"], in: startOnly),
    .init("no claim of a holder", GuardedSamples.claimPath, nil, names: ["holder.claim"], in: withoutTheClaimInACall),
    .init(
      "no claim of a holder and no ours", GuardedSamples.claimPath, nil, names: ["holder.claim"],
      in: withoutTheClaimInACall.replacing(GuardedSamples.ours, with: nil)),
    .init("no ours", GuardedSamples.ours, nil, names: ["holder.ours"], in: GuardedSamples.full),
    .init("no you", ["detail", "holder", "you"], nil, names: ["holder.you"], in: GuardedSamples.full),
    .init("only a takeover", ["link", "start"], nil, names: ["link.start"], in: GuardedSamples.full),
    .init(
      "no end without a PR", ["link", "endWithoutPullRequest"], nil, names: ["link.endWithoutPullRequest"],
      in: GuardedSamples.full),
    .init(
      "no end with a PR", ["link", "endWithPullRequest"], nil, names: ["link.endWithPullRequest"],
      in: GuardedSamples.full),
    .init(
      "a takeover without the holder's claim", ["link", "takeover", 0, "args", "claim"], nil,
      names: ["link.takeover[0]", "{holder.claim}"], in: GuardedSamples.full),
    .init(
      "refusals without guarded", GuardedSamples.refusals, ["missing scope"], names: ["link.refusals"],
      in: GuardedSamples.unguarded),
    .init("no holder", ["detail", "holder"], nil, names: ["holder"], in: startOnly),
    .init("no detail", ["detail"], nil, names: ["holder"], in: startOnly),
  ]

  /// Each call is checked by itself, because one call without the claim could change someone else's item.
  static let callsWithoutTheClaim: [ManifestChange] = GuardedSamples.laterCalls.map { call in
    let place = call.map { step in
      switch step {
      case .key(let key): key
      case .index(let index): "[\(index)]"
      }
    }.joined(separator: ".").replacingOccurrences(of: ".[", with: "[")
    return ManifestChange(
      "\(place) without the claim", call + ["args", "claim"], nil, names: [place, "{link.token}"],
      in: GuardedSamples.full)
  }

  static let badValues: [ManifestChange] =
    (["yes", "true", 1, 0, .null, [], [:]] as [JSON]).map {
      ManifestChange(
        "guarded as \($0.text)", GuardedSamples.guarded, $0, names: ["guarded"], in: GuardedSamples.unguarded)
    }
    + ([
      // Every error holds the empty text, so sbd would drop the record of a claim that it may have.
      [""], ["missing scope", ""], [" "],
      "missing the required scope", [7], .null, [:],
    ] as [JSON]).map {
      ManifestChange(
        "refusals as \($0.text)", GuardedSamples.refusals, $0, names: ["refusals"], in: GuardedSamples.full)
    }

  @Test(arguments: missingParts + callsWithoutTheClaim + badValues)
  func aGuardedLinkThatSbdCannotGuardIsRefusedByName(_ change: ManifestChange) throws {
    let json = try change.manifest()

    let error = #expect(throws: APIError.self) { _ = try decode(json) }

    let message = error?.description ?? "accepted"
    for text in change.named { #expect(message.contains(text), "\(message)") }
  }

  /// The same calls are good in a link without `guarded`.
  @Test(arguments: callsWithoutTheClaim)
  func aLinkWithoutGuardedNeedsNoClaimInItsCalls(_ change: ManifestChange) throws {
    let json = try change.manifest().replacing(GuardedSamples.guarded, with: nil)

    #expect(try decode(json).link != nil)
  }

  /// The calls of a start name no claim that they replace, so the server couldn't refuse a takeover that comes too late.
  @Test func aGuardedLinkTakesAnItemOverOnlyWithItsOwnCalls() throws {
    func takesOver(_ json: JSON) throws -> Bool { try decode(json).takesOver }
    let withoutTakeover = { (json: JSON) in json.replacing(["link", "takeover"], with: nil) }

    #expect(try takesOver(Samples.full))
    #expect(try !takesOver(withoutTakeover(Samples.full)))
    #expect(try takesOver(withoutTakeover(Samples.unguarded)))
    #expect(try !permissions(withoutTakeover(Samples.full)).lines.contains { $0.contains("you take one over") })
    #expect(try permissions(withoutTakeover(Samples.unguarded)).lines.contains { $0.contains("you take one over") })
  }

  // MARK: Who holds the item

  private static let me = "0a1b2c3d-0000-4000-8000-00000000000a"
  private static let sbds: JSON = ["claim_id": "c-1", "kind": "agent", "agent": "Switchboard"]

  private func claim(_ answer: JSON, _ json: JSON = Samples.full) throws -> ItemClaim? {
    try decode(json).claim(on: "T-12", in: answer, values: ["setting.\(HolderSamples.setting)": .init(Self.me)])
  }

  private func claim(of assignee: JSON?) throws -> ItemClaim? {
    try claim(JSON.object(["key": "T-12", "summary": "Fix the door"]).replacing(["assignee"], with: assignee))
  }

  /// What an answer has at the claim's path.
  enum ClaimId: String, CaseIterable, Sendable {
    case recorded, another, unusable, unreadable, missing

    var json: JSON {
      switch self {
      case .recorded: "c-1"
      case .another: "c-2"
      case .unusable: " c-1"
      case .unreadable: ["c-1"]
      case .missing: .null
      }
    }
  }

  enum Person: String, CaseIterable, Sendable { case you, another, unknown }

  /// One answer that names a holder.
  struct Answer: CustomStringConvertible, Sendable {
    var id: ClaimId
    var isOurs: Bool
    var person: Person
    var whenHolds: Bool

    var description: String {
      "\(id) id, \(isOurs ? "ours" : "not ours"), \(person), when \(whenHolds ? "holds" : "doesn't hold")"
    }

    static let all = ClaimId.allCases.flatMap { id in
      [true, false].flatMap { isOurs in
        Person.allCases.flatMap { person in
          [true, false].map { Answer(id: id, isOurs: isOurs, person: person, whenHolds: $0) }
        }
      }
    }

    var json: JSON {
      var assignee: [String: JSON] = [
        "claim_id": id.json, "kind": "agent", "agent": isOurs ? "Switchboard" : "Acme Desk", "user": ["email": "x"],
      ]
      switch person {
      case .you: assignee["responsible_user"] = ["uuid": .string(me)]
      case .another: assignee["responsible_user"] = ["uuid": "0a1b2c3d-0000-4000-8000-00000000000b"]
      case .unknown: break
      }
      return ["key": "T-12", "assignee": .object(assignee), "state": whenHolds ? "TAKEN" : "REVIEW"]
    }

    /// What sbd does at the start, within 10 minutes of it, and later, for a record without a token.
    var withoutToken: [String] {
      switch (id, isOurs, person, whenHolds) {
      case (.missing, _, _, false): ["keep", "keep", "drop"]
      case (_, _, .another, _), (_, false, _, _): ["drop", "keep", "drop"]
      case (.recorded, true, _, _): ["end c-1", "end c-1", "end c-1"]
      case (.another, true, _, _): ["end c-2", "end c-2", "end c-2"]
      case (_, true, _, _): ["keep", "keep", "keep"]
      }
    }

    /// The same for a record with the token `c-1`, which no time changes.
    var withToken: String {
      switch (id, isOurs, whenHolds) {
      case (.recorded, _, _): "end c-1"
      case (.another, _, _): "drop"
      case (.unusable, let isOurs, _): isOurs ? "keep" : "drop"
      case (.unreadable, _, _): "keep"
      case (.missing, let isOurs, let whenHolds): isOurs && whenHolds ? "keep" : "drop"
      }
    }
  }

  private static func decision(_ claim: ItemClaim?, token: String?, takenFrom: String? = nil) -> [String] {
    var link = ItemLink(source: "acme.tickets", itemId: "T-12", server: "", state: .starting, createdMs: nil)
    link.token = token
    link.takenFrom = takenFrom
    let moments: [ItemClaim.Moment] = [.start, .later(canLand: true), .later(canLand: false)]
    return moments.map {
      switch link.verdict(on: claim, $0) {
      case .sbds(let id): "end \(id)"
      case .notSbds: "drop"
      case .unclear: "keep"
      }
    }
  }

  private static let withWhen = Samples.full.replacing(
    ["detail", "holder", "when"], with: ["path": "$.state", "equals": "TAKEN"])

  @Test(arguments: Answer.all)
  func sbdEndsKeepsOrDropsEachClaim(_ answer: Answer) throws {
    let claim = try claim(answer.json, Self.withWhen)

    #expect(Self.decision(claim, token: nil) == answer.withoutToken, "\(answer)")
    #expect(Self.decision(claim, token: "c-1") == Array(repeating: answer.withToken, count: 3), "\(answer)")
  }

  @Test func aTakeoverNeverEndsTheClaimThatItReplaces() throws {
    for answer in Answer.all where answer.id == .recorded {
      let claim = try claim(answer.json, Self.withWhen)
      #expect(Self.decision(claim, token: nil, takenFrom: "c-1") == ["keep", "keep", "drop"], "\(answer)")
    }
  }

  @Test func aFreeItemDropsARecordedClaimAtOnceAndAnotherOneLater() throws {
    for assignee in [nil, .null] as [JSON?] {
      let claim = try claim(of: assignee)
      #expect(claim == .free)
      #expect(Self.decision(claim, token: nil) == ["keep", "keep", "drop"])
      #expect(Self.decision(claim, token: "c-1") == ["drop", "drop", "drop"])
    }
  }

  @Test func anAnswerWithoutAHolderDecidesNothing() {
    for token in [nil, "c-1"] { #expect(Self.decision(nil, token: token) == ["keep", "keep", "keep"]) }
  }

  @Test func aPlainNameHoldsNoneOfSbdsClaims() throws {
    let claim = try claim(of: "Ana Reed")

    #expect(Self.decision(claim, token: nil) == ["drop", "keep", "drop"])
    #expect(Self.decision(claim, token: "c-1") == ["drop", "drop", "drop"])
  }

  /// The claim can be in a list that the path doesn't expect.
  @Test func aClaimThatAListHidesDecidesNothing() throws {
    let json = Samples.full.replacing(["detail", "holder", "name"], with: "$.owner")
    let answer: JSON = ["key": "T-12", "owner": "Ana Reed", "assignee": [Self.sbds]]
    let claim = try claim(answer, json)

    for token in [nil, "c-1"] { #expect(Self.decision(claim, token: token) == ["keep", "keep", "keep"]) }
  }

  /// The recorded id decides also when the parts that say `ours` can't be read.
  @Test func aClaimWhoseOursIsUnreadableIsSbdsOnlyByItsToken() throws {
    let claim = try claim(of: Self.sbds.replacing(["kind"], with: ["agent"]))

    #expect(Self.decision(claim, token: nil) == ["keep", "keep", "keep"])
    #expect(Self.decision(claim, token: "c-1") == ["end c-1", "end c-1", "end c-1"])
    #expect(Self.decision(claim, token: "c-2") == ["drop", "drop", "drop"])
  }

  /// sbd drops its record when the item is free, so an answer that only lacks the claim isn't enough.
  @Test func anAnswerThatDoesNotSayWhoHoldsTheItemGivesNoClaim() throws {
    let unclear: [JSON] = [
      .null, "Done.", [:], ["summary": "Fix the door"], ["key": "T-13", "assignee": Self.sbds],
      ["key": "T-12", "assignee": [Self.sbds]],
    ]
    for answer in unclear {
      #expect(try claim(answer) == nil, "\(answer.text)")
    }
    // A manifest that doesn't say how sbd knows its claim.
    let answer: JSON = ["key": "T-12", "assignee": Self.sbds]
    #expect(try claim(answer, HolderSamples.linked.replacing(Samples.ours, with: nil)) == nil)
  }

  // MARK: The approval

  static let approvalChanges: [ManifestChange] = [
    .init("a guarded link", GuardedSamples.guarded, true, in: GuardedSamples.unguarded),
    .init("a link that is no longer guarded", GuardedSamples.guarded, nil, in: GuardedSamples.full),
    .init("a new refusal", GuardedSamples.refusals, ["missing scope"], in: GuardedSamples.full),
    .init("another refusal", GuardedSamples.refusals, ["read-only"], in: GuardedSamples.withRefusals),
    .init("one more refusal", GuardedSamples.refusals + [1], "read-only", in: GuardedSamples.withRefusals),
    .init("no refusals", GuardedSamples.refusals, nil, in: GuardedSamples.withRefusals),
  ]

  @Test(arguments: approvalChanges)
  func theHashCoversHowALinkIsGuarded(_ change: ManifestChange) throws {
    #expect(try permissions(change.manifest()).hash != permissions(change.base).hash)
  }

  /// The approval sheet has to show what makes it ask again.
  @Test(arguments: approvalChanges)
  func theApprovalMarksARowForTheChange(_ change: ManifestChange) throws {
    let (old, new) = (try permissions(change.base), try permissions(change.manifest()))

    #expect(new.changes(from: old).contains { $0.mark != .same })
  }

  @Test func theLinesShowEachTextThatMeansARefusal() throws {
    let lines = try permissions(GuardedSamples.withRefusals).lines

    #expect(lines.contains { $0.contains("missing the required scope") }, "\(lines)")
  }

  @Test func guardedFalseKeepsTheHash() throws {
    let json = GuardedSamples.unguarded.replacing(GuardedSamples.guarded, with: false)

    #expect(try permissions(json).hash == permissions(GuardedSamples.unguarded).hash)
  }

  @Test(arguments: [GuardedSamples.full, GuardedSamples.withRefusals])
  func anApprovalOfAGuardedLinkKeepsItsHashThroughJSON(_ json: JSON) throws {
    let permissions = try permissions(json)

    let read = try JSONCoding.convert(permissions, to: ExtensionPermissions.self)

    #expect(read == permissions)
    #expect(read.hash == permissions.hash)
  }
}
