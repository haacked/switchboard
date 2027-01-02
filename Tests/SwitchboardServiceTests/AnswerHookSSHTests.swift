import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A shell that answers every command with one status.
private final class FixedShell: HostShell, @unchecked Sendable {
  let status: Int32

  init(status: Int32) { self.status = status }

  let pid: Int32 = 0
  let isRunning = true
  let isOpen = true
  let ready: RemoteShellProtocol.Ready? = nil

  func run(
    _ argv: [String], env: [String: String]?, input: Data?, timeout: Double?, deadline: Double?, sendBy: Date?
  ) throws -> RemoteResult {
    RemoteResult(status: status, stdout: Data(), stderr: Data())
  }

  func close() {}
}

/// A test that requires `AnswerHookSSH.ran` relies on it to show that the armed command passed.
@Suite struct AnswerHookSSHTests {
  private static let armed = RemoteShellProtocol.exists("/work")

  struct Answer: CustomTestStringConvertible, Sendable {
    var testDescription: String
    var command: [String]
    var status: Int32
    var runs: Bool
  }

  static let answers = [
    Answer(testDescription: "the armed command passes", command: armed, status: 0, runs: true),
    Answer(
      testDescription: "the armed command says no", command: armed, status: RemoteShellProtocol.noStatus, runs: false),
    Answer(testDescription: "the armed command's timeout ends it", command: armed, status: 143, runs: false),
    Answer(testDescription: "the armed command fails", command: armed, status: 1, runs: false),
    Answer(
      testDescription: "another command with the same folder passes",
      command: RemoteShellProtocol.isFolder("/work"), status: 0, runs: false),
    Answer(
      testDescription: "the armed command for another folder passes",
      command: RemoteShellProtocol.exists("/work/below"), status: 0, runs: false),
  ]

  private func send(_ command: [String], status: Int32, through ssh: AnswerHookSSH) throws {
    let shell = AnswerHookShell(FixedShell(status: status), hook: ssh)
    _ = try shell.run(command, env: nil, input: nil, timeout: nil, deadline: nil)
  }

  @Test(arguments: answers)
  func theHookRunsOnlyAfterTheArmedCommandPassed(answer: Answer) throws {
    let ssh = AnswerHookSSH()
    var runs = 0
    ssh.afterAnswer(to: Self.armed) { runs += 1 }

    try send(answer.command, status: answer.status, through: ssh)

    #expect(ssh.ran == answer.runs)
    #expect(runs == (answer.runs ? 1 : 0))
  }

  @Test func theHookRunsOnce() throws {
    let ssh = AnswerHookSSH()
    var runs = 0
    ssh.afterAnswer(to: Self.armed) { runs += 1 }

    try send(Self.armed, status: 0, through: ssh)
    try send(Self.armed, status: 0, through: ssh)

    #expect(runs == 1)
  }

  @Test func aRefusalBeforeTheSendFailsOnlyTheNextCommandThatMatches() throws {
    let ssh = AnswerHookSSH()
    ssh.beforeSend(where: { $0 == Self.armed }) { try Unsent.shellBusy.refuse(on: $0) }

    try send(RemoteShellProtocol.exists("/other"), status: 0, through: ssh)
    #expect(!ssh.ran)
    #expect(throws: HostCommandNotSent.self) { try send(Self.armed, status: 0, through: ssh) }

    #expect(ssh.ran)
    try send(Self.armed, status: 0, through: ssh)
  }
}
