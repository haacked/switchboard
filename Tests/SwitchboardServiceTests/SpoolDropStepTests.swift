import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// Runs the shim's `spool_drop` with `os.fsync`, `os.replace`, and the append wrapped. Each wrapped call prints the
/// step that it finished, or for `rename` the step that it starts, on stdout. The append flushes after each line and
/// prints `appended <n>`. A sync of the folder while the set-aside file has no name in it prints `synced the folder
/// without spool-unknown.jsonl`. At the step that the arguments name, the probe runs the actions, which `+` joins:
/// `kill` kills the shim, `delete`, `replace`, `move`, and `empty` change the set-aside file, `empty-spool` empties
/// the spool in place, and `fail` raises as a failed call does. The arguments are the shim's path, the step, the
/// actions, and the arguments of `spool-drop`.
private let stepProbe = #"""
  import os, sys
  shim, step, action = sys.argv[1:4]
  scope = {"__name__": "shim", "__file__": shim}
  exec(compile(open(shim).read(), shim, "exec"), scope)
  home = os.environ["SB_HOME"]
  aside = os.path.join(home, "spool-unknown.jsonl")
  fsync, replace, fdopen = os.fsync, os.replace, os.fdopen
  def at(here):
      sys.stdout.write(here + "\n")
      sys.stdout.flush()
      if here != step:
          return
      actions = action.split("+")
      if "kill" in actions:
          os.kill(os.getpid(), 9)
      if "delete" in actions:
          os.unlink(aside)
      if "replace" in actions:
          with open(aside + ".new", "wb") as other:
              other.write(b"another file\n")
          replace(aside + ".new", aside)
      if "move" in actions:
          replace(aside, aside + ".moved")
      if "empty" in actions:
          os.truncate(aside, 0)
      if "empty-spool" in actions:
          os.truncate(os.path.join(home, "spool.jsonl"), 0)
      if "fail" in actions:
          raise OSError("the test fails this step")
  def probed_fsync(fd):
      fsync(fd)
      info = os.fstat(fd)
      names = [name for name in os.listdir(home) if os.path.samestat(os.lstat(os.path.join(home, name)), info)]
      if names:
          at("synced " + names[0])
      elif not os.path.samestat(os.stat(home), info):
          at("synced no name")
      elif os.path.lexists(aside):
          at("synced the folder")
      else:
          # This sync does not make the name of the set-aside file durable.
          at("synced the folder without spool-unknown.jsonl")
  def probed_replace(source, target):
      at("rename")
      replace(source, target)
      at("renamed")
  class Append:
      def __init__(self, out):
          self.out = out
      def __enter__(self):
          return self
      def __exit__(self, *error):
          self.out.close()
      def write(self, data):
          self.out.write(data)
      def writelines(self, lines):
          for number, line in enumerate(lines, 1):
              self.out.write(line)
              self.out.flush()
              at("appended %d" % number)
  def probed_fdopen(fd, *arguments, **options):
      return Append(fdopen(fd, *arguments, **options))
  os.fsync, os.replace, os.fdopen = probed_fsync, probed_replace, probed_fdopen
  status = 1
  try:
      if scope["spool_drop"](sys.argv[4:]) is not None:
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

  /// Runs the drop that sbd sends for the prefix, with the actions at the step. `steps` holds the steps that ran.
  fileprivate func drop(
    _ prefix: Data = covered, setAside numbers: [Int], keep: [Int] = [], at step: String, _ action: String
  ) throws -> (result: CommandResult, steps: [String]) {
    let request = self.request(prefix, setAside: numbers, keep: keep)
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
  ["synced spool.jsonl.drop", "synced the folder", "appended 1", "synced spool-unknown.jsonl", "rename"].flatMap {
    step in
    [nil, spoolLine(90, session: "gone")].map { FailingStep(step: step, numbers: [1], old: $0) }
  } + ["synced spool.jsonl.drop", "rename"].map { FailingStep(step: $0, numbers: [], old: nil) }

/// The steps of `sb-shim spool-drop` in their order, and what both files hold when one step fails, when the shim is
/// killed at one, or when the set-aside file changes under it. `stepProbe` stops the shim at exactly that step.
@Suite struct SpoolDropStepTests {
  /// The sync of a file does not make its name durable, so the folder is synced before the spool is replaced, once
  /// the file has its name. It is synced before the append, so a folder that can't be synced costs no copy of the
  /// lines.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func theSetAsideFileAndItsFolderAreSyncedBeforeTheRename(existing: Bool) throws {
    try withDropBench { b in
      try b.write(covered + behind)
      if existing { try b.write(spoolLine(90), to: b.asidePath) }

      let run = try b.drop(setAside: [1], at: "none", "none")

      #expect(run.result.status == 0, "\(run.result.stderr)")
      #expect(
        run.steps == [
          "synced spool.jsonl.drop", "synced the folder", "appended 1", "synced spool-unknown.jsonl", "rename",
          "renamed",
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

  /// Each drop that fails is tried again on the next reconcile. A drop that fails before the lines are synced leaves
  /// no copy of them. A rename that fails leaves one copy for each try, because nothing truncates the set-aside file
  /// once it holds the synced lines. No drop that fails leaves the file that it staged.
  @Test(.timeLimit(.minutes(1)), arguments: failingSteps)
  func aStepThatFailsLosesNoLineAndLeavesNoStagedFile(failing: FailingStep) throws {
    try withDropBench { b in
      try b.write(covered + behind)
      if let old = failing.old { try b.write(old, to: b.asidePath) }
      let copy = failing.step == "rename" && !failing.numbers.isEmpty ? moved : Data()
      var aside = failing.old ?? Data()

      for attempt in 1...2 {
        let run = try b.drop(setAside: failing.numbers, at: failing.step, "fail")

        aside += copy
        #expect(run.result.status != 0, "attempt \(attempt)")
        #expect(run.steps.last == failing.step, "attempt \(attempt) ran \(run.steps)")
        #expect(b.spool == covered + behind, "attempt \(attempt)")
        #expect(b.aside ?? Data() == aside, "attempt \(attempt)")
        #expect(b.type(b.stagedPath) == nil, "attempt \(attempt)")
      }

      let next = try b.drop(covered, setAside: failing.numbers)
      #expect(next.status == 0, "\(next.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside ?? Data() == aside + (failing.numbers.isEmpty ? Data() : moved))
    }
  }

  /// The undo of a failed sync must not extend a file that someone emptied, which would fill it with NUL bytes.
  @Test(.timeLimit(.minutes(1))) func aFileSyncThatFailsLeavesASetAsideFileThatWasEmptiedEmpty() throws {
    try withDropBench { b in
      try b.write(covered + behind)
      try b.write(spoolLine(90), to: b.asidePath)

      let run = try b.drop(setAside: [1], at: "synced spool-unknown.jsonl", "empty+fail")

      #expect(run.result.status != 0)
      #expect(b.spool == covered + behind)
      #expect(b.aside == Data())
    }
  }

  /// Someone empties the spool in place after the lines are synced to the set-aside file, and the drop then fails.
  /// The set-aside file holds the only copy, so the drop must leave the lines in it.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: [
      ("synced spool-unknown.jsonl", "empty-spool+move", false),
      ("synced spool-unknown.jsonl", "empty-spool+move", true),
      ("rename", "empty-spool+fail", false), ("rename", "empty-spool+fail", true),
      ("renamed", "fail", false), ("renamed", "fail", true),
    ])
  func aDropThatFailsAfterTheLinesAreSyncedKeepsThemInTheSetAsideFile(step: String, action: String, existing: Bool)
    throws
  {
    try withDropBench { b in
      let old = existing ? spoolLine(90) : Data()
      try b.write(covered + behind)
      if existing { try b.write(old, to: b.asidePath) }

      let run = try b.drop(setAside: [1], at: step, action)

      #expect(run.result.status != 0)
      #expect(run.steps.last == step, "the shim ran \(run.steps)")
      #expect(b.spool == (step == "renamed" ? behind : Data()))
      // The name check fails because the file has another name, and the lines stay in the file.
      let holder = action.contains("move") ? "\(b.asidePath).moved" : b.asidePath
      #expect(FileManager.default.contents(atPath: holder) == old + moved)
      #expect(b.type(b.stagedPath) == nil)
    }
  }

  /// The numbered line is in the set-aside file from its sync on, and the spool is cut only by the rename.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: ["synced spool.jsonl.drop", "synced the folder", "synced spool-unknown.jsonl", "rename", "renamed"])
  func aKillAtAStepLosesNoNumberedLine(step: String) throws {
    try withDropBench { b in
      let old = spoolLine(90, session: "gone")
      try b.write(covered + behind)
      try b.write(old, to: b.asidePath)

      let run = try b.drop(setAside: [1], at: step, "kill")

      #expect(run.result.status != 0)
      #expect(run.steps.last == step, "the shim ran \(run.steps)")
      let appended = ["synced spool.jsonl.drop", "synced the folder"].contains(step) ? Data() : moved
      #expect(b.spool == (step == "renamed" ? behind : covered + behind))
      #expect(b.aside == old + appended)

      // The next drop appends a second copy of a line that the kill left in both files.
      let next = try b.drop(step == "renamed" ? behind : covered, setAside: [1])
      #expect(next.status == 0, "\(next.stderr)")
      #expect(b.spool == (step == "renamed" ? Data() : behind))
      #expect(b.aside == old + appended + (step == "renamed" ? spoolLine(3, session: "gone") : moved))
    }
  }

  /// The staged file holds the kept lines before the rename, so the spool holds them at every step.
  @Test(
    .timeLimit(.minutes(1)),
    arguments: ["synced spool.jsonl.drop", "appended 1", "synced spool-unknown.jsonl", "rename", "renamed"],
    ["fail", "kill"])
  func aDropThatEndsAtAStepLosesNoKeptLine(step: String, action: String) throws {
    try withDropBench { b in
      let kept = [Data("not json\n".utf8), spoolLine(4)]
      let prefix = kept[0] + covered + kept[1] + spoolLine(5)
      try b.write(prefix + behind)

      let run = try b.drop(prefix, setAside: [2], keep: [0, 3], at: step, action)

      #expect(run.result.status != 0)
      #expect(run.steps.last == step, "the shim ran \(run.steps)")
      #expect(b.spool == (step == "renamed" ? kept[0] + kept[1] : prefix) + behind)
    }
  }

  /// A kill inside the append leaves the first of two numbered lines in the set-aside file. The spool still holds
  /// both, and the next drop appends both.
  @Test(.timeLimit(.minutes(1)), arguments: [false, true])
  func aKillAfterTheFirstOfTwoAppendedLinesLeavesBothInTheSpool(existing: Bool) throws {
    try withDropBench { b in
      let old = existing ? spoolLine(90, session: "gone") : Data()
      let (first, second) = (spoolLine(1, session: "gone"), spoolLine(2, session: "gone"))
      let prefix = spoolLine(0) + first + second
      try b.write(prefix + behind)
      if existing { try b.write(old, to: b.asidePath) }

      let run = try b.drop(prefix, setAside: [1, 2], at: "appended 1", "kill")

      #expect(run.result.status != 0)
      #expect(run.steps.last == "appended 1", "the shim ran \(run.steps)")
      #expect(b.spool == prefix + behind)
      #expect(b.aside == old + first)

      let next = try b.drop(prefix, setAside: [1, 2])
      #expect(next.status == 0, "\(next.stderr)")
      #expect(b.spool == behind)
      #expect(b.aside == old + first + first + second)
    }
  }
}
