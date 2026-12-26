import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let cardRef = "summary:2"
private let replyURL = "https://github.com/acme/widgets/pull/42#discussion_r5001"

/// A gh whose user is `viewer`. A POST loses its connection while the file `post-breaks` is beside the script. The
/// thread's list always has the reply, as when GitHub created it before the connection broke.
let ghWithReply = """
  #!/bin/sh
  here="$(dirname "$0")"
  printf '%s\\n' "$*" >>"$here/gh-calls.log"
  case "$*" in
  "api -X POST "*)
    if [ -e "$here/post-breaks" ]; then
      echo 'error connecting to api.github.com' >&2
      exit 1
    fi
    echo '{"id": 5001, "html_url": "\(replyURL)"}' ;;
  "api user "*) echo viewer ;;
  "api --paginate "*)
    echo '{"id": 5001, "html_url": "\(replyURL)", "in_reply_to_id": 1001, "body": "Good catch, fixed.", "user": {"login": "viewer"}}' ;;
  "api repos/acme/widgets/pulls/comments/1001")
    echo '{"id": 1001, "html_url": "\(draftTarget.url)", "pull_request_url": "https://api.github.com/repos/acme/widgets/pulls/42", "path": "a.swift", "line": 3, "body": "Why not use a guard?", "user": {"login": "ann"}}' ;;
  *)
    echo "unexpected call: $*" >&2
    exit 1 ;;
  esac
  """

/// The drafts of an answered summary card while something blocks Claude (#1104).
@Suite(.timeLimit(.minutes(1))) struct BlockedCardDraftsTests {
  /// Records nothing, so sbd starts no read of the draft's comment.
  static func answer(_ service: Service) {
    let sent: JSON = ["text": "Fix it.", "delivery": "queued", "by": "you", "answers": .string(cardRef)]
    let now = Int64(Date().timeIntervalSince1970 * 1000)
    service.queue.sync {
      service.entries["s1"]!.facts.apply(Event(id: 6, session: "s1", t: now, kind: "sent", data: sent))
    }
  }

  static func block(_ service: Service) throws {
    answer(service)
    setPromptBox(service, shown: false)
    try #require(try service.shownItem("s1").source == .rule)
  }

  static func unblock(_ service: Service) throws {
    setPromptBox(service, shown: true)
    try #require(try service.shownItem("s1").ref == cardRef)
  }

  static func post(_ service: Service, ref: String = cardRef) -> Response {
    service.handleOnLargeStack(postRequest(ref: ref), caller: .inProcess)
  }

  static func check(_ service: Service, ref: String? = cardRef) -> Response {
    service.handleOnLargeStack(checkRequest(ref: ref))
  }

  static func posts(_ home: Home) -> [String] { ghCalls(home).filter { $0.hasPrefix("api -X POST ") } }

  static func shownPost(_ service: Service) throws -> DraftPost? { try service.shownItem("s1").drafts.first?.post }

  /// Expects the draft's state on the blocking item, and on the card once the box is back.
  static func expectPost(_ expected: DraftPost, _ service: Service) throws {
    #expect(try shownPost(service) == expected)
    try unblock(service)
    #expect(try shownPost(service) == expected)
  }

  static let posted = DraftPost.posted(draftTarget, url: replyURL, text: "Good catch, fixed.")

  // MARK: Posting

  @Test func aDraftPostsToItsThreadWhileClaudeIsBlocked() throws {
    try withSessions(gh: ghWithReply) { service, home in
      try Self.block(service)

      let response = Self.post(service)

      #expect(response.ok, "\(response.error ?? "")")
      let posts = Self.posts(home)
      #expect(posts.count == 1, "\(posts)")
      #expect(posts.first?.hasPrefix("api -X POST repos/acme/widgets/pulls/42/comments/1001/replies ") == true)
      try Self.expectPost(Self.posted, service)
    }
  }

  /// Where the first post and the second one happen.
  enum Order: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case bothBlocked, blockedThenCard, cardThenBlocked

    var testDescription: String { rawValue }
  }

  enum FirstPost: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case posted, unknown

    /// What sbd's refusal of the second post says.
    var refusal: String {
      switch self {
      case .posted: "is already posted at \(replyURL)"
      case .unknown: "sbd can't tell whether GitHub got draft 1"
      }
    }

    var testDescription: String { rawValue }
  }

  @Test(arguments: Order.allCases, FirstPost.allCases)
  func aSecondPostIsRefused(_ order: Order, _ first: FirstPost) throws {
    try withSessions(gh: ghWithReply) { service, home in
      if first == .unknown { try "".write(toFile: "\(home.path)/post-breaks", atomically: true, encoding: .utf8) }
      if order != .cardThenBlocked { try Self.block(service) }
      let sent = Self.post(service)
      try #require(Self.posts(home).count == 1, "\(sent.error ?? "")")
      #expect(sent.ok == (first == .posted), "\(sent.error ?? "")")
      try? FileManager.default.removeItem(atPath: "\(home.path)/post-breaks")
      switch order {
      case .bothBlocked: break
      case .blockedThenCard: try Self.unblock(service)
      case .cardThenBlocked: try Self.block(service)
      }

      let second = Self.post(service)

      #expect(!second.ok)
      #expect(second.error?.contains(first.refusal) == true, "\(second.error ?? "")")
      #expect(Self.posts(home).count == 1, "\(Self.posts(home))")
    }
  }

  @Test func aPostThatNamesAnotherCardIsRefusedWhileClaudeIsBlocked() throws {
    try withSessions(gh: ghWithReply) { service, home in
      try Self.block(service)

      #expect(!Self.post(service, ref: "summary:9").ok)
      #expect(Self.posts(home).isEmpty)
    }
  }

  @Test func anOpenPermissionPromptRefusesAPostFromTheAnsweredCard() throws {
    try withSessions(gh: ghWithReply) { service, home in
      try Self.block(service)
      let request: JSON = ["tool_name": "Bash", "tool_input": ["command": "ls"]]
      service.queue.sync { _ = service.record("s1", "PermissionRequest", request) }
      try #require(service.queue.sync { service.entries["s1"]!.facts.hasBlockingPrompt })

      #expect(!Self.post(service).ok)
      #expect(Self.posts(home).isEmpty)
    }
  }

  // MARK: Reading GitHub

  /// The block is the first event that sbd records, so no read starts while the card still gives the item.
  @Test func aCommentThatWasNotReadBeforeTheBlockIsRead() throws {
    try withSessions(gh: ghWithReply, target: nil) { service, home in
      try #require(try Self.shownPost(service) == .checking)
      try Self.block(service)
      service.ghJobs.waitUntilAllOperationsAreFinished()
      service.queue.sync {}

      // sbd also reads the PR for its brief.
      #expect(ghCalls(home).filter { $0.contains("/pulls/comments/") }.count == 1, "\(ghCalls(home))")
      try Self.expectPost(.ready(draftTarget), service)
    }
  }

  @Test func aCheckReadsAnUnresolvedCommentWhileClaudeIsBlocked() throws {
    try withSessions(gh: ghWithReply, target: .failed("gh had no network")) { service, _ in
      try Self.block(service)

      let response = Self.check(service)

      #expect(response.ok, "\(response.error ?? "")")
      try Self.expectPost(.ready(draftTarget), service)
    }
  }

  @Test func aCheckFindsTheReplyOfAnUnknownPostWhileClaudeIsBlocked() throws {
    try withSessions(gh: ghWithReply) { service, home in
      try "".write(toFile: "\(home.path)/post-breaks", atomically: true, encoding: .utf8)
      #expect(!Self.post(service).ok)
      try Self.block(service)

      let response = Self.check(service)

      #expect(response.ok, "\(response.error ?? "")")
      #expect(Self.posts(home).count == 1)
      try Self.expectPost(Self.posted, service)
    }
  }
}
