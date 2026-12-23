@testable import SwitchboardCore

/// Example links of each kind that the link tests share. Every workspace, channel, and id is made up.
public enum LinkFixtures {
  public static let channel = "C0EXAMPLE01"
  public static let dmChannel = "D0EXAMPLE01"
  /// The ts of a thread's first message, and the `p` segment of its link.
  public static let rootTs = "1794965000.000100"
  public static let rootP = "p1794965000000100"
  /// The ts of a reply in that thread, and the `p` segment of its link.
  public static let replyTs = "1794965246.462679"
  public static let replyP = "p1794965246462679"

  public static let slackRoot = "https://example.slack.com/archives/\(channel)/\(rootP)"
  public static let slackReply =
    "https://example.slack.com/archives/\(channel)/\(replyP)?thread_ts=\(rootTs)&cid=\(channel)"
  public static let slackRootKey = "slack:example/\(channel)/\(rootTs)"
  /// The link of the message in the Evidence sample of a `slack_send_message` result.
  public static let slackDM = "https://example.slack.com/archives/\(dmChannel)/\(replyP)"

  public static let linear = "https://linear.app/example/issue/ENG-123/fix-the-flag-cache"
  public static let hex = "0123456789abcdef0123456789abcdef"
  public static let notion = "https://www.notion.so/example/Q4-Plan-\(hex)"
  public static let googleId = "1AbCdEfGhIjKlMnOpQrStUvWxYz_-0123456789"
  public static let google = "https://docs.google.com/document/d/\(googleId)/edit?usp=sharing"
  public static let grafana = "https://grafana.example.com/d/abc123/api-latency?orgId=1&from=now-6h&to=now"

  public static let githubPR = "https://github.com/example/widgets/pull/42"

  /// A second thread, in another channel.
  public static let otherThread = "https://example.slack.com/archives/C0EXAMPLE02/p1794965100000200"
  public static let otherThreadKey = "slack:example/C0EXAMPLE02/1794965100.000200"

  /// The event of an Open of link `link` from Switchboard.
  public static func opened(_ t: Int64, key: String = slackRootKey, link: String = "l1") -> Event {
    event("link-opened", t, ["link": .string(link), "key": .string(key)])
  }
}
