import Foundation
import SwitchboardCore
import Testing

@Suite(.blocking(timeLimit: .seconds(120))) struct SignalOrderTests {
  /// kqueue reports pending signals in the order they came. Linux reports the lowest number first.
  /// The proxy holds the answer that has the new wait, so both signals arrive before sb takes either.
  @Test(
    arguments: [(SIGTERM, SIGHUP, 143), (SIGHUP, SIGTERM, 129)] as [(Int32, Int32, Int32)])
  func theFirstOfTwoSignalsSetsTheExitCode(_ first: Int32, _ second: Int32, _ status: Int32) throws {
    let sbd = try Instance()
    let s = try sbd.idleSession()
    let proxy = try HoldingProxy(sbd, holding: #""then":"caller""#)
    let blocked = try BackgroundSb(
      sbd, ["wait", s.id, "--block", "--kind", "manual", "--note", "ask Alex"], env: ["SB_HOME": proxy.home.path])

    try sbd.waitFor("sbd's answer to the wait request") { proxy.isHolding }
    kill(blocked.pid, first)
    kill(blocked.pid, second)
    proxy.release()
    let r = try blocked.finish(within: 15)

    #expect(blocked.terminationReason == .exit)
    #expect(r.status == status, Comment(rawValue: r.stderr))
    #expect(try sbd.get(s.id).waits.isEmpty)
  }
}
