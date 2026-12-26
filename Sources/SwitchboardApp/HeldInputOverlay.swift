import SwiftUI

/// Shows the part of a Claude pane's held text that claude's prompt does not hold yet, or what happened to the text.
/// It lies over the terminal, which keeps its size, and clicks pass through all of it but the close button.
struct HeldInputOverlay: View {
  static let lineLimit = 5
  static let noticeSeconds = 20

  @ObservedObject var store: HeldInputStore
  let id: String
  /// sbd's reason why claude's start waits, from the last list of sessions.
  var waitReason: String? = nil
  let dismiss: () -> Void

  var body: some View {
    if let notice = store.notices[id] {
      HeldCard {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          Text(notice).fixedSize(horizontal: false, vertical: true).allowsHitTesting(false)
          CardIconButton(systemImage: "xmark", label: "Dismiss", help: "Dismiss", action: dismiss)
        }
      }
      .task(id: notice) {
        AccessibilityNotification.Announcement(notice).post()
        if (try? await Task.sleep(for: .seconds(Self.noticeSeconds))) != nil { store.notices[id] = nil }
      }
    } else if let held = store.inputs[id], Self.shows(held) {
      let status = Self.status(held, waitReason: waitReason)
      let unsent = Self.lastLines(held.unsent)
      HeldCard {
        VStack(alignment: .leading, spacing: 4) {
          Text(status).secondaryCaption().fixedSize(horizontal: false, vertical: true)
          if !unsent.isEmpty {
            HeldLines(text: unsent)
          }
        }
      }
      .allowsHitTesting(false)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(status)
      .accessibilityValue(unsent)
      .onChange(of: held.isQueued, initial: true) { AccessibilityNotification.Announcement(status).post() }
    }
  }

  /// Whether the hold still has text to show or to type. The terminal shows what the prompt already holds.
  static func shows(_ held: HeldInput) -> Bool { !held.isQuiet && !held.isSettled }

  static func status(_ held: HeldInput, waitReason: String? = nil) -> String {
    if held.isCancelling { return "Discarding this text…" }
    guard held.isQueued else { return "Waiting for claude's prompt. Return won't send this text. Esc discards it." }
    let reason = waitReason.map { " (\($0))" } ?? ""
    return "claude hasn't started yet\(reason). sbd types this text into its prompt once it starts. "
      + "Return won't send it. Esc discards it."
  }

  /// The end of the text, where the user types. A long paste would make each redraw slow.
  static func lastLines(_ text: String) -> String {
    text.suffix(2_000).split(separator: "\n", omittingEmptySubsequences: false).suffix(lineLimit).joined(
      separator: "\n")
  }
}

/// Shows text that sbd could not type into claude's prompt, until the user dismisses it. Clicks pass through all of it
/// but the buttons.
struct KeptTextCard: View {
  @ObservedObject var store: HeldInputStore
  let id: String
  let dismiss: () -> Void

  var body: some View {
    if let kept = store.kept[id] {
      HeldCard {
        VStack(alignment: .leading, spacing: 8) {
          Group {
            Text(kept.reason).fixedSize(horizontal: false, vertical: true)
            HeldLines(text: HeldInputOverlay.lastLines(kept.text))
          }
          .allowsHitTesting(false)
          HStack {
            DraftCopyButton.typed(kept.text)
            Button("Dismiss", action: dismiss).help("Discard this text")
          }
          .controlSize(.small)
        }
      }
      .onChange(of: kept.failures, initial: true) { AccessibilityNotification.Announcement(kept.reason).post() }
    }
  }
}

private struct HeldLines: View {
  let text: String

  var body: some View {
    Text(text).font(.body.monospaced()).lineLimit(HeldInputOverlay.lineLimit).truncationMode(.head)
  }
}

private struct HeldCard<Content: View>: View {
  @ViewBuilder let content: Content

  var body: some View {
    content
      .padding(10)
      .background {
        RoundedRectangle(cornerRadius: 10).fill(.regularMaterial).shadow(radius: 4).allowsHitTesting(false)
      }
      .padding(16)
  }
}
