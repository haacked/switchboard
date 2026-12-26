import SwiftUI
import SwitchboardCore

/// The state of the Until a Slack Reply… sheet of the Pause menu.
struct PauseUntilReplyState: Equatable {
  enum Phase: Equatable {
    case editing
    /// sbd reads the thread before it pauses the session, which can take minutes.
    case checking
    case refused(String)
  }

  let session: String
  /// The link that the field starts with. The typed text stays in the view, because a @Published copy would redraw
  /// every view that observes the model on each keystroke.
  var prefill = ""
  var phase = Phase.editing

  var refusal: String? {
    if case .refused(let why) = phase { return why }
    return nil
  }
}

extension BoardModel {
  /// Opens the sheet, with the link filled in when the session has exactly one Slack thread among its links.
  func openPauseUntilReply(_ id: String) {
    pausingUntilReply = nil
    let links = allSessions.first { $0.id == id }?.links ?? []
    let threads = SlackWatch.uniqueThreads(links)
    pausingUntilReply = PauseUntilReplyState(session: id, prefill: threads.count == 1 ? threads[0].link.url : "")
  }

  /// Pauses the sheet's session until an answer in the linked thread. The sheet closes once sbd accepts, and shows a
  /// refusal otherwise. The Inbox then moves its focus from the paused item to the next one. Closing the sheet first
  /// cancels the request, and its answer then changes no later sheet.
  func submitPauseUntilReply(_ text: String) {
    guard let state = pausingUntilReply, state.phase != .checking, !text.isBlank else { return }
    let link: String
    do {
      link = try SlackThreadRef.requireLink(text)
    } catch {
      pausingUntilReply?.phase = .refused("\(error)")
      return
    }
    let cancel = CallCancel()
    pauseUntilReplyCancel = cancel
    pausingUntilReply?.phase = .checking
    let send = sendCancellable
    let args = addingPlace("pause", ["session": .string(state.session), "until": .string(link)], nil)
    slowWork.async {
      let result = Result { try send("pause", args, cancel) }
      Task { @MainActor in
        if self.pauseUntilReplyCancel === cancel {
          self.pauseUntilReplyCancel = nil
          switch result {
          case .success:
            self.pausingUntilReply = nil
            self.clearError(from: UserAction("pause", args))
            self.stepInboxPast(state.session)
          case .failure(let error):
            self.recordError("pause", error, session: state.session)
            self.pausingUntilReply?.phase = .refused("\(error)")
          }
        }
        self.refresh(followups: true)
      }
    }
  }
}

/// The sheet of Until a Slack Reply…, which pauses the session until someone answers in the linked thread.
struct PauseUntilReplySheet: View {
  @EnvironmentObject var model: BoardModel
  let state: PauseUntilReplyState
  @State private var text: String
  @FocusState private var linkFocused: Bool

  init(state: PauseUntilReplyState) {
    self.state = state
    _text = State(initialValue: state.prefill)
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("Pause \(model.sessionNames.name(state.session)) until a Slack reply").font(.headline)
      TextField("Slack message link", text: $text)
        .textFieldStyle(.roundedBorder)
        .focused($linkFocused)
        .disabled(state.phase == .checking)
        .onChange(of: text) { if state.refusal != nil { model.pausingUntilReply?.phase = .editing } }
      Text(
        "The session moves to Needs you when someone answers in the thread. Only replies after the pause count."
      )
      .font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      if state.phase == .checking { SlackCheckProgress() }
      RefusalLabel(refusal: state.refusal)
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { model.pausingUntilReply = nil }.keyboardShortcut(.cancelAction)
        Button("Pause") { model.submitPauseUntilReply(text) }
          .keyboardShortcut(.defaultAction)
          .disabled(state.phase == .checking || text.isBlank)
      }
    }
    .padding(20)
    .frame(width: 420)
    .announcesRefusal(state.refusal)
    // The field loses focus when the check disables it.
    .onChange(of: state.refusal) { if state.refusal != nil { linkFocused = true } }
  }
}

/// Says that sbd reads a Slack thread before it pauses the session. VoiceOver reads it when it appears.
struct SlackCheckProgress: View {
  private static let text = "Checking the thread in Slack… This can take a couple of minutes."

  var body: some View {
    HStack(spacing: 6) {
      ProgressView().controlSize(.small)
      Text(Self.text)
        .font(.caption).foregroundStyle(.secondary)
    }
    .accessibilityElement(children: .combine)
    .onAppear { AccessibilityNotification.Announcement(Self.text).post() }
  }
}
