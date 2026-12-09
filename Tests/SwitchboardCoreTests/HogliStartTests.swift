import Foundation
import Testing

@testable import SwitchboardCore

/// A workspace name, its owner, and the argv that starts it.
struct HogliCase: CustomTestStringConvertible, Sendable {
  var workspace: String
  var owner: String
  var create: Bool
  var argv: [String]

  var testDescription: String { "\(workspace)\(create ? " (create)" : "")" }
}

/// A workspace that sbd must not hand to hogli, with its owner.
struct RefusedWorkspace: CustomTestStringConvertible, Sendable {
  var label: String
  var workspace: String
  var owner: String
  var create: Bool = false

  var testDescription: String { label }
}

private let us = "us-east-1"
private let eu = "eu-central-1"

private let started: [HogliCase] = [
  HogliCase(
    workspace: "devbox-tester", owner: "tester", create: false, argv: ["devbox:start", "@tester", "--region", us]),
  HogliCase(
    workspace: "devbox-tester-eu", owner: "tester", create: false, argv: ["devbox:start", "@tester", "--region", eu]),
  HogliCase(
    workspace: "devbox-tester-api", owner: "tester", create: false, argv: ["devbox:start", "api", "--region", us]),
  HogliCase(
    workspace: "devbox-tester-api-eu", owner: "tester", create: false, argv: ["devbox:start", "api", "--region", eu]),
  HogliCase(
    workspace: "devbox-tester-x-eu", owner: "tester", create: false, argv: ["devbox:start", "x", "--region", eu]),
  HogliCase(
    workspace: "devbox-tester-feat-login-2", owner: "tester", create: false,
    argv: ["devbox:start", "feat-login-2", "--region", us]),
  HogliCase(
    workspace: "devbox-phil-h", owner: "phil-h", create: false, argv: ["devbox:start", "@phil-h", "--region", us]),
  HogliCase(
    workspace: "devbox-phil-h-api", owner: "phil-h", create: false, argv: ["devbox:start", "api", "--region", us]),
  HogliCase(
    workspace: "devbox-qa-eu", owner: "qa-eu", create: false, argv: ["devbox:start", "@qa-eu", "--region", us]),
  HogliCase(
    workspace: "devbox-qa-eu-eu", owner: "qa-eu", create: false, argv: ["devbox:start", "@qa-eu", "--region", eu]),
  HogliCase(
    workspace: "devbox-qa-eu-api", owner: "qa-eu", create: false, argv: ["devbox:start", "api", "--region", us]),
  HogliCase(
    workspace: "devbox-qa-eu-api-eu", owner: "qa-eu", create: false, argv: ["devbox:start", "api", "--region", eu]),
  HogliCase(
    workspace: "devbox-tester-feat-x", owner: "tester", create: true,
    argv: ["devbox:start", "feat-x", "--no-start-app", "--region", us]),
  HogliCase(
    workspace: "devbox-tester-feat-x-eu", owner: "tester", create: true,
    argv: ["devbox:start", "feat-x", "--no-start-app", "--region", eu]),
]

@Suite struct HogliStartTests {
  @Test func theDefaultBoxStartsAsTheOwnersDefaultInUsEast1() throws {
    #expect(
      try HogliStart.argv(workspace: "devbox-tester", owner: "tester", create: false) == [
        "devbox:start", "@tester", "--region", us,
      ])
  }

  @Test func theDefaultEuBoxStartsAsTheOwnersDefaultInEuCentral1() throws {
    #expect(
      try HogliStart.argv(workspace: "devbox-tester-eu", owner: "tester", create: false) == [
        "devbox:start", "@tester", "--region", eu,
      ])
  }

  @Test func aLabeledBoxStartsWithItsLabel() throws {
    #expect(
      try HogliStart.argv(workspace: "devbox-tester-api", owner: "tester", create: false) == [
        "devbox:start", "api", "--region", us,
      ])
  }

  @Test func aLabeledEuBoxStartsWithItsLabelInEuCentral1() throws {
    #expect(
      try HogliStart.argv(workspace: "devbox-tester-api-eu", owner: "tester", create: false) == [
        "devbox:start", "api", "--region", eu,
      ])
  }

  @Test func createAddsNoStartApp() throws {
    #expect(
      try HogliStart.argv(workspace: "devbox-tester-feat-x", owner: "tester", create: true) == [
        "devbox:start", "feat-x", "--no-start-app", "--region", us,
      ])
  }

  @Test(arguments: started)
  func eachNameShapeGivesTheArgvThatHogliResolvesBackToIt(shape: HogliCase) throws {
    #expect(try HogliStart.argv(workspace: shape.workspace, owner: shape.owner, create: shape.create) == shape.argv)
  }

  /// hogli resolves a target as a label or `@user`. A full name passed as a label names another workspace, so the
  /// argv never holds the workspace's own name.
  @Test(arguments: started)
  func theArgvNeverHoldsTheFullWorkspaceName(shape: HogliCase) throws {
    let argv = try HogliStart.argv(workspace: shape.workspace, owner: shape.owner, create: shape.create)

    #expect(!argv.contains(shape.workspace))
  }

  @Test func aWorkspaceOfAnotherOwnerThrowsAndSaysSbdStartsOnlyHoglisDevboxes() {
    do {
      let argv = try HogliStart.argv(workspace: "devbox-other-x", owner: "tester", create: false)
      Issue.record("devbox-other-x gave \(argv)")
    } catch {
      #expect("\(error)".contains("sbd starts only hogli's devboxes"), "\(error)")
    }
  }

  @Test(arguments: [
    RefusedWorkspace(label: "another owner's labeled box", workspace: "devbox-other-x", owner: "tester"),
    RefusedWorkspace(label: "another owner's default box", workspace: "devbox-other", owner: "tester"),
    RefusedWorkspace(label: "a name that only starts with the owner", workspace: "devbox-testerx", owner: "tester"),
    RefusedWorkspace(label: "a longer owner's box", workspace: "devbox-tester2-api", owner: "tester"),
    RefusedWorkspace(label: "an empty label", workspace: "devbox-tester-", owner: "tester"),
    RefusedWorkspace(label: "an empty label in eu", workspace: "devbox-tester--eu", owner: "tester"),
    RefusedWorkspace(label: "a label that starts with a dash", workspace: "devbox-tester--x", owner: "tester"),
    RefusedWorkspace(label: "a label in capitals", workspace: "devbox-tester-API", owner: "tester"),
    RefusedWorkspace(label: "a label with an underscore", workspace: "devbox-tester-a_b", owner: "tester"),
    RefusedWorkspace(label: "the label eu in eu", workspace: "devbox-tester-eu-eu", owner: "tester"),
    RefusedWorkspace(label: "a label that ends in -eu in eu", workspace: "devbox-tester-x-eu-eu", owner: "tester"),
    RefusedWorkspace(label: "no devbox prefix", workspace: "tester-api", owner: "tester"),
    RefusedWorkspace(label: "the bare prefix", workspace: "devbox-", owner: "tester"),
    RefusedWorkspace(label: "an empty name", workspace: "", owner: "tester"),
    RefusedWorkspace(label: "a prefix in capitals", workspace: "Devbox-tester", owner: "tester"),
    RefusedWorkspace(label: "an empty owner", workspace: "devbox-", owner: ""),
    RefusedWorkspace(label: "an owner that is an option", workspace: "devbox--x", owner: "-x"),
    RefusedWorkspace(label: "a name with a space", workspace: "devbox-tester api", owner: "tester"),
    RefusedWorkspace(label: "a name with a newline", workspace: "devbox-tester-api\n", owner: "tester"),
    RefusedWorkspace(
      label: "another owner's box to create", workspace: "devbox-other-x", owner: "tester", create: true),
  ])
  func refusesAWorkspaceThatIsNotOneOfTheOwnersHogliDevboxes(refused: RefusedWorkspace) {
    #expect(throws: (any Error).self) {
      try HogliStart.argv(workspace: refused.workspace, owner: refused.owner, create: refused.create)
    }
  }
}

/// The output of `hogli devbox:start` that shows its `coder create` made the workspace, as `cli.py` and `coder.py`
/// print it.
@Suite struct HogliCreatedTests {
  private let workspace = "devbox-tester-feat-x"
  private let creating =
    "Creating devbox 'devbox-tester-feat-x' (template=devbox, preset=none, region=us-east-1)...\n"
  private let buildFailed = "\n\u{1B}[31mBuild failed. Full output:\u{1B}[0m\n"
  private let commandError =
    "Encountered an error running \"coder create\", see \"coder create --help\" for more information\n"

  @Test func aCreateWhoseBuildSucceededShowsTheCreation() {
    #expect(HogliStart.created(workspace, output: creating + "Created.\n"))
  }

  @Test func aCreateWhoseBuildFailedShowsTheCreation() {
    let output =
      creating + buildFailed + "==> ⧗ Queued\n" + commandError
      + "error: watch build: InsufficientInstanceCapacity: no capacity\n"
      + "\u{1B}[31mVcpuLimitExceeded: no capacity\u{1B}[0m\n"
    #expect(HogliStart.created(workspace, output: output))
  }

  @Test func aCreateWhoseBuildWatchFailedShowsTheCreation() {
    let output = creating + buildFailed + commandError + "error: Trace=[watch build: fetch: ]\nConnection refused\n"
    #expect(HogliStart.created(workspace, output: output))
  }

  @Test(arguments: [
    "Devbox 'devbox-tester-feat-x' is already running.\n",
    "Starting devbox 'devbox-tester-feat-x'...\nerror: watch build: failed\n",
    "\u{1B}[31m--start-app and --no-start-app only apply when a devbox is created.\u{1B}[0m\n",
    "Creating devbox 'devbox-tester-feat-x' (template=devbox, preset=none, region=us-east-1)...\n",
    "Creating devbox 'devbox-tester-feat-x' (template=devbox, preset=none, region=us-east-1)...\n\nBuild failed. Full output:\n"
      + "error: Trace=[create workspace: ]\nWorkspace \"devbox-tester-feat-x\" already exists.\n",
    "Creating devbox 'devbox-tester-feat-x' (template=devbox, preset=none, region=us-east-1)...\n\nBuild failed. Full output:\n"
      + "error: a workspace already exists named \"devbox-tester-feat-x\"\n",
    "Creating devbox 'devbox-tester-feat-x' (template=devbox, preset=none, region=us-east-1)...\n\nBuild failed. Full output:\n"
      + "error: prepare build: template version is invalid\n",
    "Created.\nCreating devbox 'devbox-tester-feat-x' (template=devbox, preset=none, region=us-east-1)...\n",
    "Creating devbox 'devbox-tester-feat-xy' (template=devbox, preset=none, region=us-east-1)...\nCreated.\n",
    "Creating devbox 'devbox-tester-feat' (template=devbox, preset=none, region=us-east-1)...\nCreated.\n",
    "",
  ])
  func anyOtherOutputShowsNoCreation(output: String) {
    #expect(!HogliStart.created(workspace, output: output))
  }
}
