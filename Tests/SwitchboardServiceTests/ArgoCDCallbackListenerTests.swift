import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

private let state = "Zm9vYmFyLWJhei1xdXV4LQ"

/// The status of one request to the listener.
private func request(_ port: Int, _ target: String, method: String = "GET") throws -> Int {
  var r = URLRequest(url: try #require(URL(string: "http://127.0.0.1:\(port)\(target)")), timeoutInterval: 5)
  r.httpMethod = method
  return try httpRequest(r, limit: 5).0
}

/// A listener on a free port whose login ends after the seconds unless a callback ends it sooner.
private func listen(seconds: Double = 10) throws -> (ArgoCDCallbackListener, Int) {
  let port = try #require(LocalPort.free())
  let listener = try ArgoCDCallbackListener(
    port: port, expectedState: state, deadline: Date().addingTimeInterval(seconds))
  return (listener, port)
}

/// Whether a new listener can bind the port within the seconds.
private func portFrees(_ port: Int, within seconds: Double) -> Bool {
  let deadline = Date().addingTimeInterval(seconds)
  repeat {
    if let fd = try? LocalPort.listen(port) {
      close(fd)
      return true
    }
    Thread.sleep(forTimeInterval: 0.02)
  } while Date() < deadline
  return false
}

extension ArgoCDAuthTests {
  @Suite struct ArgoCDCallbackListenerTests {
    @Test func aCallbackWithTheRightStateGivesTheCode() throws {
      let (listener, port) = try listen()

      let status = try request(port, "/callback?code=sbtest-code&state=\(state)")

      #expect(status == 200)
      #expect(try listener.result() == "sbtest-code")
    }

    /// The listener accepts on its own thread, so a browser that comes back before anyone waits still ends the login.
    @Test func aCallbackBeforeTheWaitIsKept() throws {
      let (listener, port) = try listen()
      _ = try request(port, "/callback?code=sbtest-early&state=\(state)")
      Thread.sleep(forTimeInterval: 0.3)

      #expect(try listener.result() == "sbtest-early")
    }

    @Test(arguments: ["POST", "PUT", "DELETE"])
    func aMethodOtherThanGETGets405AndTheLoginKeepsWaiting(_ method: String) throws {
      let (listener, port) = try listen()

      let refused = try request(port, "/callback?code=sbtest-posted&state=\(state)", method: method)
      _ = try request(port, "/callback?code=sbtest-got&state=\(state)")

      #expect(refused == 405)
      #expect(try listener.result() == "sbtest-got")
    }

    @Test(arguments: ["/", "/favicon.ico", "/callback/more?code=c&state=\(state)", "/other?code=c&state=\(state)"])
    func anotherPathGets404AndTheLoginKeepsWaiting(_ target: String) throws {
      let (listener, port) = try listen()

      let missing = try request(port, target)
      _ = try request(port, "/callback?code=sbtest-got&state=\(state)")

      #expect(missing == 404)
      #expect(try listener.result() == "sbtest-got")
    }

    @Test(arguments: [
      "/callback?code=c&state=wrong", "/callback?code=c", "/callback?code=c&state=",
      "/callback?code=c&state=\(state)&state=\(state)", "/callback?state&state=\(state)&code=c",
    ])
    func aWrongStateGets400AndEndsTheLogin(_ target: String) throws {
      let (listener, port) = try listen()

      let status = try request(port, target)

      #expect(status == 400)
      #expect { try listener.result() } throws: { "\($0)".contains("state") }
    }

    /// A later callback with the right state can't revive a login that a wrong state ended.
    @Test func aRightStateAfterAWrongOneDoesNotGiveACode() throws {
      let (listener, port) = try listen()
      _ = try request(port, "/callback?code=c&state=wrong")
      _ = try? request(port, "/callback?code=sbtest-late&state=\(state)")

      #expect(throws: (any Error).self) { try listener.result() }
    }

    @Test func anIdPErrorGets400AndEndsTheLoginWithItsText() throws {
      let (listener, port) = try listen()

      let status = try request(port, "/callback?error=access_denied&error_description=User%20cancelled&state=\(state)")

      #expect(status == 400)
      #expect { try listener.result() } throws: {
        "\($0)".contains("access_denied") && "\($0)".contains("User cancelled")
      }
    }

    @Test func theDeadlineEndsTheLogin() throws {
      let (listener, _) = try listen(seconds: 1)
      let start = Date()

      #expect(throws: (any Error).self) { try listener.result() }
      #expect(Date().timeIntervalSince(start) < 5)
    }

    @Test func cancelEndsTheLoginWithItsError() throws {
      let (listener, _) = try listen()

      listener.cancel(APIError("sbtest replaced"))

      #expect { try listener.result() } throws: { "\($0)".contains("sbtest replaced") }
    }

    /// A cancelled login releases its port.
    @Test func cancelFreesThePort() throws {
      let (listener, port) = try listen()

      listener.cancel(APIError("sbtest replaced"))

      #expect(portFrees(port, within: 1))
    }

    /// A connection that never sends a request doesn't keep a cancelled login's port.
    @Test func cancelFreesThePortWhileAConnectionSendsNothing() throws {
      let (listener, port) = try listen()
      let idle = try idleConnection(port)
      defer { close(idle) }
      Thread.sleep(forTimeInterval: 0.5)

      listener.cancel(APIError("sbtest replaced"))

      #expect(portFrees(port, within: 1))
    }

    @Test(arguments: ["success", "wrongState", "idpError", "deadline"])
    func theListenerFreesThePortWhenTheLoginEnds(_ ending: String) throws {
      let (listener, port) = try listen(seconds: ending == "deadline" ? 1 : 10)
      switch ending {
      case "success": _ = try request(port, "/callback?code=c&state=\(state)")
      case "wrongState": _ = try request(port, "/callback?code=c&state=wrong")
      case "idpError": _ = try request(port, "/callback?error=access_denied&state=\(state)")
      default: break
      }
      _ = try? listener.result()

      #expect(portFrees(port, within: 1))
    }

    @Test func aHeldPortThrowsThePortInUseMessage() throws {
      let holder = try LocalPort.listen(0)
      defer { close(holder) }
      let port = try #require(boundPort(holder))

      #expect {
        _ = try ArgoCDCallbackListener(port: port, expectedState: state, deadline: Date().addingTimeInterval(5))
      } throws: {
        "\($0)".contains(
          "127.0.0.1:\(port) is in use, so sbd can't receive the login. Close what holds it (lsof -i :\(port)) and run sb argocd login again"
        )
      }
    }

    /// The listener's answers carry no code into the page that the browser shows.
    @Test func theSuccessPageHoldsNoCode() throws {
      let (listener, port) = try listen()
      var r = URLRequest(
        url: try #require(URL(string: "http://127.0.0.1:\(port)/callback?code=sbtest-code-page&state=\(state)")))
      r.timeoutInterval = 5

      let (_, _, body) = try httpRequest(r, limit: 5)

      #expect(!String(decoding: body, as: UTF8.self).contains("sbtest-code-page"))
      #expect(try listener.result() == "sbtest-code-page")
    }
  }
}
