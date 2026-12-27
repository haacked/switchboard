import AppKit
import SwiftUI
import SwitchboardCore

/// A field that sends the session's Claude a message, with images dropped on it or pasted into it.
struct MessageField: View {
  @EnvironmentObject var model: BoardModel
  let session: String
  /// From `BoardModel.inboxDraft(for:)`, so that the text survives a switch to another view.
  @ObservedObject var draft: Draft
  /// The ref of the Inbox item that the field answers, so sbd can hold the session while it works on the
  /// message.
  var ref: String?
  @FocusState private var focused: Bool
  /// The paste monitor's closure can't read `@FocusState`, so it reads the field's focus here.
  @State private var focus = Focus()
  @State private var dropTargeted = false
  @State private var pasteMonitor: Any?
  @StateObject private var completion = SlashCompletion()

  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      if !draft.images.isEmpty {
        ScrollView(.horizontal) {
          HStack(spacing: 6) {
            ForEach(draft.images) { chip($0) }
          }
        }
      }
      HStack {
        field
        Button("Send", action: send)
          .shortcut(.sendMessage)
          .disabled(model.sending.contains(session) || draft.isEmpty)
      }
      if let error = draft.error {
        InlineText(plain: error).font(.caption).foregroundStyle(.red)
      }
    }
    .overlay {
      // A closure, unlike a method reference, differs on each render. SwiftUI then calls `updateNSView`, which
      // limits the field editor's drag types again after a focus change.
      FileDropTarget(isTargeted: $dropTargeted) { urls, missing in draft.add(dropped: urls, missing: missing) }
    }
    // A refused paste or drop changes neither the text nor the chips, so VoiceOver would say nothing.
    .onChange(of: draft.error) {
      if let error = draft.error { AccessibilityNotification.Announcement(error).post() }
    }
    .onChange(of: draft.escapeHint) {
      if draft.escapeHint { AccessibilityNotification.Announcement("Press Escape again to clear").post() }
    }
    .onAppear { pasteMonitor = Self.monitorPaste(into: draft, when: focus) }
    // The session's next item can give this field another draft without a new appearance.
    .onChange(of: ObjectIdentifier(draft)) {
      stopMonitoringPaste()
      pasteMonitor = Self.monitorPaste(into: draft, when: focus)
    }
    .onDisappear { stopMonitoringPaste() }
  }

  private var field: some View {
    let slash = slash
    let prompt = Draft.answersOperator(ref: ref) ? "Answer background follow-through…" : "Message Claude…"
    return TextField(prompt, text: $draft.text, axis: .vertical)
      .textFieldStyle(.roundedBorder)
      .focused($focused)
      .onChange(of: focused) { focus.held = focused }
      // An input method that composes takes Esc to cancel the composition.
      .onKeyPress(phases: .down) { press in
        guard press.key == .escape else {
          draft.disarmEscape()
          return .ignored
        }
        if slashAction(press.key, press.modifiers, slash: self.slash) == .close {
          completion.dismiss(at: draft.text)
          return .handled
        }
        guard !TextInput.isComposing else { return .ignored }
        return draft.escape(at: Date()) ? .handled : .ignored
      }
      .onKeyPress(keys: [.upArrow, .downArrow, .tab], phases: [.down, .repeat]) { press in
        let slash = self.slash
        switch slashAction(press.key, press.modifiers, isRepeat: press.phase == .repeat, slash: slash) {
        case .move(let step): completion.move(step, in: slash.rows)
        case .accept: accept(slash.highlighted)
        case .discard: break
        default: return .ignored
        }
        return .handled
      }
      .onChange(of: draft.text) { completion.reset() }
      // TriageView can reuse this field for another session.
      .onChange(of: session) { completion.reset() }
      .onChange(of: SlashCompletion.query(draft.text) == nil ? nil : session, initial: true) { _, querying in
        if let querying { model.loadSlashCommands(querying) }
      }
      // Focus stays in the field, so VoiceOver does not read the highlighted row.
      .onChange(of: slash.open ? slash.highlighted : nil) { _, name in
        if let name { AccessibilityNotification.Announcement(name).post() }
      }
      .background(
        SlashCompletionAnchor(
          list: slash.open ? SlashCompletionList(rows: slash.rows, highlighted: slash.highlighted, accept: accept) : nil
        )
      )
      .overlay {
        if dropTargeted {
          RoundedRectangle(cornerRadius: 6).stroke(Color.accentColor, lineWidth: 2)
        }
      }
      // The hint sits inside the field, because a row below it would resize the Inbox detail pane above.
      .overlay(alignment: .trailing) {
        if draft.escapeHint {
          Text("Press Esc again to clear").font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 6).background(.background).padding(.trailing, 4).allowsHitTesting(false)
        }
      }
      .sendsOnReturn(submit)
  }

  /// The ranked rows for the text's query, whether the list shows them, and the highlighted row.
  private typealias Slash = (rows: [SlashCommand], open: Bool, highlighted: String?)

  /// The rows until sbd answers. Codex has no slash commands.
  private var builtIns: [SlashCommand] {
    model.sessions.first { $0.id == session }?.runningAgent == .codex ? [] : SlashCommand.builtIns
  }

  private var slash: Slash {
    let rows =
      SlashCompletion.query(draft.text).map {
        SlashCommands.rank(model.slashCommands[session] ?? builtIns, query: $0)
      } ?? []
    let open = completion.isOpen(text: draft.text, rows: rows, focused: focused, composing: TextInput.isComposing)
    return (rows, open, completion.highlight(in: rows))
  }

  private func slashAction(
    _ key: KeyEquivalent, _ modifiers: EventModifiers = [], isRepeat: Bool = false,
    slash: Slash
  ) -> SlashCompletion.Action? {
    completion.press(
      key, modifiers: modifiers, isRepeat: isRepeat, composing: TextInput.isComposing, open: slash.open,
      text: draft.text, highlighted: slash.highlighted)
  }

  private func accept(_ name: String?) {
    if let name { draft.text = SlashCompletion.accepted(name) }
  }

  /// Return and keypad Enter while the list is open accept the highlighted row, or send when the text already names
  /// it. `ReturnKey.action` and `onSubmit` decide which Returns reach this.
  private func submit(isRepeat: Bool) {
    let slash = slash
    switch slashAction(.return, isRepeat: isRepeat, slash: slash) {
    case .accept:
      accept(slash.highlighted)
    case .send:
      completion.dismiss(at: draft.text)
      send()
    case .discard:
      break
    default:
      send()
    }
  }

  private func chip(_ image: Draft.Image) -> some View {
    HStack(spacing: 4) {
      if let thumbnail = image.thumbnail {
        SwiftUI.Image(nsImage: thumbnail).resizable().scaledToFill().frame(width: 28, height: 28)
          .clipShape(RoundedRectangle(cornerRadius: 4))
      }
      Text(image.name).font(.caption).lineLimit(1).truncationMode(.middle).frame(maxWidth: 120)
      Button {
        draft.remove(image.id)
      } label: {
        SwiftUI.Image(systemName: "xmark.circle.fill")
      }
      .buttonStyle(.plain)
      .foregroundStyle(.secondary)
      .help("Remove \(image.name)")
    }
    .padding(4)
    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(Self.chipLabel(image.name))
    .accessibilityAddTraits(.isButton)
    .accessibilityAction { draft.remove(image.id) }
  }

  private func send() {
    draft.submit(session, ref: ref, to: model)
  }

  /// The chip's VoiceOver label. Activating the chip removes the image.
  static func chipLabel(_ name: String) -> String { "Image: \(name), remove" }

  private func stopMonitoringPaste() {
    pasteMonitor.map(NSEvent.removeMonitor)
    pasteMonitor = nil
  }

  /// Watches for Command+V while the field has focus. The menu's Paste item takes the key before the
  /// field sees it, and the field editor ignores image data. A local monitor sees the key first.
  private static func monitorPaste(into draft: Draft, when focus: Focus) -> Any? {
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak draft] event in
      guard let draft, focus.held,
        event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
        event.charactersIgnoringModifiers == "v",
        draft.paste(from: .general)
      else { return event }
      return nil
    }
  }

  final class Focus { var held = false }
}
