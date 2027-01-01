import SwiftUI
import SwitchboardCore

/// The icon rail at the window's leading edge, which picks the view. It never hides. Its tabs scroll when the window is
/// too short for them.
struct Rail: View {
  static let width: CGFloat = 60
  /// Names the scrolling part, so that the GUI checks can tell a clipped item from a shown one.
  static let tabsAnchor = "rail-list"

  @EnvironmentObject var model: BoardModel

  var body: some View {
    VStack(spacing: 2) {
      // The Loops count changes with the time alone, while sbd's `ls` answer stays the same.
      TimelineView(.everyMinute) { _ in tabs(now: nowMs()) }
      AccountMenu()
      YouButton()
      Button {
        model.openSettings(model.settingsTab)
      } label: {
        RailLabel(title: "Settings", symbol: "gearshape")
      }
      .help("Settings")
      .actionAnchor(.settings)
    }
    .buttonStyle(RailButtonStyle())
    .padding(.top, WindowShell.titleBarHeight)
    .padding(.bottom, Spacing.small)
    .frame(width: Self.width)
    .frame(maxHeight: .infinity)
    .dragsWindow()
  }

  private func tabs(now: Int64) -> some View {
    let shown = model.shownView
    let rows = model.tabs.map { (tab: $0, mark: model.railMark($0.view, now: now)) }
    return ScrollViewReader { proxy in
      GeometryReader { geometry in
        ScrollView(.vertical) {
          VStack(spacing: 2) {
            ForEach(rows, id: \.tab.id) { row in
              RailTab(tab: row.tab, isShown: row.tab.view == shown, mark: row.mark).id(row.tab.view)
            }
            AddExtensionButton()
          }
          // The scroll view covers the rail's own drag area, so its content has one that also fills the empty room.
          .frame(maxWidth: .infinity, minHeight: geometry.size.height, alignment: .top)
          .dragsWindow()
        }
        .scrollIndicators(.never)
        .onChange(of: shown, initial: true) { proxy.scrollTo(shown) }
      }
      .clickAnchor(Self.tabsAnchor)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel("Views")
  }
}

/// What a rail item says about its view.
enum RailMark: Equatable {
  case none
  /// Sessions that need the user.
  case needsYou(Int)
  case count(Int)
  /// A conversation that waits on the user, and why.
  case waits(String)
  case unread

  /// The badge's text. A count past 99 would not fit beside the icon.
  var text: String? {
    switch self {
    case .needsYou(let n), .count(let n): n > 99 ? "99+" : "\(n)"
    case .none, .waits, .unread: nil
    }
  }

  /// What VoiceOver reads after the item's title.
  var spoken: String {
    switch self {
    case .none: ""
    case .needsYou(let n): "\(n) item\(n == 1 ? "" : "s")"
    case .count(let n): "\(n)"
    case .waits(let reason): "\(AttentionState.needsYou.title): \(reason)"
    case .unread: "Unread replies"
    }
  }
}

extension BoardModel {
  func railMark(_ view: MainView, now: Int64) -> RailMark {
    if view == .chats {
      return switch ChatMark(chats: sidebarConversations + (operatorChatSession.map { [$0] } ?? [])) {
      case .needsMe(let reason): .waits(reason)
      case .unread: .unread
      case .none, .working, .idle: .none
      }
    }
    let count = viewCount(view, now: now)
    guard count > 0 else { return .none }
    return view == .inbox ? .needsYou(count) : .count(count)
  }
}

private struct RailTab: View {
  @EnvironmentObject var model: BoardModel
  let tab: TabDescriptor
  let isShown: Bool
  let mark: RailMark

  var body: some View {
    Button {
      model.open(tab.view)
    } label: {
      RailLabel(title: tab.title, symbol: tab.symbol, isShown: isShown)
        .overlay(alignment: .topTrailing) { badge.padding(.trailing, 6).offset(y: -1) }
    }
    .help(help)
    .accessibilityLabel(tab.title)
    .accessibilityValue(mark.spoken)
    .accessibilityAddTraits(isShown ? .isSelected : [])
    .clickAnchor("rail-tab-\(tab.title)")
    .background { if isShown { Color.clear.clickAnchor("rail-shown-\(tab.title)") } }
  }

  private var help: String {
    let show = tab.shortcut?.help("Show \(tab.phrase)") ?? "Show \(tab.phrase)"
    return mark.spoken.isEmpty ? show : "\(show). \(mark.spoken)"
  }

  @ViewBuilder private var badge: some View {
    switch mark {
    case .none: EmptyView()
    case .needsYou: count(text: Ink.onOrange, background: Hue.orange)
    case .count: count(text: Ink.secondary, background: Surface.chip)
    case .waits: RailWarningDot().padding(3)
    case .unread: UnreadDot(shown: true).padding(3)
    }
  }

  private func count(text: Color, background: Color) -> some View {
    Text(verbatim: mark.text ?? "").monospacedDigit().pill(text: text, background: background)
  }
}

/// The dot on a rail item whose view waits on the user.
struct RailWarningDot: View {
  var body: some View { Circle().fill(Hue.orange).frame(width: 8, height: 8) }
}

/// The icon over the title of a rail item.
struct RailLabel: View {
  let title: String
  let symbol: String
  var isShown = false
  /// The icon's color when it says something, such as a spent usage limit.
  var tint: Color?

  static let width: CGFloat = 52
  static let titleSize: CGFloat = 11
  /// The title shrinks this far before it is cut off. "Self-driving" needs it.
  static let minimumTitleScale: CGFloat = 0.75

  var body: some View {
    VStack(spacing: 3) {
      Image(systemName: symbol).font(.system(size: 17)).frame(height: 20)
        .foregroundStyle(tint ?? (isShown ? Ink.primary : Ink.secondary))
      Text(title).font(.system(size: Self.titleSize, weight: .medium)).lineLimit(1)
        .minimumScaleFactor(Self.minimumTitleScale)
        .foregroundStyle(isShown ? Ink.primary : Ink.secondary)
    }
    .frame(width: Self.width, height: 44)
    .background(RoundedRectangle(cornerRadius: 9).fill(isShown ? Surface.detail : .clear))
    .contentShape(RoundedRectangle(cornerRadius: 9))
  }
}

private struct RailButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label.modifier(RailPress(isPressed: configuration.isPressed))
  }
}

private struct RailPress: ViewModifier {
  let isPressed: Bool
  @State private var isHovered = false

  func body(content: Content) -> some View {
    content
      .background {
        RoundedRectangle(cornerRadius: 9).fill(Ink.primary.opacity(isPressed ? 0.12 : isHovered ? 0.06 : 0))
      }
      .onHover { isHovered = $0 }
  }
}
