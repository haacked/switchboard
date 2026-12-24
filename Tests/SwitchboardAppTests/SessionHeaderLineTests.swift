import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardApp

/// A session in /tmp with no repo, branch, PR, or issue.
private func bareSession() -> SessionSummary { needsItem("s1") }

/// The caption beside the name says whether claude runs, and the permission mode when the session has one.
@Suite struct SessionHeaderLineCaption {
  @Test func saysClaudeIsRunningForALiveSession() {
    #expect(SessionHeaderLine.caption(for: bareSession()) == "claude running")
  }

  @Test func saysClaudeIsStoppedForAStoppedSession() {
    var s = bareSession()
    s.live = false

    #expect(SessionHeaderLine.caption(for: s) == "claude stopped")
  }

  @Test(arguments: ["plan", "auto", "default", "acceptEdits", "bypassPermissions", "dontAsk"])
  func addsThePermissionModeWhenItIsSet(_ mode: String) {
    var s = bareSession()
    s.permissionMode = mode

    #expect(SessionHeaderLine.caption(for: s) == "claude running · \(PermissionMode.title(mode)) mode")
  }

  /// Hook payloads call manual mode `default`. The caption shows the name that Claude Code's status line shows.
  @Test func namesManualModeByItsTitleNotItsRawValue() {
    var s = bareSession()
    s.live = false
    s.permissionMode = PermissionMode.manual

    #expect(SessionHeaderLine.caption(for: s) == "claude stopped · manual mode")
  }

  @Test func addsNoModeWhenItIsNotSet() {
    var s = bareSession()
    s.permissionMode = nil

    #expect(!SessionHeaderLine.caption(for: s).contains("mode"))
  }
}

/// A Codex session's caption names codex where a Claude session's names claude. A Claude session's caption stays as
/// it was before Codex sessions.
@Suite struct SessionHeaderLineCodexCaption {
  func codex(live: Bool) -> SessionSummary {
    var s = bareSession()
    s.agent = .codex
    s.live = live
    return s
  }

  @Test(arguments: [true, false])
  func aCodexSessionsCaptionNamesCodexAndNotClaude(live: Bool) {
    let caption = SessionHeaderLine.caption(for: codex(live: live))

    #expect(caption.localizedCaseInsensitiveContains("codex"))
    #expect(!caption.localizedCaseInsensitiveContains("claude"))
  }

  @Test func aCodexSessionsCaptionSaysWhetherCodexRuns() {
    #expect(SessionHeaderLine.caption(for: codex(live: true)) != SessionHeaderLine.caption(for: codex(live: false)))
  }

  @Test func aCodexSessionsCaptionKeepsThePermissionMode() {
    var s = codex(live: true)
    s.permissionMode = "auto"

    #expect(SessionHeaderLine.caption(for: s).hasSuffix(" · \(PermissionMode.title("auto")) mode"))
  }

  @Test(arguments: [true, false], [nil, "auto", PermissionMode.manual] as [String?])
  func aClaudeSessionsCaptionMatchesTheCaptionWithoutAnAgent(live: Bool, mode: String?) {
    var claude = bareSession()
    claude.live = live
    claude.permissionMode = mode
    var unnamed = claude
    claude.agent = .claude
    unnamed.agent = nil

    #expect(SessionHeaderLine.caption(for: claude) == SessionHeaderLine.caption(for: unnamed))
  }
}
