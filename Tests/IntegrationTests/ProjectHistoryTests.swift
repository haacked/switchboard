import Foundation
import SwitchboardCore
import Testing

/// `sb project history` over the record that `sb rm` leaves. ServiceProjectHistoryTests covers the request itself.
@Suite(.blocking(timeLimit: .seconds(120))) struct ProjectHistoryTests {
  @Test func historyListsShowsAndForgetsASessionAfterSbRm() throws {
    let sbd = try Instance()
    let s = try sbd.new(prompt: "hello", name: "flag-cache")
    try sbd.waitFor(s.id, "the first reply") { $0.lastReply == "Done: hello" }
    let peer = try sbd.new(name: "peer")
    _ = try addGroup(sbd, "Flags", s.id, peer.id)

    try sbd.sb("rm", s.id)

    // sbd reads the default project from the session whose pane the command runs in.
    let inPane = try WaitActionTests().sbInPane(sbd, of: peer, ["project", "history"])
    #expect(inPane.status == 0, "\(inPane.stderr)")
    for text in [try sbd.sb("project", "history", "Flags"), inPane.stdout] {
      let lines = text.split(separator: "\n")
      #expect(lines.count == 1, "\(lines)")
      #expect(lines.first?.contains(s.id) == true && lines.first?.contains("flag-cache") == true, "\(lines)")
    }
    let shown = try sbd.sb("project", "history", "--show", s.id)
    for text in [s.id, "flag-cache", "Flags", "hello", "Done: hello"] { #expect(shown.contains(text), "\(shown)") }
    let record = try decode(SessionRecord.self, sbd.sb("project", "history", "--show", s.id, "--json"))
    #expect(record.id == s.id)
    #expect(record.prompt == "hello")

    for filter in [["Flags", "--search", "no-such-word"], ["Flags", "--since", "2099-01-01"], ["--no-project"]] {
      let r = try sbd.run(["project", "history"] + filter)
      #expect(r.stdout.contains("No closing records."), "\(filter): \(r.stdout)\(r.stderr)")
    }
    #expect(try sbd.sb("project", "history", "--backfill").contains("added 0 closing records"))

    try sbd.sb("rm", peer.id)
    let newest = try sbd.sb("project", "history", "Flags", "--limit", "1")
    #expect(newest.contains(peer.id) && !newest.contains(s.id), "\(newest)")

    try sbd.sb("project", "history", "--forget", s.id)

    let forgotten = try sbd.run("project", "history", "--show", s.id)
    #expect(forgotten.status != 0)
    #expect(forgotten.stderr.contains(s.id), "\(forgotten.stderr)")
  }

  /// None of these reaches sbd, so no combination deletes a record that the user didn't mean or reads another project.
  @Test func historyRefusesFlagsThatConflict() throws {
    let sbd = try Instance()

    for args in [
      ["--show", "s1", "--forget", "s1"], ["--forget", "s1", "--backfill"], ["--forget", "s1", "--search", "cache"],
      ["Flags", "--forget", "s1"], ["--no-project", "--backfill"], ["Flags", "--no-project"], ["Flags", "Billing"],
      ["--project", "Flags"], ["--limit", "ten"], ["--limit", "0"], ["--forget"],
    ] {
      let r = try sbd.run(["project", "history"] + args)
      #expect(r.status != 0, "\(args) printed \(r.stdout)")
      #expect(!r.stderr.contains("no closing record") && !r.stderr.contains("no project Flags"), "\(args): \(r.stderr)")
    }
  }
}
