import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

@Suite struct ExtensionCredentialTests {
  @Test(arguments: [true, false]) func aRejectedAPIKeyAllowsNoSecondTry(_ afterRetry: Bool) throws {
    let credential = APIKeyCredential(.init(header: "Authorization", prefix: "Bearer ", setting: "token")) {
      "sbtest-key"
    }
    credential.load()

    #expect(!credential.rejected("sbtest-key", afterRetry: afterRetry))
    #expect(try credential.header().value == "Bearer sbtest-key")
  }

  @Test func aLaterLoadFindsTheKeyAfterAFailedRead() {
    let reads = Reads([.failure(APIError("sbtest locked")), .success(nil), .success("sbtest-key")])
    let credential = APIKeyCredential(.init(header: "X-Key", prefix: "", setting: "token")) { try reads.next() }

    credential.load()
    #expect(credential.blocked == .failed("sbtest locked"))
    #expect(throws: APIError.self) { try credential.header() }

    credential.load()
    #expect(credential.blocked == .needsSettings)

    credential.load()
    credential.load()
    #expect(credential.blocked == nil)
    #expect(credential.isSet)
    #expect(reads.left == 0)
  }
}

private final class Reads: @unchecked Sendable {
  private var answers: [Result<String?, APIError>]
  init(_ answers: [Result<String?, APIError>]) { self.answers = answers }
  var left: Int { answers.count }
  func next() throws -> String? { try answers.removeFirst().get() }
}
