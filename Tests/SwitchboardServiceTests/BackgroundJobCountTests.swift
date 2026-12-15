import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// `Service.backgroundJobs` over `ps -axo pid=,ppid=,pgid=,command=` fixtures that `ProcessTable.parse` reads. Claude
/// Code starts `git fsmonitor--daemon run` under a watchdog wrapper, a child of claude that leads its own process group
/// and lives as long as claude. That wrapper is no background job. The fixtures copy its rows from a live Claude Code
/// 2.1.347 session: the wrapper, its git child, and the stopper subshell, which shares the wrapper's command.
@Suite struct BackgroundJobCountTests {
  static let claude = 200

  /// The script that Claude Code's watchdog wrapper runs.
  static let watchdog =
    #"exec 3<&0; "$@" & watcher=$!; (read -r _ <&3; kill 0) & stopper=$!; wait $watcher; kill $stopper"#

  /// The options that Claude Code passes to each git command it runs. Two of them hold the text `fsmonitor`.
  static let gitOptions =
    #"-c protocol.ext.allow=never -c core.alternateRefsCommand=f() { git --git-dir="$1" for-each-ref --format='%(objectname)'; }; f -c submodule.recurse=false -c log.showSignature=false -c format.pretty=medium -c mailmap.blob= -c gc.auto=0 -c maintenance.auto=false -c diff.autoRefreshIndex=false -c hook.applypatch-msg.enabled=false -c hook.pre-applypatch.enabled=false -c hook.post-applypatch.enabled=false -c hook.pre-commit.enabled=false -c hook.pre-merge-commit.enabled=false -c hook.prepare-commit-msg.enabled=false -c hook.commit-msg.enabled=false -c hook.post-commit.enabled=false -c hook.pre-rebase.enabled=false -c hook.post-checkout.enabled=false -c hook.post-merge.enabled=false -c hook.pre-push.enabled=false -c hook.pre-receive.enabled=false -c hook.update.enabled=false -c hook.proc-receive.enabled=false -c hook.post-receive.enabled=false -c hook.post-update.enabled=false -c hook.reference-transaction.enabled=false -c hook.push-to-checkout.enabled=false -c hook.pre-auto-gc.enabled=false -c hook.post-rewrite.enabled=false -c hook.sendemail-validate.enabled=false -c hook.fsmonitor-watchman.enabled=false -c hook.p4-changelist.enabled=false -c hook.p4-prepare-changelist.enabled=false -c hook.p4-post-changelist.enabled=false -c hook.p4-pre-submit.enabled=false -c hook.post-index-change.enabled=false --literal-pathspecs -c core.hooksPath=/dev/null -c core.fsmonitor= -c core.askPass= -c core.quotePath=false -c core.safecrlf=false"#

  static let fsmonitor = "/usr/bin/git \(gitOptions) fsmonitor--daemon run"

  /// The command of the watchdog wrapper that runs `program`.
  static func wrapped(_ program: String) -> String { "/bin/sh -c \(watchdog) sh \(program)" }

  /// A Bash tool shell of Claude Code that runs `script`.
  static func bashTool(_ script: String) -> String {
    "/bin/zsh -c source /Users/u/.claude/shell-snapshots/snapshot-zsh-1765000000000-abcdef.sh 2>/dev/null || true"
      + " && setopt NO_EXTENDED_GLOB 2>/dev/null || true && eval '\(script)' < /dev/null"
      + " && pwd -P >| /var/folders/xy/T/claude-1a2b-cwd"
  }

  static let untilLoop = bashTool("until ! pgrep -f \"bin/test\" >/dev/null; do sleep 30; done")

  /// One process: pid, parent, process group, and command.
  typealias Row = (pid: Int, ppid: Int, pgid: Int, command: String)

  /// claude, which its shell started, and the rows below it.
  static func table(_ rows: [Row]) -> ProcessTable {
    let all: [Row] = [(100, 1, 100, "-zsh"), (claude, 100, claude, "claude --resume x")] + rows
    return ProcessTable.parse(
      all.map { "\($0.pid) \($0.ppid) \($0.pgid) \($0.command)" }.joined(separator: "\n") + "\n")
  }

  /// Claude Code's fsmonitor helper at `pid`: the wrapper, its git child, and the stopper subshell.
  static func helper(at pid: Int) -> [Row] {
    let wrapper = wrapped(fsmonitor)
    return [
      (pid, claude, pid, wrapper),
      (pid + 1, pid, pid, "/Library/Developer/CommandLineTools/usr/bin/git \(gitOptions) fsmonitor--daemon run"),
      (pid + 2, pid, pid, wrapper),
    ]
  }

  static func jobs(_ rows: [Row]) throws -> Int {
    var count = -1
    try withService { service, _ in count = service.backgroundJobs(claude, in: table(rows)) }
    return count
  }

  // MARK: The helper

  @Test func claudeCodesFsmonitorHelperAloneIsNoJob() throws {
    let count = try Self.jobs(Self.helper(at: 300))

    #expect(count == 0)
  }

  @Test func anUntilLoopBesideTheFsmonitorHelperIsOneJob() throws {
    let rows = Self.helper(at: 300) + [(400, Self.claude, 400, Self.untilLoop), (401, 400, 400, "sleep 30")]

    let count = try Self.jobs(rows)

    #expect(count == 1)
  }

  /// Each command leads its own group as a child of claude. It runs the watchdog around a program named git, the
  /// options that Claude Code passes, and `fsmonitor--daemon run`.
  static let theHelper: [Named<String>] = [
    Named("theWatchdogRunningFsmonitorAfterClaudeCodesGitOptionsIsNoJob", wrapped(fsmonitor)),
    Named("theWatchdogRunningFsmonitorDirectlyAfterGitIsNoJob", wrapped("/usr/bin/git fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorAfterOneGitOptionIsNoJob", wrapped("git -c core.fsmonitor= fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorAfterLiteralPathspecsIsNoJob",
      wrapped("/usr/bin/git --literal-pathspecs -c core.fsmonitor= fsmonitor--daemon run")),
    Named(
      "aShellFoundOnThePathRunningTheWatchdogIsNoJob", "sh -c \(watchdog) sh /usr/bin/git fsmonitor--daemon run"),
    Named(
      "theWatchdogRunningAScriptNamedGitAsTheTestsStandInDoesIsNoJob",
      wrapped("/tmp/sbt.Ab12Cd/fsmonitor-123/git fsmonitor--daemon run")),
  ]

  @Test(arguments: theHelper)
  func aGroupLeaderThatIsTheFsmonitorHelperIsNoJob(_ leader: Named<String>) throws {
    let count = try Self.jobs([(300, Self.claude, 300, leader.value)])

    #expect(count == 0)
  }

  // MARK: Group leaders that are not the helper

  /// Each command leads its own group as a child of claude. The helper's rule needs the whole watchdog script after
  /// `-c` as the second word of a command that `sh` runs, then `sh`, a program named git, only options that Claude Code passes, and
  /// `fsmonitor--daemon run` at the end. Each of these breaks one of them and stays a job.
  static let notTheHelper: [Named<String>] = [
    Named("theWatchdogRunningAProgramOtherThanFsmonitorIsAJob", wrapped("/bin/sleep 600")),
    Named(
      "theWatchdogRunningAnotherGitCommandWhoseOptionsNameFsmonitorIsAJob",
      wrapped("/usr/bin/git \(gitOptions) fetch origin")),
    Named("theWatchdogRunningAWordThatStartsWithFsmonitorDaemonIsAJob", wrapped("/usr/bin/git fsmonitor--daemonx run")),
    Named("theWatchdogRunningAWordThatEndsWithFsmonitorDaemonIsAJob", wrapped("/usr/bin/git x-fsmonitor--daemon run")),
    Named("aGroupLeadingFsmonitorWithoutTheWatchdogIsAJob", fsmonitor),
    Named("aShellThatRunsFsmonitorWithoutTheWatchdogIsAJob", "/bin/sh -c \(fsmonitor)"),
    Named(
      "theWatchdogWithoutItsStopperIsAJob",
      #"/bin/sh -c exec 3<&0; "$@" & watcher=$!; wait $watcher sh "# + fsmonitor),
    Named("aScriptThatHoldsTheWatchdogAfterOtherCommandsIsAJob", "/bin/sh -c echo hi; \(watchdog) sh \(fsmonitor)"),
    Named("aBashToolShellThatQuotesTheWatchdogIsAJob", bashTool("\(watchdog) sh \(fsmonitor)")),
    Named("theWatchdogWhoseSecondWordIsNotDashCIsAJob", "/bin/sh -x -c \(watchdog) sh \(fsmonitor)"),
    Named(
      "theWatchdogFetchingABranchNamedFsmonitorDaemonIsAJob",
      wrapped("/usr/bin/git \(gitOptions) fetch origin fsmonitor--daemon")),
    Named(
      "theWatchdogFetchingBranchesNamedFsmonitorDaemonAndRunIsAJob",
      wrapped("/usr/bin/git \(gitOptions) fetch origin fsmonitor--daemon run")),
    Named(
      "theWatchdogCheckingOutANewBranchNamedFsmonitorDaemonIsAJob",
      wrapped("/usr/bin/git checkout -b fsmonitor--daemon run")),
    Named(
      "theWatchdogSwitchingToANewBranchNamedFsmonitorDaemonIsAJob",
      wrapped("/usr/bin/git switch -c fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorWithWordsAfterRunIsAJob",
      wrapped("/usr/bin/git \(gitOptions) fsmonitor--daemon run /tmp/x")),
    Named(
      "theWatchdogRunningAnotherFsmonitorDaemonActionIsAJob",
      wrapped("/usr/bin/git \(gitOptions) fsmonitor--daemon start")),
    Named(
      "theWatchdogRunningAProgramOtherThanGitWithFsmonitorWordsIsAJob", wrapped("/bin/echo fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningAProgramOtherThanGitWithAnOptionAndFsmonitorWordsIsAJob",
      wrapped("/bin/echo -c a=b fsmonitor--daemon run")),
    Named(
      "theWatchdogSwitchingToANewBranchFromFsmonitorDaemonIsAJob",
      wrapped("/usr/bin/git switch -c a=b fsmonitor--daemon run")),
    Named(
      "theWatchdogFetchingFromAPathThatEndsInGitIsAJob",
      wrapped("/usr/bin/git fetch /srv/repos/git fsmonitor--daemon run")),
    Named(
      "theWatchdogFetchingAfterAGitOptionIsAJob", wrapped("/usr/bin/git -c a=b fetch origin fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorAfterAnOptionClaudeCodeDoesNotPassIsAJob",
      wrapped("/usr/bin/git --namespace fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorAfterAnOptionWithoutAValueIsAJob", wrapped("/usr/bin/git -c fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorAfterTwoSpacesIsAJob", wrapped("/usr/bin/git -c a=b  fsmonitor--daemon run")),
    Named(
      "theWatchdogWithAnotherEndingIsAJob",
      #"/bin/sh -c exec 3<&0; "$@" & watcher=$!; (read -r _ <&3; kill 0) & wait sh /usr/bin/git fsmonitor--daemon run"#),
    Named(
      "theWatchdogWhoseNameArgumentIsNotShIsAJob", "/bin/sh -c \(watchdog) zsh /usr/bin/git fsmonitor--daemon run"),
    Named("theWatchdogWithNoProgramBeforeFsmonitorIsAJob", wrapped("fsmonitor--daemon run")),
    Named(
      "aProgramOtherThanAShellWithTheWatchdogAsItsArgumentsIsAJob",
      "/usr/bin/yes -c \(watchdog) sh /usr/bin/git fsmonitor--daemon run"),
    Named(
      "aShellOtherThanShRunningTheWatchdogIsAJob", "/bin/zsh -c \(watchdog) sh /usr/bin/git fsmonitor--daemon run"),
    Named(
      "theWatchdogRunningFsmonitorAfterAnOptionWithAnEmptyNameIsAJob",
      wrapped("/usr/bin/git -c =foo fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorAfterAnOptionThatIsOnlyAnEqualsSignIsAJob",
      wrapped("/usr/bin/git -c = fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorAfterAnOptionThatStartsWithTwoEqualsSignsIsAJob",
      wrapped("/usr/bin/git -c ==foo fsmonitor--daemon run")),
    Named(
      "aShellWhoseSecondWordIsEmptyBeforeTheWatchdogIsAJob",
      "/bin/sh  -c \(watchdog) sh /usr/bin/git fsmonitor--daemon run"),
    Named(
      "theWatchdogRunningFsmonitorAfterAnOptionWhoseEqualsSignCarriesAMarkIsAJob",
      wrapped("/usr/bin/git -c =\u{301}x=a fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningFsmonitorAfterAnOptionWhoseValueIsAMarkIsAJob",
      wrapped("/usr/bin/git -c core.x=\u{301} fsmonitor--daemon run")),
    Named(
      "theWatchdogFetchingWithMarksAfterTheSpacesIsAJob",
      wrapped("/usr/bin/git -c a=b \u{301}fetch \u{301}origin fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningAGitWhosePathHoldsANonASCIILetterIsAJob",
      wrapped("/Users/zo\u{EB}/bin/git fsmonitor--daemon run")),
    Named(
      "theWatchdogRunningAGitWhosePathHoldsASpaceIsAJob",
      wrapped("/Applications/GitHub Desktop.app/Contents/Resources/app/git/bin/git fsmonitor--daemon run")),
    Named(
      "theWatchdogWithAnExtraSpaceBetweenItsStatementsIsAJob",
      "/bin/sh -c "
        + watchdog.replacingOccurrences(of: "watcher=$!; (read", with: "watcher=$!;  (read") + " sh \(fsmonitor)"),
  ]

  @Test(arguments: notTheHelper)
  func aGroupLeaderThatIsNotTheFsmonitorHelperIsOneJob(_ leader: Named<String>) throws {
    let count = try Self.jobs([(300, Self.claude, 300, leader.value)])

    #expect(count == 1)
  }

  /// The rule reads the leader's own command. A job whose child runs fsmonitor is still a job.
  @Test func theWatchdogWhoseChildRunsFsmonitorIsAJob() throws {
    let rows: [Row] = [
      (300, Self.claude, 300, Self.wrapped("/bin/sh /tmp/job.sh")),
      (301, 300, 300, Self.fsmonitor),
    ]

    let count = try Self.jobs(rows)

    #expect(count == 1)
  }
}
