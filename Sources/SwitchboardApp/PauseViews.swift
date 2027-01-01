import SwiftUI
import SwitchboardCore

extension SessionSummary {
  /// True when Pause can act on the session. It leaves out a session whose folder worktree cleanup removed,
  /// because sbd can't start claude without the folder, and a permanent session, because sbd refuses to pause it.
  var canPause: Bool { pause == nil && hasTerminals && !kind.isPermanent }

  /// True when a pause until a Slack reply can act on the session. sbd doesn't look for the reply of a session that
  /// is marked done, so the session would never move to Needs you.
  var canPauseUntilReply: Bool { canPause && !markedDone }

  /// False for a permanent session, because sbd refuses to mark it done.
  var canMarkDone: Bool { !kind.isPermanent }
}

/// Which of a group lane's Pause All and Resume All buttons show. They follow sbd's group fan-out, which
/// `GroupPauseMember` defines.
enum GroupPause {
  /// `pause` is true when a group pause would pause a member.
  /// `resume` is true when a group resume would resume one.
  static func actions(_ members: [SessionSummary]) -> (pause: Bool, resume: Bool) {
    let work = members.workMembers
    return (work.contains { $0.groupPauseSkip == nil }, work.contains { $0.groupResumeSkip == nil })
  }
}

/// The Pause menu: Until Resumed, then the time presets and Pick a Time…, then Until a Slack
/// Reply…. A preset pauses the session until that time, and sbd then resumes it. An answer in Slack only moves the
/// session to Needs you.
struct PauseMenuItems: View {
  @EnvironmentObject var model: BoardModel
  let id: String
  /// The menu's icon. The session header draws the icon in place of the title.
  var systemImage: String?

  var body: some View {
    Menu {
      Button("Until Resumed") { model.pause(id) }.help(PauseBanner.pauseHelp)
      Divider()
      TimePresetItems(pick: { model.pickingPauseTime = id }, choose: { model.pause(id, until: $0) })
      if model.summary(id)?.canPauseUntilReply == true {
        Divider()
        Button("Until a Slack Reply…") { model.openPauseUntilReply(id) }
          .help("Pause the session and move it to Needs you when someone answers in a Slack thread")
      }
    } label: {
      if let systemImage { Label("Pause", systemImage: systemImage) } else { Text("Pause") }
    }
    .disabled(model.pausing.contains(id))
  }
}

/// A clock and the time that sbd resumes a session whose pause has a date condition, with the full time in its help. Only
/// the clock shows in a row that has no room for the time.
struct PauseEndMark: View {
  let until: Int64

  var body: some View {
    let full = "Paused until \(Wait.formatTime(until))"
    ViewThatFits(in: .horizontal) {
      Label(TimePresets.shortTime(until: until, now: nowMs(), zone: .current), systemImage: "clock")
        .labelStyle(.titleAndIcon).fixedSize()
      Image(systemName: "clock")
    }
    .captionFont(.small)
    .lineLimit(1)
    .foregroundStyle(.secondary)
    .help(full)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(full)
  }
}

/// "Paused" in a capsule, with who paused the session and why as its help.
struct PausedBadge: View {
  let pause: Pause
  let due: PauseDue?

  var body: some View {
    let line = pause.line(due: due)
    Text("Paused")
      .capsuleBadge()
      .help(line)
      .accessibilityLabel(line)
  }
}

/// A paused session's line: who paused it and why, the messages it holds, why it woke, and Resume. A due pause shows
/// its due line and the buttons of `PauseDueActions` in place of Resume.
struct PauseBanner: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    if session.pause != nil {
      HStack(spacing: 8) {
        Image(systemName: "pause.circle").foregroundStyle(.secondary).accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 2) {
          PauseSummary(session: session, due: session.pauseDue, lineLimit: 2)
          if let wake = Self.wakeLine(session) {
            Text(wake).secondaryCaption()
          }
          if let note = session.pauseStopNote {
            Text("\(session.runningAgent.displayName) \(note)").secondaryCaption()
          }
        }
        Spacer()
        if session.pauseStopNote != nil {
          Button("Stop Now") { model.stop(session.id) }
            .accessibilityLabel("Stop Now, \(session.name)")
            .help(PauseBanner.stopNowHelp)
        }
        if let due = session.pauseDue {
          PauseDueActions(session: session, due: due)
        } else {
          Button("Resume") { model.resume(session.id) }
            .accessibilityLabel("Resume \(session.name)")
            .help(PauseBanner.resumeHelp(session))
        }
      }
      .padding(.horizontal, 12)
      .padding(.vertical, 6)
      .background(Color.secondary.opacity(0.08))
    }
  }

  /// Why the paused session shows its own state again, and which of the item's actions sbd refuses until the resume.
  /// It is nil for a session that hasn't woken.
  static func wakeLine(_ session: SessionSummary) -> String? {
    guard let woke = session.pauseWake else { return nil }
    let asksReview = session.triage?.options.contains { $0.action == .requestReview } == true
    let refused =
      if session.state == .readyToMerge {
        ". Merge and Enqueue wait for the resume"
      } else if asksReview {
        ". Request review waits for the resume"
      } else {
        ""
      }
    return "Woke: \(woke)\(refused)"
  }

  static func resumeHelp(_ session: SessionSummary) -> String {
    if session.needsWorktreeResume { return GoneWorktreeView.resumeHelp }
    return session.pauseStopNote == nil
      ? "Start claude again. It gets the resume message first, then each message that waited while it was paused."
      : "End the pause. claude keeps running, and each message that waited goes to it after its turn."
  }
  static let pauseHelp =
    "Stop claude after its current tool call and hold every message until you resume it. Nothing starts it again until then."
  static let stopNowHelp =
    "Stop claude now, without waiting for its current tool call to finish. The session stays paused."
}

/// A paused session's due line, the link to the answer in Slack when the pause is due for one, and the count of
/// held messages. It adds no container, so the enclosing stack lays its rows out.
struct PauseSummary: View {
  let session: SessionSummary
  let due: PauseDue?
  var lineLimit: Int?

  var body: some View {
    if let pause = session.pause {
      Text(pause.line(due: due)).lineLimit(lineLimit).textSelection(.enabled)
      if due == .answer, let url = pause.answer.flatMap({ URL(string: $0.link) }) {
        Link("View the reply in Slack", destination: url).linkText()
      }
      if let held = session.heldMessages, held > 0 {
        Text(held == 1 ? "1 message waits for the resume" : "\(held) messages wait for the resume")
          .secondaryCaption()
      }
    }
  }
}

/// The buttons of a paused session that needs you, in the Inbox and the pause banner. A reminder offers Resume,
/// Remind Me Again, and Clear Reminder. An answer from Slack offers Resume and Keep Waiting. Only Resume ends the
/// pause.
struct PauseDueActions: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let due: PauseDue

  enum Action: Hashable {
    case resume, remindAgain, clearReminder, keepWaiting
  }

  static func actions(_ due: PauseDue) -> [Action] {
    switch due {
    case .reminder: [.resume, .remindAgain, .clearReminder]
    case .answer: [.resume, .keepWaiting]
    }
  }

  static func label(_ action: Action, session name: String) -> String {
    switch action {
    case .resume: "Resume \(name)"
    case .remindAgain: "Remind me again about \(name)"
    case .clearReminder: "Clear the reminder for \(name)"
    case .keepWaiting: "Keep \(name) waiting for an answer in Slack"
    }
  }

  var body: some View {
    if let pause = session.pause {
      HStack(spacing: 8) {
        ForEach(Self.actions(due), id: \.self) { action in
          button(action, pause).accessibilityLabel(Self.label(action, session: session.name))
        }
      }
    }
  }

  @ViewBuilder private func button(_ action: Action, _ pause: Pause) -> some View {
    switch action {
    case .resume:
      Button("Resume") { model.resume(session.id) }.help(PauseBanner.resumeHelp(session))
    case .remindAgain:
      Menu("Remind Me Again") {
        // A reminder that the user gave as a time has no interval to repeat.
        if let after = pause.remindAfter {
          Button("In \(Pause.interval(after))") { model.remindAgain(session.id, after: after) }
          Divider()
        }
        TimePresetItems(
          pick: { model.pickingReminderTime = session.id }, choose: { model.remindAgain(session.id, at: $0) })
      }
      .fixedSize()
      .help("Keep the session paused and remind you again later")
    case .clearReminder:
      Button("Clear Reminder") { model.clearReminder(session.id) }
        .help("Stop reminding you. The session stays paused, and sbd keeps watching its condition.")
    case .keepWaiting:
      Button("Keep Waiting") { model.keepWaiting(session.id) }
        .help("Keep the session paused. sbd judges each later reply in the Slack thread.")
    }
  }
}

/// The Resume button on the Board card or the Sessions list row of a paused session, and on the Board card of one whose
/// worktree waits for a resume.
struct ResumeButton: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    CardIconButton(systemImage: "play.circle", label: "Resume \(session.name)", help: PauseBanner.resumeHelp(session)) {
      model.resume(session.id)
    }
  }
}

/// A group lane's Pause All and Resume All, each shown when sbd's group pause or resume would act on a member.
struct GroupPauseButtons: View {
  @EnvironmentObject var model: BoardModel
  let group: GroupSummary

  var body: some View {
    // sbd pauses and resumes every member, including those the org filter hides.
    let actions = GroupPause.actions(model.allSessions.filter { $0.group == group.id })
    if actions.pause || actions.resume {
      HStack {
        if actions.pause {
          Button("Pause All") { model.pauseGroup(group.id) }
            .buttonStyle(.link).captionFont()
            .help(
              "Pause each session in this project that has started and is not done. A session that is already paused keeps its pause."
            )
            .accessibilityLabel("Pause all sessions in \(group.name)")
        }
        if actions.resume {
          Button("Resume All") { model.resumeGroup(group.id) }
            .buttonStyle(.link).captionFont()
            .help("Resume every paused session in this project. Each one gets the message from its own pause.")
            .accessibilityLabel("Resume all sessions in \(group.name)")
        }
      }
    }
  }
}
