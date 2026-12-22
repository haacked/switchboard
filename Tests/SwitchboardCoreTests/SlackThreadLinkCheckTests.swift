import Foundation
import Testing

@testable import SwitchboardCore

private let root = LinkFixtures.slackRoot
private let reply = LinkFixtures.slackReply
private let threadKey = LinkFixtures.slackRootKey

/// The kind of the condition that `sb pause --until` reads from the text, or nil when it refuses the text.
private func untilKind(_ text: String) -> String? { (try? Pause.parseUntil(text, now: 0))?.kind }

/// `SlackThreadRef.requireLink` accepts a text only when `Pause.parseUntil` reads its result as a condition on the
/// same Slack thread. Any other text could set a time or a PR condition that the user never meant.
@Suite struct SlackThreadLinkCheck {
  @Test(arguments: [
    (root, root), (reply, reply), ("  \(root)  ", root), ("\(root)\n", root), ("\n\t\(reply) \n", reply),
  ])
  func aThreadLinkGivesItsCleanedURL(_ text: String, _ url: String) throws {
    #expect(try SlackThreadRef.requireLink(text) == url)
  }

  @Test(arguments: [root, reply, "  \(root)  ", "\(root)\n", "\r\n\(reply)\t"])
  func theReturnedURLIsAReplyConditionOnTheSameThread(_ text: String) throws {
    let url = try SlackThreadRef.requireLink(text)

    let request = try Pause.parseUntil(url, now: 0)

    let target = try #require(request.target)
    #expect(request.kind == Wait.Kind.reply.rawValue)
    #expect(SlackThreadRef.link(target)?.ref.key == threadKey)
    #expect(SlackThreadRef.link(text)?.ref.key == threadKey)
  }

  /// Texts that `sb pause --until` reads as another condition.
  @Test(arguments: [
    "2h", "2099-11-15 09:00", "#12", "pr:12", "acme/widgets#12", "https://github.com/acme/widgets/pull/12",
    "session:x", "session:x=done",
  ])
  func aTextThatSetsAnotherConditionIsRefused(_ text: String) throws {
    try #require(untilKind(text) != nil, "the fixture is not a condition: \(text)")

    #expect(throws: APIError.self) { try SlackThreadRef.requireLink(text) }
  }

  @Test(arguments: [
    "12", "null", "", "  \n\t",
    "https://example.slack.com/archives/C0EXAMPLE01",
    "https://example.slack.com/archives/C0EXAMPLE01/p12345",
    "\(root)?thread_ts=yesterday",
    "\(root)?thread_ts=1794965000.000100&thread_ts=1794965001.000100",
    "\(root)/",
    "http://example.slack.com/archives/C0EXAMPLE01/p1794965000000100",
    "https://me@example.slack.com/archives/C0EXAMPLE01/p1794965000000100",
    "https://example.slack.com.evil.test/archives/C0EXAMPLE01/p1794965000000100",
    "see \(root)", "\(root) please", "<\(root)>", "\(root) \(root)", "\(root)\n\(root)",
  ])
  func aTextThatIsNotOneThreadLinkIsRefused(_ text: String) {
    #expect(throws: APIError.self) { try SlackThreadRef.requireLink(text) }
    #expect(untilKind(text) != Wait.Kind.reply.rawValue)
  }

  @Test(arguments: ["2h", "", "https://example.slack.com/archives/C0EXAMPLE01"])
  func theRefusalSaysHowToGetALink(_ text: String) {
    let error = #expect(throws: APIError.self) { try SlackThreadRef.requireLink(text) }

    #expect(error?.description.contains("Copy link") == true, "\(String(describing: error))")
  }
}
