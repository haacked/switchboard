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

/// Callbacks whose state isn't the login's.
private let wrongStates = [
  "/callback?code=c&state=wrong", "/callback?code=c", "/callback?code=c&state=",
  "/callback?code=c&state=\(state)&state=\(state)", "/callback?state&state=\(state)&code=c",
]

/// A listener on a free port whose login ends after the seconds unless a callback ends it sooner.
private func listen(seconds: Double = 10) throws -> (OAuthCallbackListener, Int) {
  let port = try #require(LocalPort.free())
  let listener = try OAuthCallbackListener(
    port: port, expectedState: state, rules: ArgoCDAuth.callbackRules,
    deadline: Date().addingTimeInterval(seconds))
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

    @Test(arguments: wrongStates)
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
        _ = try OAuthCallbackListener(
          port: port, expectedState: state, rules: ArgoCDAuth.callbackRules, deadline: Date().addingTimeInterval(5))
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

private let issuer = "https://auth.example.com/tenant"
private let goodCallback = "/callback?code=sbtest-got&state=\(state)&iss=\(issuer)"

/// Values of `iss` in a callback's query that aren't `issuer` exactly once.
private let wrongIssuers = [
  Named("anotherHost", "iss=https://other.example.com/tenant"),
  Named("anotherPath", "iss=https://auth.example.com/other"),
  Named("onlyTheOrigin", "iss=https://auth.example.com"),
  Named("aTrailingSlash", "iss=\(issuer)/"),
  Named("anotherLetterCase", "iss=https://auth.example.com/Tenant"),
  Named("anotherScheme", "iss=http://auth.example.com/tenant"),
  Named("empty", "iss="),
  Named("withoutAValue", "iss"),
  Named("theSameTwice", "iss=\(issuer)&iss=\(issuer)"),
  Named("theRightOneFirst", "iss=\(issuer)&iss=https://other.example.com"),
  Named("theRightOneLast", "iss=https://other.example.com&iss=\(issuer)"),
  Named("theRightOneAfterOneWithoutAValue", "iss&iss=\(issuer)"),
  Named("aSecondOneWithAnEncodedName", "iss=\(issuer)&%69ss=https://other.example.com"),
]

/// The listener on a port that the OS picks, with the rules that an MCP sign-in changes.
@Suite struct OAuthCallbackListenerTests {
  private func listen(endsOnWrongState: Bool = false, issuer: OAuthCallback.IssuerRule? = nil) throws
    -> OAuthCallbackListener
  {
    var rules = ArgoCDAuth.callbackRules
    rules.endsOnWrongState = endsOnWrongState
    rules.issuer = issuer
    return try OAuthCallbackListener(
      port: 0, expectedState: state, rules: rules, deadline: Date().addingTimeInterval(10))
  }

  /// The status and the page of one callback.
  private func page(_ listener: OAuthCallbackListener, _ target: String) throws -> (status: Int, text: String) {
    let url = try #require(URL(string: "http://127.0.0.1:\(listener.port)\(target)"))
    let (status, _, body) = try httpRequest(URLRequest(url: url, timeoutInterval: 5), limit: 5)
    return (status, String(decoding: body, as: UTF8.self))
  }

  /// The error that ended the wait. It sends a right callback first, because `result` also throws at the deadline. A
  /// wait that is still open takes that callback's code, and the test fails.
  private func endingError(_ listener: OAuthCallbackListener) throws -> String {
    _ = try? request(listener.port, goodCallback)
    do {
      let code = try listener.result()
      throw TestFailure("the wait went on and took the code \(code)")
    } catch let error as TestFailure {
      throw error
    } catch {
      return "\(error)"
    }
  }

  // MARK: The port

  @Test func portZeroReportsThePortThatTakesTheCallback() throws {
    let listener = try listen()

    #expect(listener.port != 0)
    #expect(try request(listener.port, "/callback?code=sbtest-code&state=\(state)") == 200)
    #expect(try listener.result() == "sbtest-code")
  }

  @Test func aSocketThatTheCallerBoundTakesTheCallback() throws {
    let socket = try LocalPort.listen(0)
    let port = try #require(boundPort(socket))
    let listener = try OAuthCallbackListener(
      socket: socket, expectedState: state, rules: ArgoCDAuth.callbackRules, deadline: Date().addingTimeInterval(10))

    #expect(listener.port == port)
    #expect(try request(port, "/callback?code=sbtest-code&state=\(state)") == 200)
    #expect(try listener.result() == "sbtest-code")
  }

  /// `getsockname` fails for a pipe. The read end then gives the end of the file once the write end is closed.
  @Test func aDescriptorWithoutAPortThrowsAndIsClosed() throws {
    var ends: [Int32] = [0, 0]
    try #require(pipe(&ends) == 0)
    defer { close(ends[0]) }
    _ = fcntl(ends[0], F_SETFL, O_NONBLOCK)

    #expect(throws: APIError.self) {
      try OAuthCallbackListener(
        socket: ends[1], expectedState: state, rules: ArgoCDAuth.callbackRules, deadline: Date().addingTimeInterval(5))
    }

    var byte: UInt8 = 0
    #expect(read(ends[0], &byte, 1) == 0)
  }

  @Test func theListenersSocketIsBoundToLoopbackOnly() throws {
    let listener = try listen()
    defer { listener.cancel(APIError("sbtest done")) }

    let addresses = boundAddresses(port: listener.port)

    #expect(!addresses.isEmpty)
    // An IPv6 wildcard socket has another family, and its address isn't in `sin_addr`.
    #expect(addresses.allSatisfy { $0.sin_family == sa_family_t(AF_INET) })
    #expect(addresses.allSatisfy { $0.sin_addr.s_addr == inet_addr("127.0.0.1") })
  }

  /// The addresses of this process's sockets that are bound to the port. macOS doesn't answer SO_ACCEPTCONN, so it takes
  /// every socket. `sockaddr_in6` keeps its port at the same offset as `sockaddr_in`, so a socket of either family shows
  /// up.
  private func boundAddresses(port: Int) -> [sockaddr_in] {
    (0..<getdtablesize()).compactMap { fd in boundPort(fd) == port ? boundAddress(fd) : nil }
  }

  // MARK: A wrong state that doesn't end the wait

  @Test(
    arguments: wrongStates + [
      "/callback?error=access_denied&state=wrong", "/callback?error=access_denied",
    ])
  func aWrongStateGets400AndTheWaitGoesOn(_ target: String) throws {
    let listener = try listen()

    let refused = try request(listener.port, target)
    let taken = try request(listener.port, "/callback?code=sbtest-got&state=\(state)")

    #expect(refused == 400)
    #expect(taken == 200)
    #expect(try listener.result() == "sbtest-got")
  }

  /// The state is checked before the issuer. A page without the right state then can't end the wait with a wrong `iss`.
  @Test(arguments: ["iss=https://other.example.com", "iss=\(issuer)", ""])
  func aWrongStateGoesOnWhateverTheIssuerIs(_ iss: String) throws {
    let listener = try listen(issuer: .init(issuer: issuer, required: true))

    let refused = try request(listener.port, "/callback?code=c&state=wrong&\(iss)")
    _ = try request(listener.port, goodCallback)

    #expect(refused == 400)
    #expect(try listener.result() == "sbtest-got")
  }

  // MARK: The issuer

  @Test(arguments: [issuer, "https%3A%2F%2Fauth.example.com%2Ftenant"], [true, false])
  func theRightIssuerPasses(_ iss: String, _ required: Bool) throws {
    let listener = try listen(issuer: .init(issuer: issuer, required: required))

    #expect(try request(listener.port, "/callback?code=sbtest-code&state=\(state)&iss=\(iss)") == 200)
    #expect(try listener.result() == "sbtest-code")
  }

  @Test func aMissingIssuerPassesWhenItIsNotRequired() throws {
    let listener = try listen(issuer: .init(issuer: issuer, required: false))

    #expect(try request(listener.port, "/callback?code=sbtest-code&state=\(state)") == 200)
    #expect(try listener.result() == "sbtest-code")
  }

  @Test(arguments: wrongIssuers) func withoutAnIssuerRuleAnyIssuerPasses(_ iss: Named<String>) throws {
    let listener = try listen(endsOnWrongState: true)

    #expect(try request(listener.port, "/callback?code=sbtest-code&state=\(state)&\(iss.value)") == 200)
    #expect(try listener.result() == "sbtest-code")
  }

  @Test(arguments: wrongIssuers, [true, false])
  func aWrongIssuerEndsTheWait(_ iss: Named<String>, _ required: Bool) throws {
    let listener = try listen(issuer: .init(issuer: issuer, required: required))

    let status = try request(listener.port, "/callback?code=sbtest-code&state=\(state)&\(iss.value)")

    #expect(status == 400)
    #expect(try !endingError(listener).contains("sbtest-code"))
  }

  @Test func aMissingIssuerEndsTheWaitWhenItIsRequired() throws {
    let listener = try listen(issuer: .init(issuer: issuer, required: true))

    #expect(try request(listener.port, "/callback?code=sbtest-code&state=\(state)") == 400)
    #expect(try !endingError(listener).contains("sbtest-code"))
  }

  /// Another server wrote the text, so neither the page nor the error repeats it.
  @Test(arguments: wrongIssuers + [Named("missing", "")])
  func anErrorBesideAWrongIssuerEndsTheWaitWithoutItsText(_ iss: Named<String>) throws {
    let listener = try listen(issuer: .init(issuer: issuer, required: true))

    let (status, text) = try page(
      listener, "/callback?error=sbtest_error&error_description=sbtest-forged&state=\(state)&\(iss.value)")
    let error = try endingError(listener)

    #expect(status == 400)
    for shown in [text, error] {
      #expect(!shown.contains("sbtest_error") && !shown.contains("sbtest-forged"), "\(shown)")
    }
  }

  @Test func anErrorBesideTheRightIssuerEndsTheWaitWithItsText() throws {
    let listener = try listen(issuer: .init(issuer: issuer, required: true))

    let status = try request(
      listener.port, "/callback?error=access_denied&error_description=User%20cancelled&state=\(state)&iss=\(issuer)")
    let error = try endingError(listener)

    #expect(status == 400)
    #expect(error.contains("access_denied") && error.contains("User cancelled"), "\(error)")
  }
}

private struct TestFailure: Error, CustomStringConvertible {
  let description: String
  init(_ description: String) { self.description = description }
}
