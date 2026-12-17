import SwiftUI
import SwitchboardCore

/// The Operator chat's controls in its header: New Task, and ? for the help message.
struct OperatorHeaderControls: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    // While the help shows by itself, the toggle shows on and can't turn it off.
    let automatic = model.operatorHelpShowsByItself(session)
    let shown = model.operatorHelpShown(session)
    NewOperatorTaskButton(newTask: OperatorNewTask(session))
    Toggle(isOn: Binding(get: { shown }, set: { model.showingOperatorHelp = $0 })) {
      Label("Help", systemImage: "questionmark.circle")
    }
    .toggleStyle(.button)
    .labelStyle(.iconOnly)
    .disabled(automatic)
    .help("Show what you can ask the Operator")
    .accessibilityLabel(shown ? "Hide the Operator's help" : "Show the Operator's help")
    .clickAnchor("operator-help-button")
  }
}

/// New Task, which clears the Operator's context. sbd's blocker disables it and shows as its help.
struct NewOperatorTaskButton: View {
  @EnvironmentObject var model: BoardModel
  let newTask: OperatorNewTask
  var anchor = "operator-new-task"

  var body: some View {
    Button("New Task", systemImage: "square.and.pencil") { model.startNewOperatorTask() }
      .disabled(newTask.disabled)
      .help(newTask.help)
      .fixedSize()
      .clickAnchor(anchor)
  }
}

/// The rows under the Operator chat's header: the earlier tasks, the help message while the current task has no
/// messages, and the offer of a new task once a task ends.
struct OperatorChatStrip: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary

  var body: some View {
    let tasks = OperatorTaskHistory.shown(model.operatorTasks)
    VStack(alignment: .leading, spacing: 8) {
      if !tasks.isEmpty { OperatorTaskHistoryView(tasks: tasks) }
      if model.operatorHelpShown(session) { OperatorHelpView(promptShows: OperatorHelp.promptShows(session)) }
      if let offer = OperatorOffer(session) {
        OperatorOfferRow(offer: offer, newTask: OperatorNewTask(session))
      }
    }
    .padding(.horizontal, 10)
    .padding(.bottom, 8)
    // A clear gives the chat a new Claude session id, which empties the log and adds a task.
    .task(
      id: "\(session.claudeSessionId)/\(session.lastReply?.count ?? 0)/\(session.state)/\(session.endHint?.key ?? "")"
    ) {
      model.loadChatLog(session.id)
      model.loadOperatorTasks()
    }
  }
}

/// The earlier tasks, oldest first, each with its time, its summary, and links to the sessions that it started.
struct OperatorTaskHistoryView: View {
  @EnvironmentObject var model: BoardModel
  let tasks: [OperatorTask]

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Earlier Tasks").font(.caption.bold()).foregroundStyle(.secondary)
      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: 3) {
            ForEach(tasks, id: \.t) { row($0).id($0.t) }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 72)
        .onChange(of: tasks.last?.t, initial: true) {
          if let last = tasks.last?.t { proxy.scrollTo(last, anchor: .bottom) }
        }
      }
    }
    .clickAnchor("operator-task-history")
  }

  private func row(_ task: OperatorTask) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(ago(task.t)).monospacedDigit().foregroundStyle(.secondary).fixedSize()
      Text(task.summary).lineLimit(1).truncationMode(.tail)
      ForEach(task.sessions, id: \.id) { started in
        if started.state == nil {
          Text(started.name).foregroundStyle(.tertiary).help("Switchboard no longer has this session")
        } else {
          Button(started.name) { model.openTaskSession(started.id) }
            .buttonStyle(.link)
            .help("Show \(started.name)")
        }
      }
    }
    .font(.caption)
  }
}

/// The help message: what the Operator does, and an example of each kind of request. A click on an example puts its
/// text in the Claude pane without sending it.
struct OperatorHelpView: View {
  @EnvironmentObject var model: BoardModel
  /// Whether the Claude pane shows its prompt. The examples are disabled while it doesn't.
  let promptShows: Bool
  private let columns = [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)]

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(Manager.operatorChatName).font(.headline)
      // A fixed vertical size would make the window's minimum height that of the text wrapped at no width.
      Text(OperatorHelp.purpose).lineLimit(3)
      LazyVGrid(columns: columns, alignment: .leading, spacing: 4) {
        ForEach(Array(OperatorHelp.examples.enumerated()), id: \.element.text) { index, example in
          Button(example.text) { model.insertOperatorExample(example.text) }
            .buttonStyle(.link)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .help(
              promptShows
                ? "Put this request in the Operator's prompt to edit before you send it"
                : "Answer what the Operator waits on before you put a request in its prompt"
            )
            .disabled(!promptShows)
            .clickAnchor("operator-example-\(index)")
        }
      }
      .font(.callout)
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    .clickAnchor("operator-help")
  }
}

/// The offer row once a task ends: the end hint's text, New Task, and Keep as Conversation.
struct OperatorOfferRow: View {
  @EnvironmentObject var model: BoardModel
  let offer: OperatorOffer
  let newTask: OperatorNewTask
  var body: some View {
    HStack(spacing: 8) {
      Image(systemName: "lightbulb").accessibilityHidden(true)
      Text(offer.text).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
      NewOperatorTaskButton(newTask: newTask, anchor: "operator-offer-new-task").labelStyle(.titleOnly)
      if model.operatorTaskToKeep != nil {
        Button("Keep as Conversation") { model.keepOperatorTaskAsConversation() }
          .fixedSize()
          .help("Start a Manager conversation that carries this task's summary and its sessions")
      }
    }
    .secondaryCaption()
    .clickAnchor("operator-offer")
  }
}
