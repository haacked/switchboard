import SwiftUI
import SwitchboardCore

/// The sizes of the window's layout: the rail, the title bar's row, and the sheet that holds the detail.
enum WindowShell {
  /// The row that holds the window's buttons and Back, Forward, and Recent Places.
  static let titleBarHeight: CGFloat = 44
  /// Where a control can start beside the close, minimize, and zoom buttons, from the window's leading edge.
  static let windowButtonsEnd: CGFloat = 80
  static let listMinWidth: CGFloat = 240
  /// The list's width until the user drags its edge.
  static func listIdealWidth(isWideWindow: Bool) -> CGFloat { isWideWindow ? 300 : 264 }
  /// The least width beside the list. It holds Claude's terminal and the shell side by side.
  static let detailMinWidth = SessionView.claudeMinWidth + SessionView.shellMinWidth + 1 + sheetMargin
  static let sheetMargin: CGFloat = 8
  /// The target of an icon button. A taller one would make the session's header taller.
  static let iconTarget = CGSize(width: 24, height: 20)
}

extension EnvironmentValues {
  /// False in a list that the window keeps mounted while another view shows.
  @Entry var isShownInWindow = true
}

extension View {
  /// Keeps the view mounted while `isShown` is false, so that it keeps its scroll position. It then draws nothing, and no
  /// click, key, or VoiceOver cursor reaches it.
  func shown(_ isShown: Bool) -> some View {
    opacity(isShown ? 1 : 0)
      .allowsHitTesting(isShown)
      .disabled(!isShown)
      .accessibilityHidden(!isShown)
      .environment(\.isShownInWindow, isShown)
  }

  /// The raised sheet that holds the detail, on the window's shell color.
  func detailSheet() -> some View {
    frame(maxWidth: .infinity, maxHeight: .infinity)
      .background(Surface.detail)
      .clipShape(RoundedRectangle(cornerRadius: 10))
      .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Surface.line).allowsHitTesting(false) }
  }

  /// The look of an icon button in the title bar's row or in a header.
  func headerButtons() -> some View {
    labelStyle(HeaderIconStyle()).buttonStyle(.borderless).controlSize(.large)
  }
}

/// The icon in the middle of the button's target. A click beside a target that is only as large as the icon would drag
/// the window.
private struct HeaderIconStyle: LabelStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.icon
      .frame(width: WindowShell.iconTarget.width, height: WindowShell.iconTarget.height)
      .contentShape(Rectangle())
  }
}

/// Back, Forward, and Recent Places, in the title bar beside the window's buttons. The rail is narrower than those
/// buttons, so the row starts after them.
private struct NavigationButtons: View {
  var body: some View {
    HStack(spacing: 1) {
      NavButton(direction: .back)
      NavButton(direction: .forward)
      RecentPlacesButton()
    }
    .headerButtons()
  }
}

/// The view's title with the filter and New Session.
private struct ViewTitle: View {
  @EnvironmentObject var model: BoardModel
  let view: MainView

  var body: some View {
    HStack(spacing: 1) {
      Text(verbatim: model.tab(view).title).font(TypeScale.name.font).lineLimit(1)
        .accessibilityAddTraits(.isHeader)
      Spacer(minLength: 4)
      SessionFilterMenu()
      NewSessionButton()
    }
    .headerButtons()
  }
}

/// The signs under a view that the filter hides sessions, and that sbd deletes some.
private struct ShellStatus: View {
  var body: some View {
    VStack(spacing: 0) {
      FilterBar()
      RemovalStatusView()
    }
  }
}

/// The one column that shows the Inbox's items, the sessions, or the chats. The three lists stay mounted, so that each
/// keeps its scroll position.
struct ListColumn: View {
  @EnvironmentObject var model: BoardModel
  /// The view of the list that shows, or nil while the window shows a view without the column.
  let shown: MainView?
  @State private var heights = Heights()

  /// The heights of the title and of the lists while the column shows. A class, so that a resize doesn't draw the
  /// column again.
  private final class Heights {
    var title: CGFloat?
    var lists: CGFloat?
  }

  static func holds(_ view: MainView) -> Bool { view == .inbox || SessionList(view) != nil }

  var body: some View {
    VStack(spacing: 0) {
      // A hidden column holds no buttons, so that no action is in the window twice. Its lists keep their frame, because
      // a list loses its scroll position when it moves under the title bar or grows to fit more rows.
      if let shown {
        title(shown).readsHeight { heights.title = $0 }
      } else {
        Color.clear.frame(height: heights.title)
      }
      ZStack {
        InboxList().shown(shown == .inbox)
        SessionsList().shown(shown == .sessions)
        ChatsList().shown(shown == .chats)
      }
      .clickAnchor("shown-list")
      .readsHeight { if shown != nil { heights.lists = $0 } }
      .frame(height: shown == nil ? heights.lists : nil)
      if shown != nil { ShellStatus() } else { Spacer(minLength: 0) }
    }
    .appSurface(Surface.shell)
  }

  private func title(_ shown: MainView) -> some View {
    VStack(spacing: 0) {
      HStack {
        Spacer()
        NavigationButtons()
      }
      .padding(.leading, WindowShell.windowButtonsEnd - Rail.width)
      .padding(.trailing, Spacing.medium)
      .frame(height: WindowShell.titleBarHeight)
      .dragsWindow()
      ViewTitle(view: shown)
        .padding(.horizontal, Spacing.medium)
        .padding(.bottom, Spacing.small)
        .dragsWindow()
        .clickAnchor("list-title")
    }
  }
}

extension View {
  fileprivate func readsHeight(_ read: @escaping (CGFloat) -> Void) -> some View {
    onGeometryChange(for: CGFloat.self) {
      $0.size.height
    } action: {
      read($0)
    }
  }
}

/// A view that uses the whole width beside the rail, such as the Board.
struct WideView<Content: View>: View {
  let view: MainView
  @ViewBuilder let content: Content

  var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: Spacing.large) {
        NavigationButtons()
        ViewTitle(view: view)
      }
      .padding(.leading, WindowShell.windowButtonsEnd - Rail.width + Spacing.small)
      .padding(.trailing, Spacing.large)
      .frame(height: WindowShell.titleBarHeight)
      .dragsWindow()
      .foregroundStyle(Ink.primary, Ink.secondary, Ink.tertiary)
      content.detailSheet().padding([.trailing, .bottom], WindowShell.sheetMargin)
      ShellStatus()
    }
    .background(Surface.shell)
  }
}
