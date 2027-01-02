import Foundation
import SwitchboardCore
import Testing

/// What a program on a host gets when it writes requests about a session on this Mac to the host's socket itself. sbd
/// can't tell which session such a program belongs to, so it opens no card.
@Suite(.blocking(timeLimit: .seconds(240))) struct LocalStartScopeTests {
  @Test func aProgramOnAHostStartsAndAsksForNothingOnThisMac() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    let mini = try sbd.startOnHost()
    let marker = "local-start-\(UUID().uuidString)"
    let session = JSON.string(mini.id)
    let start: [String: JSON] = ["repository": "acme/widgets", "branch": .string(marker), "prompt": .string(marker)]
    let folder: [String: JSON] = ["path": .string(sbd.work), "name": .string(marker), "prompt": .string(marker)]
    let elsewhere = "can start sessions only on mini"
    /// `refusal` is a text that the error holds, or nil for an op that must refuse the sender itself.
    let requests: [(op: String, args: [String: JSON], refusal: String?)] = [
      ("local-start-ask", start, nil),
      ("local-start-ask", start.merging(["caller": session]) { $1 }, nil),
      ("local-start-ask", start.merging(["host": "local"]) { $1 }, "doesn't take host"),
      ("local-start-ask", start.merging(["account": "x"]) { $1 }, "doesn't take account"),
      ("local-start-pending", ["card": 1], nil),
      ("local-start-pending", ["card": 1, "caller": session], nil),
      ("spawn", start.merging(["host": "local"]) { $1 }, elsewhere),
      ("spawn", start.merging(["host": "other"]) { $1 }, elsewhere),
      ("new", folder.merging(["host": "local"]) { $1 }, elsewhere),
      ("new", folder.merging(["host": "other"]) { $1 }, elsewhere),
      ("answer", ["session": session, "behavior": "allow"], "only you can answer a card"),
      ("answer", ["session": session, "card": 1, "behavior": "deny"], "only you can answer a card"),
    ]
    let before = try sbd.settledEvents().map(\.id)

    for request in requests {
      let answer = try sbd.sendLine(Instance.requestLine(request.op, request.args), to: sbd.hostSocket("mini"))

      let label = "\(request.op) \(JSON.object(request.args).text): \(answer?.text ?? "no answer")"
      let error = answer?["error"]?.string ?? ""
      #expect(answer?["ok"] == false, "\(label)")
      #expect(!error.contains("can't run from mini") || request.op == "answer", "\(label)")
      if let refusal = request.refusal { #expect(error.contains(refusal), "\(label)") }
      #expect(!error.contains(sbd.home.path), "\(label)")
    }

    #expect(try sbd.settledEvents().map(\.id) == before)
    #expect(try sbd.cards().isEmpty)
    #expect(try sbd.client.sessions().map(\.id) == [mini.id])
  }

  /// The default stays: a start that names no host runs on the caller's host.
  @Test func aNewWithNoHostStillStartsOnTheHost() throws {
    let sbd = try Instance.remote(config: Instance.shortHostWait)
    _ = try sbd.startOnHost()

    let answer = try sbd.sendLine(
      Instance.requestLine("new", ["path": "~/sb-box-repo", "name": "default-host"]), to: sbd.hostSocket("mini"),
      timeout: 60)

    #expect(answer?["ok"] == true, "\(answer?.text ?? "no answer")")
    #expect(answer?["result"]?["host"] == "mini")
    #expect(try sbd.cards().isEmpty)
  }
}
