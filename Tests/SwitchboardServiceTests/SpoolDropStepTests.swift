import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// Runs the shim's `spool_drop` with `os.fsync` and `os.replace` wrapped. Each wrapped call prints the step that it
/// finished, or for `rename` the step that it starts, on stdout. At the step that the arguments name, it kills the
/// shim, deletes, replaces, or empties the set-aside file, or raises as a failed call does. The arguments are the shim's path,
/// the step, the action, and the arguments of `spool-drop`.
private let stepProbe = #"""
  import os, sys
  shim, step, action = sys.argv[1:4]
  scope = {"__name__": "shim", "__file__": shim}
  exec(compile(open(shim).read(), shim, "exec"), scope)
  home = os.environ["SB_HOME"]
  aside = os.path.join(home, "spool-unknown.jsonl")
  fsync, replace = os.fsync, os.replace
  def at(here):
      sys.stdout.write(here + "\n")
      sys.stdout.flush()
      if here != step:
          return
      if action == "kill":
          os.kill(os.getpid(), 9)
      elif action == "delete":
          os.unlink(aside)
      elif action == "replace":
          with open(aside + ".new", "wb") as other:
              other.write(b"another file\n")
          replace(aside + ".new", aside)
      elif action.startswith("empty"):
          os.truncate(aside, 0)
      if action.endswith("fail"):
          raise OSError("the test fails this step")
  def probed_fsync(fd):
      fsync(fd)
      info = os.fstat(fd)
      names = [name for name in os.listdir(home) if os.path.samestat(os.lstat(os.path.join(home, name)), info)]
      at("synced " + (names[0] if names else "the folder" if os.path.samestat(os.stat(home), info) else "no name"))
  def probed_replace(source, target):
      at("rename")
      replace(source, target)
      at("renamed")
  os.fsync, os.replace = probed_fsync, probed_replace
  status = 1
  try:
      if scope["spool_drop"](sys.argv[4:]):
          status = 0
  except BaseException as error:
      sys.stderr.write("%s: %s\n" % (type(error).__name__, error))
  sys.stderr.flush()
  os._exit(status)
  """#

private let covered = spoolLine(0) + spoolLine(1, session: "gone")
private let behind = spoolLine(2) + spoolLine(3, session: "gone")
private let moved = spoolLine(1, session: "gone")
private let otherFile = Data("another file\n".utf8)

extension DropBench {
  var stagedPath: String { "\(spoolPath).drop" }

  /// Runs the drop that sbd sends for `covered`, with the action at the step. `steps` holds the steps that ran.
  fileprivate func drop(setAside numbers: [Int], at step: String, _ action: String) throws
    -> (result: CommandResult, steps: [String])
  {
    let request = self.request(covered, setAside: numbers)
    let r = try runCommand(
      python, ["-c", stepProbe, shim, step, action] + request.arguments.dropFirst(), env: environment,
      input: request.input ?? Data(), timeout: 30)
    return (r, r.stdout.split(separator: "\n").map(String.init))
  }
}

/// A step of the drop that fails, for a drop with or without lines to set aside.
struct FailingStep: Sendable, CustomTestStringConvertible {
  let step: String
  let numbers: [Int]
  let old: Data?

  var testDescription: String {
    "\(step), \(numbers.isEmpty ? "no lines to set aside" : "one line to set aside"), "
      + (old == nil ? "no set-aside file" : "a set-aside file")
  }
}

private let failingSteps =
  ["synced spool.jsonl.drop", "synced spool-unknown.jsonl", "synced the folder", "rename"].flatMap { step in
    [nil, spoolLine(90, session: "gone")].map { FailingStep(step: step, numbers: [1], old: $0) }
  } + ["synced spool.jsonl.drop", "rename"].map { FailingStep(step: $0, numbers: [], old: nil) }

/// The steps of `sb-shim spool-drop` in their order, and what both files hold when one step fails, when the shim is
/// killed at one, or when the set-aside file changes under it. `stepProbe` stops the shim at exactly that step.
@Suite struct SpoolDropStepTests {
  /// The sync of a file does not make its name durable, so the folder is synced before the spool is replaced.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func theSetAsideFileAndItsFolderAreSyncedBeforeTheRename(existing: Bool) throws {
    try withDropBench { b in
      try b.write(covered + behind)
      if existing { try b.write(spoolLine(90), to: b.asidePath) }

      let run = try b.drop(setAside: [1], at: "none", "none")

      #expect(run.result.status == 0, "\(run.result.stderr)")
      #expect(
        run.steps == [
          "synced spool.jsonl.drop", "synced spool-unknown.jsonl", "synced the folder", "rename", "renamed",
        ]
      )
      #expect(b.spool == behind)
    }
  }

  /// docs/remote-hosts.md tells the user to delete the file. A file that is deleted, replaced, or emptied after the
  /// shim opened it no longer holds the appended lines under its name, so the spool must keep them.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ("delete", false), ("delete", true), ("replace", false), ("replace", true), ("empty", false), ("empty", true),
    ])
  func aSetAsideFileThatIsDeletedReplacedOrEmptiedDuringTheDropLeavesTheSpoolAsItWas(action: String, existing: Bool)
    throws
  {
    try withDropBench { b in
      try b.write(covered + behind)
      if existing { try b.write(spoolLine(90), to: b.asidePath) }
      let left = action == "delete" ? nil : action == "replace" ? otherFile : Data()

      let run = try b.drop(setAside: [1], at: "synced spool-unknown.jsonl", action)

      #expect(run.result.status != 0, "the shim cut the spool after the set-aside file was gone")
      #expect(b.spool == covered + behind)
      #expect(b.aside == left)
      #expect(b.type(b.stagedPath) == nil)

      let next = try b.drop(covered, setAside: [1])
      #expect(next.status == 0, "\(next.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == (left ?? Data()) + moved)
    }
  }

  /// Each drop that fails is tried again on the next reconcile, so a failed drop must not leave a copy of the lines
  /// or the file that it staged.
  @Test(.timeLimit(.minutes(1)), arguments: failingSteps)
  func aStepThatFailsLeavesBothFilesAsTheyWereAndNoStagedFile(failing: FailingStep) throws {
    try withDropBench { b in
      try b.write(covered + behind)
      if let old = failing.old { try b.write(old, to: b.asidePath) }

      for attempt in 1...2 {
        let run = try b.drop(setAside: failing.numbers, at: failing.step, "fail")

        #expect(run.result.status != 0, "attempt \(attempt)")
        #expect(run.steps.last == failing.step, "attempt \(attempt) ran \(run.steps)")
        #expect(b.spool == covered + behind, "attempt \(attempt)")
        #expect(b.aside ?? Data() == failing.old ?? Data(), "attempt \(attempt)")
        #expect(b.type(b.stagedPath) == nil, "attempt \(attempt)")
      }

      let next = try b.drop(covered, setAside: failing.numbers)
      #expect(next.status == 0, "\(next.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside ?? Data() == (failing.old ?? Data()) + (failing.numbers.isEmpty ? Data() : moved))
    }
  }

  /// The undo of the append must not extend a file that someone emptied, which would fill it with NUL bytes.
  @Test(.timeLimit(.minutes(1))) func aRenameThatFailsLeavesASetAsideFileThatWasEmptiedEmpty() throws {
    try withDropBench { b in
      try b.write(covered + behind)
      try b.write(spoolLine(90), to: b.asidePath)

      let run = try b.drop(setAside: [1], at: "rename", "empty and fail")

      #expect(run.result.status != 0)
      #expect(b.spool == covered + behind)
      #expect(b.aside == Data())
    }
  }

  /// The rename reports a failure after it replaced the spool, as a network file system can. The lines are no longer
  /// in the spool, so they stay in the set-aside file.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aRenameThatFailsAfterItReplacedTheSpoolKeepsTheMovedLines(existing: Bool) throws {
    try withDropBench { b in
      let old = existing ? spoolLine(90) : Data()
      try b.write(covered + behind)
      if existing { try b.write(old, to: b.asidePath) }

      let run = try b.drop(setAside: [1], at: "renamed", "fail")

      #expect(run.result.status != 0)
      #expect(b.spool == behind)
      #expect(b.aside == old + moved)
    }
  }

  /// The numbered line is in the set-aside file from its sync on, and the spool is cut only by the rename.
  @Test(.timeLimit(.minutes(1)), arguments: ["synced spool-unknown.jsonl", "synced the folder", "rename", "renamed"])
  func aKillAtAStepLosesNoNumberedLine(step: String) throws {
    try withDropBench { b in
      let old = spoolLine(90, session: "gone")
      try b.write(covered + behind)
      try b.write(old, to: b.asidePath)

      let run = try b.drop(setAside: [1], at: step, "kill")

      #expect(run.result.status != 0)
      #expect(run.steps.last == step, "the shim ran \(run.steps)")
      #expect(b.spool == (step == "renamed" ? behind : covered + behind))
      #expect(b.aside == old + moved)

      // The next drop appends a second copy of a line that the kill left in both files.
      let next = try b.drop(step == "renamed" ? behind : covered, setAside: [1])
      #expect(next.status == 0, "\(next.stderr)")
      #expect(b.spool == (step == "renamed" ? Data() : behind))
      #expect(b.aside == old + moved + (step == "renamed" ? spoolLine(3, session: "gone") : moved))
    }
  }
}
