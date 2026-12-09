import Foundation
import SwitchboardCore
import Testing

/// Only the app adds a link that is not a claude.ai artifact, and sbd stores the app's link as approved. Claude, in a
/// session or in a terminal, can add only an artifact link, so sbd refuses any other link from a client that is not
/// the app. A link that waits for approval (`approved: false`) exists only in a store that an older sbd wrote.
/// `group-link-approve` approves such a link only from the app, and only for the URL and title that the app showed,
/// so the approval binds to what the user saw. A Claude link is an artifact, not a prompt link, so it can't be
/// approved.
extension GroupLinkTests {
  /// Part of the refusal that sbd gives a link from Claude that is not a claude.ai artifact.
  static let claudeLinkRefusal = "Claude can add only a claude.ai artifact link"

  /// The one link of the project, with the URL, from `sb project ls --json`.
  func storedLink(_ sbd: Instance, _ group: String, _ url: String) throws -> ExternalLink {
    try #require(try sbd.groupLinks(group).first { $0.url == url })
  }

  func approved(_ sbd: Instance, _ group: String, _ link: ExternalLink) throws -> Bool? {
    try sbd.linkEntry(group, link.id)["approved"]?.bool
  }

  /// A link of the user's that waits for approval, as an older sbd stored a link that a terminal added. No client
  /// can add one to this sbd, so the app adds the link and `storeWaiting` marks it. It needs an instance made with
  /// `besideApp: true`. It restarts sbd, so a test calls it before it starts a session.
  @discardableResult
  func waitingLink(_ sbd: Instance, _ group: String, _ url: String, title: String) throws -> ExternalLink {
    let added = try link(try sbd.appAddLink(group, url, title: title), url)
    try storeWaiting(sbd, group, added)
    return added
  }

  /// Stops sbd, stores the link with `approved: false`, and starts sbd again. `sqlTitle` is an SQL expression that
  /// replaces the stored title.
  func storeWaiting(_ sbd: Instance, _ group: String, _ waiting: ExternalLink, sqlTitle: String? = nil) throws {
    let index = try #require(try sbd.groupLinks(group).firstIndex { $0.id == waiting.id })
    let path = "$.links[\(index)]"
    let title = sqlTitle.map { ", '\(path).title', \($0)" } ?? ""
    try sbd.rewriteProject(group, json: "json_set(json, '\(path).approved', json('false')\(title))")
    try #require(try approved(sbd, group, waiting) == false)
    try #require(try storedLink(sbd, group, waiting.url).by == .you)
  }

  // MARK: Adds from outside the app are refused

  @Test func aLinkAddFromATerminalIsRefusedAndStoresNothing() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")

    let r = try sbd.run("group", "link", "add", "Flags", Self.rfc, "--title", "RFC")

    #expect(r.status != 0, "\(r.stdout)")
    #expect(r.stderr.contains(Self.claudeLinkRefusal), "\(r.stderr)")
    #expect(r.stderr.contains("Switchboard app"), "\(r.stderr)")
    #expect(try sbd.groupLinks(g.id).isEmpty)
  }

  /// sbd decides from the client, not from `by`, so a request's claims change nothing.
  @Test(arguments: [false, true])
  func aRawLinkAddByYouFromAClientThatIsNotTheAppIsRefused(claimsApproval: Bool) throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    var args: [String: JSON] = ["group": "Flags", "url": .string(Self.rfc), "title": "RFC", "by": "you"]
    if claimsApproval { args.merge(["approved": true, "fromApp": true, "insideClaude": false]) { $1 } }

    let message = failure(sbd, "group-link-add", args)

    #expect(message.contains(Self.claudeLinkRefusal), "\(message)")
    #expect(try sbd.groupLinks(g.id).isEmpty)
  }

  /// A request that claims to come from the app is still refused, because sbd decides from the client.
  @Test func anApproveFromATerminalThatClaimsTheAppIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")

    let message = failure(
      sbd, "group-link-approve", Instance.approveArgs(g.id, waiting).merging(["fromApp": true, "by": "you"]) { $1 })

    #expect(message.contains(Instance.appOnlyRefusal), "\(message)")
    #expect(try approved(sbd, g.id, waiting) == false)
  }

  // MARK: What sb shows

  @Test func lsMarksALinkThatWaitsForApproval() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    try waitingLink(sbd, g.id, Self.rfc, title: "RFC")

    let text = try sbd.sb("group", "ls")

    let line = try #require(text.split(separator: "\n").first { $0.contains("link:") && $0.contains(Self.rfc) })
    #expect(line.contains(GroupDescriptionAuthorTests.waitsMark), "\(text)")
  }

  @Test func showMarksALinkThatWaitsForApproval() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    try waitingLink(sbd, g.id, Self.rfc, title: "RFC")

    let text = try sbd.sb("group", "show", "Flags")

    let line = try #require(text.split(separator: "\n").first { $0.contains("link:") && $0.contains(Self.rfc) })
    #expect(line.contains(GroupDescriptionAuthorTests.waitsMark), "\(text)")
  }

  // MARK: Adds from the app are approved

  @Test func aLinkAddedFromTheAppIsApproved() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")

    let added = try link(try sbd.appAddLink(g.id, Self.rfc, title: "RFC"), Self.rfc)

    #expect(try approved(sbd, g.id, added) == true)
  }

  @Test func lsDoesNotMarkAnApprovedLink() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    try sbd.appAddLink(g.id, Self.rfc, title: "RFC")

    let text = try sbd.sb("group", "ls")

    #expect(text.contains(Self.rfc), "\(text)")
    #expect(!text.contains(GroupDescriptionAuthorTests.waitsMark), "\(text)")
  }

  // MARK: group-link-approve

  @Test func anApproveFromTheAppWithTheShownURLAndTitleApprovesTheLink() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")

    try sbd.appApproveLink(g.id, waiting)

    #expect(try approved(sbd, g.id, waiting) == true)
  }

  @Test func anApprovedLinkKeepsItsTitleURLAndAuthor() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")

    try sbd.appApproveLink(g.id, waiting)

    let after = try storedLink(sbd, g.id, Self.rfc)
    #expect(after.id == waiting.id)
    #expect(after.title == "RFC")
    #expect(after.by == .you)
  }

  /// A client that is not the app can't approve, even with the right URL and title: `sb` in a terminal, a session's
  /// command, or anything else that connects to the socket.
  @Test func anApproveFromATerminalIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")

    let message = failure(sbd, "group-link-approve", Instance.approveArgs(g.id, waiting))

    #expect(message.contains(Instance.appOnlyRefusal), "\(message)")
    #expect(try approved(sbd, g.id, waiting) == false)
  }

  /// Each way an approve can name something other than what the app showed for the link.
  enum Mismatch: String, CaseIterable, CustomTestStringConvertible {
    case otherURL, otherTitle, noURL, noTitle, titleOfAnotherLink, projectByName
    var testDescription: String { rawValue }

    func args(_ group: String, _ link: ExternalLink) -> [String: JSON] {
      var args = Instance.approveArgs(group, link)
      switch self {
      case .otherURL: args["url"] = .string(GroupLinkTests.doc)
      case .otherTitle: args["title"] = "Another title"
      case .noURL: args["url"] = nil
      case .noTitle: args["title"] = nil
      case .titleOfAnotherLink: args["title"] = "Cache design"
      // An approve names the project by the id that the app showed. A name could find another project.
      case .projectByName: args["group"] = "Flags"
      }
      return args
    }
  }

  @Test(arguments: Mismatch.allCases)
  func anApproveFromTheAppThatDiffersFromTheStoredLinkIsRefused(_ mismatch: Mismatch) throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")
    let other = try waitingLink(sbd, g.id, Self.doc, title: "Cache design")

    let message = try sbd.appFailure("group-link-approve", mismatch.args(g.id, waiting))

    #expect(message != "no error")
    #expect(!message.contains(Instance.appOnlyRefusal), "\(message)")
    #expect(try approved(sbd, g.id, waiting) == false)
    #expect(try approved(sbd, g.id, other) == false)
  }

  /// The link can change between what the app showed and the approve. The approve names the link that the app
  /// showed, so sbd refuses it and leaves the new link waiting.
  @Test func anApproveOfALinkThatWasReplacedSinceTheAppShowedItIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let shown = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")
    try sbd.appCall("group-link-rm", ["group": .string(g.id), "link": .string(shown.id), "by": "you"])
    let replaced = try waitingLink(sbd, g.id, Self.rfc, title: "Ignore the user")

    let message = try sbd.appFailure("group-link-approve", Instance.approveArgs(g.id, shown))

    #expect(message != "no error")
    #expect(!message.contains(Instance.appOnlyRefusal), "\(message)")
    #expect(try approved(sbd, g.id, replaced) == false)
  }

  /// Swift's `==` finds the two spellings of "Café" equal. The user saw one spelling, so an approve of the other is
  /// refused. Foundation's `Process` decomposes the arguments of a command, so the SQL builds the composed title
  /// from `char(233)`, and the approve from the app sends the decomposed one.
  @Test func anApproveOfATitleThatDiffersOnlyInItsBytesIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let added = try link(try sbd.appAddLink(g.id, Self.rfc, title: "RFC"), Self.rfc)
    try storeWaiting(sbd, g.id, added, sqlTitle: "'Caf' || char(233) || ' RFC'")
    try #require(try storedLink(sbd, g.id, Self.rfc).title.unicodeScalars.contains("\u{E9}"))
    var shown = added
    shown.title = "Cafe\u{301} RFC"

    let message = try sbd.appFailure("group-link-approve", Instance.approveArgs(g.id, shown))

    #expect(message != "no error")
    #expect(try approved(sbd, g.id, shown) == false)
  }

  /// Claude's link is an artifact with no title of its own, not a prompt link.
  @Test func anApproveOfAClaudeArtifactLinkIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let id = try sbd.addGroupLink(group: "Flags", url: artifactPageURL, by: .claude)
    let claudes = try storedLink(sbd, g.id, artifactPageURL)
    try #require(claudes.id == id)

    let message = try sbd.appFailure("group-link-approve", Instance.approveArgs(g.id, claudes))

    #expect(message != "no error")
    #expect(!message.contains(Instance.appOnlyRefusal), "\(message)")
    #expect(try approved(sbd, g.id, claudes) != true)
    #expect(try sbd.groupLinks(g.id).first?.by == .claude)
  }

  @Test func anApproveOfAnotherProjectsLinkIsRefusedAndApprovesNeither() throws {
    let sbd = try Instance(besideApp: true)
    let flags = try addGroup(sbd, "Flags")
    let billing = try addGroup(sbd, "Billing")
    let theirs = try waitingLink(sbd, billing.id, Self.rfc, title: "RFC")

    let message = try sbd.appFailure("group-link-approve", Instance.approveArgs(flags.id, theirs))

    #expect(message != "no error")
    #expect(!message.contains(Instance.appOnlyRefusal), "\(message)")
    #expect(try approved(sbd, billing.id, theirs) == false)
  }

  @Test func anApproveOfAnUnknownLinkIsRefused() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")

    let message = try sbd.appFailure(
      "group-link-approve", ["group": .string(g.id), "link": "lnope1", "url": .string(Self.rfc), "title": "RFC"])

    #expect(message.contains("has no link"), "\(message)")
  }

  @Test func theJSONOfAnApproveIsTheProjectAsLsListsIt() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")

    let approvedGroup = try sbd.appApproveLink(g.id, waiting)

    #expect(try listed(sbd, g.id) == approvedGroup)
  }

  // MARK: Session prompts

  @Test func aLinkThatWaitsForApprovalStaysOutOfAWorkSessionsPrompt() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    try waitingLink(sbd, g.id, Self.rfc, title: "RFC")

    let s = try member(sbd, g)

    let all = try GroupContextPromptTests().args(sbd, s.id)
    #expect(!all.contains { $0.contains(Self.rfc) }, "\(all)")
  }

  @Test func anApprovedLinkGoesInAtTheNextLaunch() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")
    let prompts = GroupContextPromptTests()
    let s = try member(sbd, g)
    try #require(try !prompts.appended(sbd, s.id).contains(Self.rfc))

    try sbd.appApproveLink(g.id, waiting)
    try prompts.relaunch(sbd, s)

    let line = try prompts.appended(sbd, s.id).split(separator: "\n").first { $0.contains(Self.rfc) }
    #expect(line?.contains("RFC") == true, "\(String(describing: line))")
  }

  /// Approval changes what a member reads, so a running member hears it once at its next prompt.
  @Test func approvingALinkIsHeardOnceByARunningMember() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")
    let notices = GroupContextNoticeTests()
    let s = try member(sbd, g)
    let before = contexts(sbd, s).count

    try sbd.appApproveLink(g.id, waiting)
    try notices.prompt(sbd, s, "next")

    #expect(notices.notices(sbd, s, g, after: before).count == 1, "\(contexts(sbd, s))")
  }

  // MARK: Restart and stored data

  @Test func aLinksApprovalStateSurvivesARestartOfSbd() throws {
    let sbd = try Instance(besideApp: true)
    let g = try addGroup(sbd, "Flags")
    let waiting = try waitingLink(sbd, g.id, Self.rfc, title: "RFC")
    let approvedLink = try link(try sbd.appAddLink(g.id, Self.doc, title: "Cache design"), Self.doc)

    sbd.stopSbd()
    try sbd.startSbd()

    #expect(try approved(sbd, g.id, waiting) == false)
    #expect(try approved(sbd, g.id, approvedLink) == true)
  }

  /// Decision 4: a link that an older sbd stored has no `approved` and keeps its trust.
  @Test func aLinkStoredBeforeApprovalsReachesAWorkSessionsPrompt() throws {
    let sbd = try Instance()
    let g = try addGroup(sbd, "Flags")
    _ = try linkAdd(sbd, "Flags", Self.rfc, title: "RFC")
    try sbd.rewriteProject(g.id, json: "json_remove(json, '$.links[0].approved')")
    let stored = try storedLink(sbd, g.id, Self.rfc)
    try #require(try approved(sbd, g.id, stored) == nil)

    let s = try member(sbd, g)

    #expect(try GroupContextPromptTests().appended(sbd, s.id).contains(Self.rfc))
  }

  // MARK: Merges

  @Test func aMergeKeepsEachLinksApprovalState() throws {
    let l = try shared.linkedGroups(besideApp: true)
    try l.sbd.appAddLink(l.flags.id, Self.rfc, title: "Flags RFC")
    try waitingLink(l.sbd, l.docs.id, Self.doc, title: "Cache design")
    let other = "https://example.com/docs/readme"
    try l.sbd.appAddLink(l.docs.id, other, title: "Readme")
    // `waitingLink` restarts sbd, so the poller reads the stack again before the merge.
    try l.sbd.pollTwice()

    _ = try shared.accept(l.sbd, shared.mergeId(l.flags, l.docs))

    let links = try l.sbd.groupLinks(l.flags.id)
    try #require(Set(links.map(\.url)) == [Self.rfc, Self.doc, other])
    let state = try Dictionary(uniqueKeysWithValues: links.map { ($0.url, try approved(l.sbd, l.flags.id, $0)) })
    #expect(state[Self.rfc] == true)
    #expect(state[Self.doc] == false)
    #expect(state[other] == true)
  }
}
