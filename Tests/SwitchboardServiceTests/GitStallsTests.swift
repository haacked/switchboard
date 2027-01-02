import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

@Suite struct GitStallsTests {
  @Test func aStallRefusesAReadWithNoMoreTimeUntilItsRetry() throws {
    try withService { service, home in
      let stalls = GitStalls()
      let repo = SitePath("\(home.path)/r/.git", at: service.mac)
      stalls.record(repo, command: "rev-list", seconds: 30, now: 0)

      #expect(stalls.stall(repo, seconds: 30, now: 1)?.command == "rev-list")
      #expect(stalls.stall(repo, seconds: 5, now: 1) != nil)
      #expect(stalls.stall(repo, seconds: 120, now: 1) == nil, "a read with more time still runs")
      #expect(stalls.stall(repo, seconds: 30, now: GitStalls.retryMs) == nil)
      #expect(stalls.list(now: GitStalls.retryMs).isEmpty)
    }
  }

  /// A shorter timeout during a longer stall neither replaces it nor makes it last longer.
  @Test func aShorterStallLeavesTheLongerOne() throws {
    try withService { service, home in
      let stalls = GitStalls()
      let repo = SitePath("\(home.path)/r/.git", at: service.mac)
      stalls.record(repo, command: "status", seconds: 120, now: 0)
      stalls.record(repo, command: "rev-list", seconds: 30, now: 10)

      #expect(stalls.stall(repo, seconds: 120, now: 20)?.command == "status")
      #expect(stalls.list(now: 20).map(\.seconds) == [120])
      #expect(stalls.stall(repo, seconds: 120, now: GitStalls.retryMs) == nil)
    }
  }

  /// The stall is of a read that asked for 120 s and got 5 s, as in a request with little time left.
  @Test(
    arguments: [
      (asked: 120.0, seconds: 5.0, refused: true), (30, 5, true), (5, 5, true), (120, 6, false), (30, 30, false),
      (150, 5, false),
    ])
  func aReadThatAsksForMoreTimeOrGetsMoreRuns(asked: Double, seconds: Double, refused: Bool) throws {
    try withService { service, home in
      let stalls = GitStalls()
      let repo = SitePath("\(home.path)/r/.git", at: service.mac)
      stalls.record(repo, command: "status", asked: 120, seconds: 5, now: 0)

      #expect((stalls.stall(repo, asked: asked, seconds: seconds, now: 1) != nil) == refused)
    }
  }

  /// Each of the two reads failed with its own time, so the stall refuses whatever either one alone refuses.
  @Test(arguments: [true, false])
  func twoStallsOfOneRepoKeepTheLargerTimes(requestFirst: Bool) throws {
    try withService { service, home in
      let stalls = GitStalls()
      let repo = SitePath("\(home.path)/r/.git", at: service.mac)
      let records = [
        { stalls.record(repo, command: "status", asked: 120, seconds: 5, now: 0) },
        { stalls.record(repo, command: "rev-list", seconds: 30, now: 0) },
      ]
      for record in requestFirst ? records : records.reversed() { record() }

      #expect(stalls.list(now: 1).map(\.command) == ["rev-list"])
      #expect(stalls.stall(repo, seconds: 30, now: 1) != nil)
      #expect(stalls.stall(repo, asked: 120, seconds: 5, now: 1) != nil)
      #expect(stalls.stall(repo, seconds: 31, now: 1) == nil)
    }
  }

  /// A slow remote says nothing about the local repo, so the repo's other git reads still run.
  @Test func aNetworkCommandThatRunsPastItsLimitRecordsNoStall() throws {
    try withService { service, home in
      let r = try service.runGit(
        home.path, ["-c", "alias.wait=!exec sleep 5", "wait"], at: service.mac, limit: .network(seconds: 1))

      #expect(r.timedOut)
      #expect(service.gitStalls.list(now: nowMs()).isEmpty)
    }
  }

  /// Every worktree of a repo shares its packs, so a stall in one worktree, or in a folder below it, is a stall in all
  /// of them.
  @Test func aWorktreeAndItsMainCheckoutShareOneRepo() throws {
    try withService { service, home in
      let main = "\(home.path)/main"
      let linked = "\(home.path)/linked"
      func git(_ args: String...) throws {
        let r = try runCommand("/usr/bin/git", args)
        if r.status != 0 { throw APIError("git \(args.joined(separator: " ")): \(r.stderr)") }
      }
      try git("init", "-q", main)
      try git(
        "-C", main, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", "commit", "-q",
        "--allow-empty", "-m", "one")
      try git("-C", main, "worktree", "add", "-q", linked)
      let stalls = GitStalls()

      let real = { (p: SitePath) in URL(fileURLWithPath: p.path).resolvingSymlinksInPath().path }
      #expect(real(stalls.repo(of: linked, at: service.mac)) == real(SitePath("\(main)/.git", at: service.mac)))
      #expect(real(stalls.repo(of: main, at: service.mac)) == real(SitePath("\(main)/.git", at: service.mac)))
      try FileManager.default.createDirectory(atPath: "\(linked)/Sources/a", withIntermediateDirectories: true)
      #expect(
        real(stalls.repo(of: "\(linked)/Sources/a", at: service.mac)) == real(SitePath("\(main)/.git", at: service.mac))
      )
    }
  }

  /// A poll is late from the start of the poll that runs, else from the last finish. With the timer off, none is.
  @Test func thePollIsLateFromTheStartOfThePollThatRuns() throws {
    try withService { service, _ in
      func poller(pollSeconds: Double) -> GitHubPoller {
        var settings = service.config.github
        settings.pollSeconds = pollSeconds
        return GitHubPoller(
          service: service, settings: settings, depot: service.config.depot, trunk: service.config.trunk)
      }
      let late = PollHealth.stalledAfterMs(pollSeconds: 30)
      let p = poller(pollSeconds: 30)
      p.progress.withLock { $0 = .init(started: 1000, finished: 500, step: "git status in /w") }

      let onTime = p.health(now: 1000 + late)
      #expect(onTime.stalledSince == nil)
      #expect(onTime.step == nil, "a poll that isn't late names no step")
      let stalled = p.health(now: 1001 + late)
      #expect(stalled.stalledSince == 1000)
      #expect(stalled.step == "git status in /w")
      #expect(stalled.lastPoll == 500)

      p.progress.withLock { $0 = .init(started: nil, finished: 500, step: nil) }
      #expect(p.health(now: 501 + late).stalledSince == 500)

      let off = poller(pollSeconds: 0)
      off.progress.withLock { $0 = .init(started: 1000, finished: nil, step: nil) }
      #expect(off.health(now: 1001 + late).stalledSince == nil)
    }
  }
}
