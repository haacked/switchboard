import Foundation
import SwitchboardCore
import Testing

/// A session on a host that ends a turn while a background job runs. sbd's last read of the host's processes began
/// before the job, because the tick runs only when the test moves the clock.
@Suite(.blocking(timeLimit: .seconds(180))) struct RemoteJobMergeTests {
  /// The file on the box that holds the job's pid.
  private static let jobPid = "ssh-stub/home/.sb/job.pid"

  @Test func aJobThatStartedAfterTheLastReadOfTheHostHoldsReadyToMerge() throws {
    let github = try FakeGitHub()
    let sbd = try Instance.remoteForRemoval(
      host: ["repos": [.init(stringLiteral: MergeTests.charts): "~/sb-box-repo"]],
      config: Instance.gitHubConfig(github).merging(["tickSeconds": 3600]) { $1 })
    try sbd.makeBoxRepoWithOrigin(url: "git@github.com:\(MergeTests.charts).git")
    let s = try sbd.id(
      of: sbd.newOnHost("~/sb-box-repo", "--branch", MergeTests.branch, "--prompt", "hello"))
    try sbd.waitFor(s, "the first reply on the box", timeout: 30) { $0.lastReply == "Done: hello" }
    try sbd.waitFor("a read of the host that shows claude") {
      try sbd.advanceClock(1)
      return try sbd.get(s).claudePid != nil
    }
    try sbd.poll(all: true)
    try sbd.waitFor(s, "Ready to merge") { $0.state == .readyToMerge }

    try sbd.sb("send", s, "background 100 held")
    let held = try sbd.waitFor(s, "the turn that starts the job") { $0.lastReply == "Started a job of 100 s." }
    defer { sbd.stubPid(Self.jobPid).map { _ = kill($0, SIGTERM) } }

    #expect(held.state == .waiting, "\(held.reason)")
    #expect(held.backgroundJobs == 1)
    let refused = try sbd.run(["merge", s])
    #expect(refused.status != 0)
    #expect(refused.stderr.contains("isn't ready to merge"), "\(refused.stderr)")

    // The read that a tick starts shows the job, and the next tick counts it.
    for _ in 0..<5 {
      try sbd.advanceClock(1)
      usleep(300_000)
    }
    #expect(try sbd.get(s).backgroundJobs == 1)
    #expect(try sbd.get(s).state == .waiting)

    try sbd.endJob(Self.jobPid)
    try sbd.waitFor("a read of the host without the job") {
      try sbd.advanceClock(1)
      return try sbd.get(s).backgroundJobs == nil
    }
    try sbd.advanceClock(Attention.jobReportMs)
    #expect(try sbd.get(s).state == .readyToMerge)
  }
}
