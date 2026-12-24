import Foundation
import Testing

@testable import SwitchboardCore

/// A description or link that waits for the user's approval in the app. sbd stores it with `descriptionApproved` or
/// the link's `approved` set to false, and it stays out of every session prompt, fingerprint, and chat guide. A
/// description or link stored before approvals existed has no such key and keeps the trust that its author gives it.
/// The tests build each group from the JSON that sbd stores, so they read the stored form.
extension GroupContextTests {
  static let text = "Ship the flag cache."

  /// A group decoded from sbd's stored JSON: `fields` over a group without a description or links.
  func storedGroup(_ fields: [String: Any]) throws -> SessionGroup {
    let base: [String: Any] = ["id": Self.id, "name": Self.name, "notes": [Any](), "created": 0]
    let data = try JSONSerialization.data(withJSONObject: base.merging(fields) { $1 })
    return try JSONCoding.decoder.decode(SessionGroup.self, from: data)
  }

  /// A group whose description is by `author`, with `descriptionApproved` set to `approved`, or without the key
  /// when `approved` is nil.
  func described(by author: Author = .you, approved: Bool?) throws -> SessionGroup {
    var fields: [String: Any] = ["description": Self.text, "descriptionBy": author.rawValue]
    if let approved { fields["descriptionApproved"] = approved }
    return try storedGroup(fields)
  }

  /// A stored link's JSON, with `approved` set, or without the key when `approved` is nil.
  func storedLink(
    _ url: String = Self.rfc, title: String = "Flag evaluations RFC", by author: LinkAuthor = .you, approved: Bool?
  ) -> [String: Any] {
    var link: [String: Any] = ["id": "l\(url.count)", "title": title, "url": url, "by": author.rawValue, "t": 1]
    if let approved { link["approved"] = approved }
    return link
  }

  func linked(_ links: [String: Any]...) throws -> SessionGroup { try storedGroup(["links": links]) }

  /// The top-level object of `value` as JSON.
  func encoded<T: Encodable>(_ value: T) throws -> [String: Any] {
    let data = try JSONCoding.encoder.encode(value)
    return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
  }

  // MARK: A description that waits for approval

  @Test func aDescriptionThatWaitsForApprovalIsNotTrusted() throws {
    #expect(!GroupContext.trustsDescription(of: try described(approved: false)))
  }

  @Test func aDescriptionThatWaitsForApprovalIsLeftOutOfTheBlock() throws {
    let text = block(try described(approved: false))

    #expect(!text.contains(Self.text), "\(text)")
  }

  @Test func aDescriptionThatWaitsForApprovalIsNotTheUserDescription() throws {
    #expect(GroupContext.userDescription(try described(approved: false)) == nil)
  }

  @Test func aDescriptionThatWaitsForApprovalLeavesTheFingerprintAlone() throws {
    let without = try storedGroup([:])

    let pending = try described(approved: false)

    #expect(GroupContext.fingerprint(pending) == GroupContext.fingerprint(without))
  }

  @Test func approvingADescriptionChangesTheFingerprint() throws {
    let pending = try described(approved: false)

    let approved = try described(approved: true)

    #expect(GroupContext.fingerprint(approved) != GroupContext.fingerprint(pending))
  }

  @Test func anApprovedUserDescriptionGoesIn() throws {
    let text = block(try described(approved: true))

    #expect(text.contains("> \(Self.text)"), "\(text)")
  }

  /// Decision 4: a description that sbd stored before approvals existed keeps its trust.
  @Test func aUserDescriptionStoredBeforeApprovalsGoesIn() throws {
    let text = block(try described(approved: nil))

    #expect(text.contains("> \(Self.text)"), "\(text)")
  }

  /// Trust needs both: the author is not Claude, and the description does not wait for approval.
  @Test(
    arguments: [
      (Author.you, nil, true), (.you, true, true), (.you, false, false), (.claude, nil, false), (.claude, true, false),
      (.claude, false, false),
    ] as [(Author, Bool?, Bool)])
  func aDescriptionIsTrustedOnlyWhenTheUserWroteItAndItDoesNotWait(author: Author, approved: Bool?, trusted: Bool)
    throws
  {
    #expect(GroupContext.trustsDescription(of: try described(by: author, approved: approved)) == trusted)
  }

  // MARK: A link that waits for approval

  @Test func aLinkThatWaitsForApprovalIsNotTrusted() throws {
    let g = try linked(storedLink(approved: false))

    let link = try #require(g.links?.first)

    #expect(!GroupContext.trusts(link))
  }

  @Test func aLinkThatWaitsForApprovalIsLeftOutOfTheBlock() throws {
    let text = block(
      try linked(storedLink(approved: false), storedLink(Self.doc, title: "Cache design", approved: true)))

    #expect(!text.contains(Self.rfc), "\(text)")
    #expect(text.contains(Self.doc), "\(text)")
  }

  @Test func aLinkThatWaitsForApprovalLeavesTheFingerprintAlone() throws {
    let without = try storedGroup([:])

    let pending = try linked(storedLink(approved: false))

    #expect(GroupContext.fingerprint(pending) == GroupContext.fingerprint(without))
  }

  @Test func approvingALinkChangesTheFingerprint() throws {
    let pending = try linked(storedLink(approved: false))

    let approved = try linked(storedLink(approved: true))

    #expect(GroupContext.fingerprint(approved) != GroupContext.fingerprint(pending))
  }

  @Test(arguments: [(true as Bool?, true), (nil, true), (false, false)] as [(Bool?, Bool)])
  func aUserLinkIsTrustedUnlessItWaitsForApproval(approved: Bool?, trusted: Bool) throws {
    let link = try #require(try linked(storedLink(approved: approved)).links?.first)

    #expect(GroupContext.trusts(link) == trusted)
  }

  /// Claude's artifact link is never a prompt link, so approval can't make it one.
  @Test(arguments: [LinkAuthor.claude, .found])
  func anApprovedLinkThatTheUserDidNotAddIsLeftOut(author: LinkAuthor) throws {
    let artifact = "https://claude.ai/artifact/abc123"
    let g = try linked(storedLink(artifact, title: artifact, by: author, approved: true))

    #expect(!block(g).contains(artifact), "\(block(g))")
  }

  // MARK: The stored form

  @Test(arguments: [true, false])
  func descriptionApprovedIsEncodedWhenSet(approved: Bool) throws {
    let object = try encoded(try described(approved: approved))

    #expect(object["descriptionApproved"] as? Bool == approved, "\(object)")
  }

  @Test func descriptionApprovedIsLeftOutWhenUnset() throws {
    let object = try encoded(try described(approved: nil))

    #expect(object["descriptionApproved"] == nil, "\(object)")
  }

  @Test(arguments: [true, false])
  func aLinksApprovedIsEncodedWhenSet(approved: Bool) throws {
    let link = try #require(try linked(storedLink(approved: approved)).links?.first)

    #expect(try encoded(link)["approved"] as? Bool == approved)
  }

  @Test func aLinksApprovedIsLeftOutWhenUnset() throws {
    let link = try #require(try linked(storedLink(approved: nil)).links?.first)

    #expect(try encoded(link)["approved"] == nil)
  }

  /// Clearing a description clears its approval with it, so a later description can't inherit it.
  @Test func clearingADescriptionLeavesNoApproval() throws {
    var g = try described(approved: true)

    g.describe(nil, by: .claude, approved: nil)

    #expect(try encoded(g)["descriptionApproved"] == nil)
  }

  // MARK: Merges

  /// A survivor without a description takes the absorbed one with its approval state.
  @Test(arguments: [true, false])
  func aMergeThatTakesTheAbsorbedDescriptionTakesItsApproval(approved: Bool) throws {
    let survivor = try storedGroup([:])
    var absorbed = try described(approved: approved)
    absorbed.id = "g2"

    let merged = survivor.absorbing(absorbed, now: 30)

    #expect(merged.description == Self.text)
    #expect(try encoded(merged)["descriptionApproved"] as? Bool == approved)
    #expect(GroupContext.trustsDescription(of: merged) == approved)
  }

  @Test(arguments: [true, false])
  func aMergeKeepsTheSurvivorsDescriptionApproval(approved: Bool) throws {
    let survivor = try described(approved: approved)
    let absorbed = SessionGroup(id: "g2", name: "Docs", description: "Write the docs.", descriptionBy: .you, created: 0)

    let merged = survivor.absorbing(absorbed, now: 30)

    #expect(merged.description == Self.text)
    #expect(GroupContext.trustsDescription(of: merged) == approved)
  }

  @Test func aMergeKeepsEachLinksApproval() throws {
    let survivor = try linked(storedLink(approved: true))
    var absorbed = try linked(storedLink(Self.doc, title: "Cache design", approved: false))
    absorbed.id = "g2"

    let merged = survivor.absorbing(absorbed, now: 30)

    let links = try #require(merged.links)
    #expect(links.map(\.url) == [Self.rfc, Self.doc])
    #expect(links.map(GroupContext.trusts) == [true, false])
  }

  /// A link that waits for approval is not trusted, so Claude's link to the same artifact stays.
  @Test func aLinkThatWaitsForApprovalDoesNotReplaceClaudes() throws {
    let artifact = "https://claude.ai/artifact/abc123"
    let survivor = try linked(storedLink(artifact, title: artifact, by: .claude, approved: false))
    var absorbed = try linked(storedLink(artifact, title: "Rates", approved: false))
    absorbed.id = "g2"

    let merged = survivor.absorbing(absorbed, now: 30)

    #expect(merged.links?.map(\.by) == [.claude])
  }

  /// An approved link of the user's replaces Claude's link to the same artifact and stays approved.
  @Test func anApprovedLinkThatReplacesClaudesKeepsItsApproval() throws {
    let artifact = "https://claude.ai/artifact/abc123"
    let survivor = try linked(storedLink(artifact, title: artifact, by: .claude, approved: nil))
    var absorbed = try linked(storedLink(artifact, title: "Rates", approved: true))
    absorbed.id = "g2"

    let merged = survivor.absorbing(absorbed, now: 30)

    let link = try #require(merged.links?.first)
    #expect(merged.links?.count == 1)
    #expect(link.by == .you)
    #expect(try encoded(link)["approved"] as? Bool == true)
  }

  /// The absorbed project's trusted copy of a link that waits in the survivor approves the survivor's link, so the
  /// sessions that move over keep the link in their prompts.
  @Test(arguments: [true as Bool?, nil])
  func anIdenticalTrustedLinkApprovesTheSurvivorsWaitingLink(_ approval: Bool?) throws {
    let survivor = try linked(storedLink(approved: false))
    var absorbed = try linked(storedLink(approved: approval))
    absorbed.id = "g2"
    absorbed.links?[0].id = "l-absorbed"

    let merged = survivor.absorbing(absorbed, now: 30)

    let links = try #require(merged.links)
    #expect(links.map(\.id) == survivor.links?.map(\.id))
    #expect(links.map(GroupContext.trusts) == [true])
  }

  /// Swift's `==` finds the two spellings of "café" equal, but each URL names a different page.
  @Test func aTrustedLinkWhoseURLDiffersInItsBytesLeavesTheSurvivorsLinkWaiting() throws {
    let survivor = try linked(storedLink("https://docs.example/cafe\u{301}", approved: false))
    var absorbed = try linked(storedLink("https://docs.example/caf\u{E9}", approved: true))
    absorbed.id = "g2"

    let merged = survivor.absorbing(absorbed, now: 30)

    #expect(merged.links?.first.map(GroupContext.trusts) == false)
  }

  /// A trusted link with another title is not what the user approved for the survivor's link.
  @Test func aTrustedLinkWithAnotherTitleLeavesTheSurvivorsLinkWaiting() throws {
    let survivor = try linked(storedLink(approved: false))
    var absorbed = try linked(storedLink(title: "Another title", approved: true))
    absorbed.id = "g2"

    let merged = survivor.absorbing(absorbed, now: 30)

    #expect(merged.links?.map(GroupContext.trusts) == [false])
  }

  @Test func aWaitingIdenticalLinkLeavesTheSurvivorsLinkWaiting() throws {
    let survivor = try linked(storedLink(approved: false))
    var absorbed = try linked(storedLink(approved: false))
    absorbed.id = "g2"

    let merged = survivor.absorbing(absorbed, now: 30)

    #expect(merged.links?.map(GroupContext.trusts) == [false])
  }
}
