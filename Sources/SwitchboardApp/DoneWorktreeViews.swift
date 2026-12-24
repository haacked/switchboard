import SwiftUI
import SwitchboardCore

extension SessionSummary {
  /// Whether sbd ended the session's panes to remove its worktree and then kept the worktree.
  var keptAfterStop: Bool { doneWorktree?.value.state == .kept && doneWorktree?.value.claudeStopped == true }
}

/// Shows what sbd did with the worktree of a session that was marked Done, and why. It is empty when sbd has nothing to
/// say about the worktree.
struct DoneWorktreeNote: View {
  let session: SessionSummary
  var isOnCard = false

  var body: some View {
    if let text = Self.text(session) {
      CaptionNote(
        text: isOnCard ? Self.cardText(session) ?? text : text, icon: "folder", style: .secondary, fullText: text)
    }
  }

  /// `text` without the worktree's path, which would fill the two lines of a Board card before the cause.
  static func cardText(_ s: SessionSummary) -> String? {
    guard let note = text(s) else { return nil }
    guard !s.cwd.isEmpty else { return note }
    let cwd = "(?<![\\w/.-])" + NSRegularExpression.escapedPattern(for: s.cwd)
    return note.replacingOccurrences(of: ": \(cwd) ", with: ": ", options: .regularExpression)
      .replacingOccurrences(of: "\(cwd)/", with: "", options: .regularExpression)
      .replacingOccurrences(of: "\(cwd)(?=[\\s,.:;)]|$)", with: "the worktree", options: .regularExpression)
  }

  /// A record outlives the Done mark once a resume brought the worktree back, and the session is then an ordinary one.
  static func text(_ s: SessionSummary) -> String? {
    guard s.markedDone || s.needsWorktreeResume || s.worktreeSetAside != nil else { return nil }
    return s.doneWorktreeOutcome.map { "Worktree \($0)" }
  }
}

/// What stands in for the terminals of a session whose worktree is gone or waits for a resume.
struct GoneWorktreeView: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  static let resumeHelp = "Make the worktree again if it is gone, put its saved files back, and start claude"

  var body: some View {
    VStack(spacing: 8) {
      Text(Self.message(session))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .textSelection(.enabled)
        .frame(maxWidth: 480)
      if model.resuming.contains(session.id) {
        ProgressView("Resuming…").controlSize(.small)
      } else if session.needsWorktreeResume {
        ResumeWorktreeButton(session: session)
      }
    }
    .padding()
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  static func message(_ s: SessionSummary) -> String {
    if s.cleanup?.state == .removed { return "Cleanup removed this session's worktree, so it has no terminals." }
    if s.worktreeSetAside != nil, let outcome = s.doneWorktreeOutcome { return "Worktree \(outcome)" }
    // What holds a waiting removal, and a kept record's reason without a cause, don't say why there are no terminals.
    if let record = s.doneWorktree?.value, let reason = record.reason, record.state != .waiting,
      record.state != .kept || record.cause != nil
    {
      return reason
    }
    if s.resumeUnfinished == true {
      return "No resume has finished with this session's worktree yet. Claude and the shell start after one does."
    }
    guard s.needsWorktreeResume else { return "sbd is removing this session's worktree, because it was marked Done." }
    return
      "sbd removed this session's worktree when it was marked Done. The branch and the conversation are still here. Resume makes the worktree again and puts its saved files back."
  }
}

/// Resumes a session whose worktree is gone or waits for a resume.
struct ResumeWorktreeButton: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    Button("Resume") { model.resume(session.id) }
      .disabled(model.resuming.contains(session.id))
      .help(GoneWorktreeView.resumeHelp)
  }
}

/// The caption of the Done worktree toggle in Settings ▸ General.
enum DoneWorktreeSettingText {
  static func caption(_ status: DoneWorktreeStatus?, error: String? = nil) -> String {
    if let error { return error }
    if let problem = status?.problem { return "\(problem)." }
    var text =
      "The session, its branch, and its conversation stay. sbd saves the ignored files that no tool makes again, such as .env, and a resume puts them back in a new worktree. sbd keeps a worktree that holds other work, and the session says why."
    let repos = (status?.repos ?? [:]).sorted { $0.key < $1.key }
    guard !repos.isEmpty else {
      return text + " To set one repository, add it to doneWorktrees.repos in config.json."
    }
    let names = { (remove: Bool) in englishList(repos.filter { $0.value.remove == remove }.map(\.key)) }
    text += " config.json sets some repositories."
    if !names(true).isEmpty { text += " sbd removes the worktrees of \(names(true))." }
    if !names(false).isEmpty { text += " sbd keeps the worktrees of \(names(false))." }
    return text
  }
}
