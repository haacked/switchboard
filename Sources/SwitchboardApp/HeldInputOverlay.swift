import SwiftUI

/// Shows the part of a Claude pane's held text that claude's prompt does not hold yet, or what happened to the text.
/// It lies over the terminal, which keeps its size, and clicks pass through all of it but the close button.
struct HeldInputOverlay: View {
  static let lineLimit = 5
  static let noticeSeconds = 20

  @ObservedObject var store: HeldInputStore
  let id: String

  private func dismiss() { store.notices[id] = nil }

  var body: some View {
    if let notice = store.notices[id] {
      card {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
          Text(notice).fixedSize(horizontal: false, vertical: true).allowsHitTesting(false)
          CardIconButton(systemImage: "xmark", label: "Dismiss", help: "Dismiss", action: dismiss)
        }
      }
      .task(id: notice) {
        AccessibilityNotification.Announcement(notice).post()
        if (try? await Task.sleep(for: .seconds(Self.noticeSeconds))) != nil { dismiss() }
      }
    } else if let held = store.inputs[id], Self.shows(held) {
      let status = Self.status(held)
      let unsent = Self.lastLines(held.unsent)
      card {
        VStack(alignment: .leading, spacing: 4) {
          Text(status).secondaryCaption()
          if !unsent.isEmpty {
            Text(unsent).font(.body.monospaced()).lineLimit(Self.lineLimit).truncationMode(.head)
          }
        }
      }
      .allowsHitTesting(false)
      .accessibilityElement(children: .ignore)
      .accessibilityLabel(status)
      .accessibilityValue(unsent)
      .onAppear { AccessibilityNotification.Announcement(status).post() }
    }
  }

  private func card(@ViewBuilder _ content: () -> some View) -> some View {
    content()
      .padding(10)
      .background {
        RoundedRectangle(cornerRadius: 10).fill(.regularMaterial).shadow(radius: 4).allowsHitTesting(false)
      }
      .padding(16)
  }

  /// Whether the hold still has text to show or to type. The terminal shows what the prompt already holds.
  static func shows(_ held: HeldInput) -> Bool { !held.isQuiet && !held.isSettled }

  static func status(_ held: HeldInput) -> String {
    held.isCancelling
      ? "Discarding this text…" : "Waiting for claude's prompt. Return won't send this text. Esc discards it."
  }

  /// The end of the text, where the user types. A long paste would make each redraw slow.
  static func lastLines(_ text: String) -> String {
    text.suffix(2_000).split(separator: "\n", omittingEmptySubsequences: false).suffix(lineLimit).joined(
      separator: "\n")
  }
}
