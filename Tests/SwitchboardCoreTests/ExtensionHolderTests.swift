import Foundation
import Testing

@testable import SwitchboardCore

private func decode(_ json: JSON) throws -> ExtensionManifest { try ExtensionManifest(text: json.text) }

private func isOurs(_ manifest: ExtensionManifest, _ answer: JSON) -> Bool { manifest.isOurs(in: answer) }

/// Manifests whose `detail.holder` has every key.
enum HolderSamples {
  /// The key and the label share no word with the errors about a holder.
  static let setting = "myUserId"

  static let holder: JSON = [
    "name": [
      ["join": ["$.assignee.responsible_user.first_name", "$.assignee.responsible_user.last_name"], "with": " "],
      "$.assignee.responsible_user.email",
      ["join": ["$.assignee.user.first_name", "$.assignee.user.last_name"], "with": " "],
      "$.assignee.user.email", "$.assignee",
    ],
    "since": "$.assignee.claimed_at", "claim": "$.assignee.claim_id",
    "you": [
      "value": ["$.assignee.responsible_user.uuid", "$.assignee.user.uuid"], "equals": "{setting.myUserId}",
    ],
    "ours": [
      ["path": "$.assignee.kind", "equals": "agent"], ["path": "$.assignee.agent", "equals": "Switchboard"],
    ],
  ]

  /// The takeover's call names the claim.
  static let linked = ManifestSamples.linked.replacing(["detail", "holder"], with: holder)
    .replacing(
      ["settings", 3], with: ["key": .string(setting), "label": "Account", "type": "string", "optional": true]
    )
    .replacing(["link", "takeover", 0, "args", "claim"], with: "{holder.claim}")
}

private let me = "0a1b2c3d-0000-4000-8000-00000000000a"
private let other = "0a1b2c3d-0000-4000-8000-00000000000b"
private let since = "2026-12-01T09:00:00Z"

private func person(_ first: String, _ uuid: JSON = .string(other)) -> JSON {
  ["first_name": .string(first), "last_name": "Reed", "email": .string("\(first)@example.com"), "uuid": uuid]
}

private func claim(_ fields: [String: JSON]) -> JSON {
  .object(["claim_id": "c-1", "kind": "user", "claimed_at": .string(since)].merging(fields) { $1 })
}

private func answer(_ assignee: JSON?) -> JSON {
  JSON.object(["key": "T-12", "summary": "Fix the door", "state": "open"]).replacing(["assignee"], with: assignee)
}

@Suite struct ExtensionHolderTests {
  private func holder(
    _ assignee: JSON?, _ json: JSON = HolderSamples.linked, settings: [String: String] = [:]
  ) throws -> WorkItemHolder? {
    try decode(json).detail(id: "T-12", answer: answer(assignee), cached: nil, settings: settings).holder
  }

  // MARK: The claim

  static let assignees: [Named<JSON?>] = [
    Named("a person", claim(["user": person("Ana")])),
    Named("the person that an agent works for", claim(["responsible_user": person("Bo"), "user": person("Ana")])),
    Named("a person without a name", claim(["user": ["email": "ana@example.com", "uuid": .string(other)]])),
    Named(
      "an agent with a person",
      claim(["kind": "agent", "agent": "Switchboard", "responsible_user": person("Ana"), "user": .null])),
    Named("an agent without a person", claim(["kind": "agent", "agent": "Switchboard", "user": .null])),
    Named("another agent", claim(["kind": "agent", "agent": "Acme Desk", "responsible_user": person("Ana")])),
    Named("another case of the agent", claim(["kind": "agent", "agent": "switchboard", "user": .null])),
    Named("a person with the agent's name", claim(["kind": "user", "agent": "Switchboard", "user": person("Ana")])),
    Named("a claim without a person", claim(["user": .null])),
    Named("a claim without a time", claim(["user": person("Ana"), "claimed_at": .null])),
    Named("a person without a claim", claim(["claim_id": .null, "user": person("Ana")])),
    Named("a person with an empty claim id", claim(["claim_id": "", "user": person("Ana")])),
    Named(
      "an agent without a claim id",
      claim(["claim_id": .null, "kind": "agent", "agent": "Switchboard", "responsible_user": person("Ana")])),
    Named(
      "an agent without a claim id and a person",
      claim(["claim_id": .null, "kind": "agent", "agent": "Switchboard", "user": .null])),
    Named("the old text", "Ana Reed"), Named("an empty text", ""), Named("null", .null), Named("nothing", nil),
    Named("an empty object", [:]), Named("no claim id and no person", claim(["claim_id": .null, "user": .null])),
    Named("an empty claim id and no person", claim(["claim_id": "", "user": .null])),
  ]

  @Test(arguments: assignees)
  func aHolderIsWhatTheBuiltInTabReads(_ assignee: Named<JSON?>) throws {
    let builtIn = assignee.value.flatMap(ReportClaim.parse)

    let holder = try holder(assignee.value)

    #expect(holder?.name == builtIn.map { $0.person ?? ReportHolder.unnamed })
    #expect(holder?.since == builtIn?.claimedAt)
    #expect(holder?.claimId == builtIn?.claimId)
  }

  @Test(arguments: assignees)
  func aClaimIsSbdsWhereTheBuiltInTabSaysSo(_ assignee: Named<JSON?>) throws {
    let builtIn = assignee.value.flatMap(ReportClaim.parse)?.isSwitchboards ?? false

    #expect(try isOurs(decode(HolderSamples.linked), answer(assignee.value)) == builtIn)
  }

  @Test func aClaimWithoutANameIsHeldBySomeone() throws {
    let holder = try holder(claim(["user": .null]))

    #expect(holder == WorkItemHolder(name: "Someone", since: since, claimId: "c-1", youNeeds: "Account"))
  }

  /// An item with a claim that sbd can't read isn't free, also without a name.
  @Test(arguments: [(7, "7"), (["id": "c-1"], nil), (["c-1"], nil), (1e300, nil)] as [(JSON, String?)])
  func onlyAScalarIsAClaimId(_ id: JSON, _ expected: String?) throws {
    for user in [person("Ana"), .null] {
      let holder = try #require(try holder(claim(["claim_id": id, "user": user])))

      #expect(holder.claimId == expected)
      #expect(holder.claimIsUnusable == (expected == nil ? true : nil))
    }
  }

  @Test(arguments: [
    claim(["claim_id": "", "user": person("Ana")]), claim(["claim_id": .null, "user": person("Ana")]), "Ana Reed",
  ])
  func aHolderWithoutAClaimHasNoUnusableOne(_ assignee: JSON) throws {
    let holder = try #require(try holder(assignee))

    #expect(holder.claimId == nil)
    #expect(holder.claimIsUnusable == nil)
  }

  /// The answer's state is "open".
  @Test(arguments: [("open", true), ("doing", false)])
  func aClaimWithoutANameStillNeedsTheCondition(_ state: String, _ isHeld: Bool) throws {
    let json = HolderSamples.linked.replacing(
      ["detail", "holder", "when"], with: ["path": "$.state", "equals": .string(state)])

    #expect(try (holder(claim(["user": .null]), json) != nil) == isHeld)
  }

  @Test func withoutTheNewKeysAClaimIsNotRead() throws {
    let json = ManifestSamples.full.replacing(
      ["detail", "holder"], with: ["name": "$.assignee.user.email", "since": "$.assignee.claimed_at"])

    let named = try holder(claim(["user": person("Ana", .string(me))]), json, settings: [HolderSamples.setting: me])

    #expect(named == WorkItemHolder(name: "Ana@example.com", since: since))
    #expect(try holder(claim(["user": .null]), json) == nil)
    #expect(try !isOurs(decode(json), answer(claim(["kind": "agent", "agent": "Switchboard"]))))
  }

  // MARK: You

  struct Owner: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let assignee: JSON
    let setting: String?
    /// nil when sbd can't tell.
    let isYou: Bool?

    init(_ name: String, _ assignee: JSON, setting: String? = me, isYou: Bool?) {
      testDescription = name
      self.assignee = assignee
      self.setting = setting
      self.isYou = isYou
    }
  }

  static let owners: [Owner] = [
    .init("you", claim(["user": person("Ana", .string(me))]), isYou: true),
    .init("you in capitals", claim(["user": person("Ana", .string(me.uppercased()))]), isYou: true),
    .init("a setting in capitals", claim(["user": person("Ana", .string(me))]), setting: me.uppercased(), isYou: true),
    .init("your agent", claim(["responsible_user": person("Ana", .string(me)), "user": .null]), isYou: true),
    .init("another person", claim(["user": person("Ana")]), isYou: false),
    .init(
      "you after the person that counts",
      claim(["responsible_user": person("Bo"), "user": person("Ana", .string(me))]), isYou: false),
    .init("the start of your id", claim(["user": person("Ana", .string(String(me.dropLast())))]), isYou: false),
    .init("no setting", claim(["user": person("Ana", .string(me))]), setting: nil, isYou: nil),
    .init("no id", claim(["user": person("Ana", .null)]), isYou: nil),
    .init("an empty id", claim(["user": person("Ana", "")]), isYou: nil),
    .init("neither a setting nor an id", claim(["user": person("Ana", .null)]), setting: nil, isYou: nil),
    .init(
      "the setting's placeholder as the id", claim(["user": person("Ana", "{setting.myUserId}")]), setting: nil,
      isYou: nil),
    .init("the old text", "Ana Reed", isYou: nil),
    .init("the old text with your id", .string(me), isYou: nil),
  ]

  @Test(arguments: owners)
  func aHolderIsYouOnlyWithTheIdOfTheSetting(_ owner: Owner) throws {
    let settings = owner.setting.map { [HolderSamples.setting: $0] } ?? [:]

    let holder = try #require(try holder(owner.assignee, settings: settings))

    #expect(holder.isYou == (owner.isYou ?? false))
    #expect(holder.youNeeds == (owner.isYou == nil ? "Account" : nil))
  }

  /// The template stands where the answer has no id, so it says nothing about the holder.
  @Test(arguments: ["none", "{setting.myUserId}"])
  func aTemplateIsNoIdOfTheHolder(_ text: String) throws {
    let json = HolderSamples.linked.replacing(Self.you + ["value", 1], with: ["text": .string(text)])

    let holder = try holder(claim(["user": person("Ana")]), json, settings: [HolderSamples.setting: me])

    #expect(holder?.isYou == false)
    #expect(holder?.youNeeds == "Account")
  }

  @Test func theDefaultOfTheSettingCounts() throws {
    let manifest = try decode(HolderSamples.linked.replacing(["settings", 3, "default"], with: .string(me)))
    let answer = answer(claim(["user": person("Ana", .string(me))]))

    let detail = try manifest.detail(id: "T-12", answer: answer, cached: nil, settings: manifest.filled([:]))

    #expect(detail.holder?.isYou == true)
  }

  // MARK: Ours

  @Test func everyConditionOfOursHasToHold() throws {
    let manifest = try decode(
      HolderSamples.linked.replacing(["detail", "holder", "ours", 2], with: ["path": "$.phase", "equals": "1"]))
    let ours = answer(claim(["kind": "agent", "agent": "Switchboard"])).replacing(["phase"], with: 1)

    #expect(isOurs(manifest, ours))
    for (path, value) in [
      (["assignee", "kind"], "task"), (["assignee", "agent"], "Switchboard "), (["phase"], .null),
    ] as [([ManifestStep], JSON)] {
      #expect(!isOurs(manifest, ours.replacing(path, with: value)), "\(path)")
      #expect(!isOurs(manifest, ours.replacing(path, with: nil)), "\(path)")
    }
  }

  @Test(arguments: [" c-1", String(repeating: "c", count: 201)])
  func aClaimWithAnInvalidIdIsHeldButNotOurs(_ id: String) throws {
    let assignee = claim(["claim_id": .string(id), "kind": "agent", "agent": "Switchboard", "user": .null])

    #expect(try holder(assignee) != nil)
    #expect(try !isOurs(decode(HolderSamples.linked), answer(assignee)))
  }

  @Test func aClaimThatDoesNotMeetWhenIsNotOurs() throws {
    let ours = answer(claim(["kind": "agent", "agent": "Switchboard"]))
    let doing = HolderSamples.linked.replacing(
      ["detail", "holder", "when"], with: ["path": "$.state", "equals": "doing"])

    #expect(try isOurs(decode(HolderSamples.linked), ours))
    #expect(try !isOurs(decode(doing), ours))
  }

  // MARK: The mark

  private func mark(_ assignee: JSON?, _ json: JSON = HolderSamples.linked) throws -> String? {
    try decode(json).mark(id: "T-12", answer: answer(assignee))
  }

  @Test func aNewClaimWithTheSameNameAndTimeHasAnotherMark() throws {
    let marks = try ["c-1", "c-2"].map { try mark(claim(["claim_id": .string($0), "user": person("Ana")])) }

    #expect(marks[0] != nil)
    #expect(marks[0] != marks[1])
  }

  @Test func withoutHolderClaimTheMarkHasNoClaim() throws {
    let json = Self.withoutTheClaimInACall.replacing(Self.ours, with: nil).replacing(Self.claimPath, with: nil)

    let parts = try #require(try mark(claim(["user": person("Ana")]), json).flatMap(JSON.parse)?.array)

    #expect(parts == ["Ana Reed", .string(since), "open"])
  }

  /// sbd can't tell two such claims apart.
  @Test(arguments: [
    claim(["claim_id": ["id": "c-1"], "user": person("Ana")]),
    claim(["claim_id": .null, "kind": "agent", "agent": "Switchboard", "user": .null]),
    claim(["claim_id": .null, "kind": ["agent"], "user": .null]),
  ])
  func aClaimThatSbdCannotReadHasNoMark(_ assignee: JSON) throws {
    #expect(try mark(assignee) == nil)
  }

  /// Two equal marks would let sbd give back an item that another person took since.
  @Test func twoClaimsWithoutANameNeverHaveOneMark() throws {
    let manifest = try decode(HolderSamples.linked)

    let marks = ["c-1", "c-2"].map { id in
      manifest.mark(id: "T-12", answer: answer(claim(["claim_id": .string(id), "user": .null])))
    }

    #expect(marks[0] == nil || marks[0] != marks[1])
  }

  // MARK: Refused manifests

  private static let claimPath: [ManifestStep] = ["detail", "holder", "claim"]
  private static let you: [ManifestStep] = ["detail", "holder", "you"]
  private static let ours: [ManifestStep] = ["detail", "holder", "ours"]
  private static let withoutTheClaimInACall = HolderSamples.linked.replacing(
    ["link", "takeover", 0, "args", "claim"], with: nil)

  private static func change(
    _ name: String, _ path: [ManifestStep], _ value: JSON?, _ named: String, in base: JSON = HolderSamples.linked
  ) -> ManifestChange {
    ManifestChange(name, path, value, names: [named], in: base)
  }

  static let refused: [ManifestChange] = [
    change("ours without a claim", claimPath, nil, "holder.claim", in: withoutTheClaimInACall),
    change(
      "a call with the claim and no holder.claim", claimPath, nil, "holder.claim",
      in: HolderSamples.linked.replacing(ours, with: nil)),
    change("a claim that is no path", claimPath, "claim_id", "holder.claim"),
    change("a claim with a wildcard", claimPath, "$.claims[*].id", "holder.claim"),
    change("a claim from a text", claimPath, ["text": "c-1"], "holder.claim"),
    change("a claim that is null", claimPath, .null, "holder.claim"),
    change("you as a path", you, "$.assignee.user.uuid", "holder.you"),
    change("you without a value", you + ["value"], nil, "you.value"),
    change("you with a bad path", you + ["value"], "uuid", "you.value"),
    change("you without a comparison", you + ["equals"], nil, "you.equals"),
    change("you with an unknown setting", you + ["equals"], "{setting.ghost}", "setting.ghost"),
    change("you with a secret setting", you + ["equals"], "{setting.token}", "setting.token"),
    change("you with a text", you + ["equals"], "robin", "you.equals"),
    change("you with more than a setting", you + ["equals"], "x{setting.myUserId}", "you.equals"),
    change("you with two settings", you + ["equals"], "{setting.myUserId}{setting.team}", "you.equals"),
    change("you with the item's id", you + ["equals"], "{item.id}", "item.id"),
    change("you with the claim", you + ["equals"], "{holder.claim}", "holder.claim"),
    change("you with a number", you + ["equals"], 7, "you.equals"),
    change("you with an unknown key", you + ["surprise"], 1, "surprise"),
    change("ours as an object", ours, ["path": "$.assignee.kind", "equals": "agent"], "holder.ours"),
    change("ours without a condition, which every claim would meet", ours, [], "holder.ours"),
    change("a condition without a path", ours + [0, "path"], nil, "ours[0].path"),
    change("a condition with a wildcard", ours + [1, "path"], "$.agents[*]", "ours[1].path"),
    change("a condition with alternatives", ours + [1, "path"], ["$.a", "$.b"], "ours[1].path"),
    change("a condition without a value", ours + [1, "equals"], nil, "ours[1].equals"),
    change("a condition with a number", ours + [1, "equals"], 7, "ours[1].equals"),
    change("a condition with an unknown key", ours + [0, "surprise"], 1, "surprise"),
    change("a condition that is a path", ours + [0], "$.assignee.kind", "ours[0]"),
    change("the claim in a header", ["server", "headers"], ["X-Claim": "{holder.claim}"], "holder.claim"),
  ]

  @Test func theManifestWithEveryKeyIsAccepted() throws {
    #expect(try decode(HolderSamples.linked).takesOver)
  }

  @Test(arguments: refused)
  func aHolderThatSbdCannotUseIsRefused(_ change: ManifestChange) throws {
    let json = try change.manifest()

    let error = #expect(throws: APIError.self) { _ = try decode(json) }

    #expect(error?.description.contains(change.named[0]) == true, "\(error?.description ?? "accepted")")
  }

  /// `you` alone needs no claim.
  @Test func youWorksWithoutAClaim() throws {
    let json = Self.withoutTheClaimInACall.replacing(Self.ours, with: nil).replacing(Self.claimPath, with: nil)

    let holder = try holder(
      claim(["user": person("Ana", .string(me))]), json, settings: [HolderSamples.setting: me])

    #expect(holder?.isYou == true)
    #expect(holder?.claimId == nil)
  }

  @Test(arguments: TemplatePlace.allCases)
  func onlyTheCallsOfATakeoverGetTheClaim(_ place: TemplatePlace) throws {
    let json = try place.manifest(with: "x {holder.claim} y").replacing(Self.claimPath, with: "$.claim.id")

    if place == .linkTakeover {
      #expect(try decode(json).takesOver)
    } else {
      let error = #expect(throws: APIError.self) { _ = try decode(json) }
      #expect(error?.description.contains("{holder.claim}") == true, "\(error?.description ?? "accepted")")
    }
  }

  @Test(arguments: TextPlace.all)
  func noTextValueGetsTheClaim(_ place: TextPlace) throws {
    let json = HolderSamples.linked.replacing(place.path, with: ["text": "x {holder.claim}"])

    let error = #expect(throws: APIError.self) { _ = try decode(json) }

    #expect(error?.description.contains("{holder.claim}") == true, "\(error?.description ?? "accepted")")
  }

  // MARK: The approval

  @Test func theLinesShowEachPlaceOfTheHolder() throws {
    let lines = try decode(HolderSamples.linked).permissions.lines.filter { $0.hasPrefix("  detail.holder.") }

    for (place, value) in [
      ("claim", "$.assignee.claim_id"), ("you", "$.assignee.responsible_user.uuid"), ("you", "{setting.myUserId}"),
      ("ours", "$.assignee.kind"), ("ours", "agent"), ("ours", "$.assignee.agent"), ("ours", "Switchboard"),
    ] {
      #expect(lines.contains { $0.hasPrefix("  detail.holder.\(place)") && $0.contains(value) }, "\(lines)")
    }
  }
}
