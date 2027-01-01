import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// git ends a name that it prints with one line feed. Every byte before that one belongs to the name.
@Suite struct GitPrintedNameTests {
  @Test(
    arguments: [
      ("main\n", "main"), ("ledger \n", "ledger "), ("ledger\r\n", "ledger\r"), ("ledger\n\n", "ledger\n"),
      ("ledger\r\n\n", "ledger\r\n"), ("ledger\u{a0}\n", "ledger\u{a0}"), ("ledger\r", "ledger\r"),
      ("ledger", "ledger"), ("\n", ""), ("", ""),
    ])
  func onlyTheLastLineFeedGoes(printed: String, name: String) {
    let result = CommandResult(status: 0, stdout: printed, stderr: "")

    #expect(Array(Service.branchName(result).utf8) == Array(name.utf8))
  }
}
