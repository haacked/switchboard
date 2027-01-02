import SwiftUI
import SwitchboardCore

/// The box of an option: a rounded rectangle like a callout's, in neutral
/// colors so that it never reads as a warning or a note. A prominent box is
/// filled with `Surface.accent`. A ticked box has an accent border.
struct OptionCardChrome<Content: View>: View {
  var prominent = false
  var ticked = false
  var pressed = false
  /// A box that holds its own controls, such as a text field, doesn't highlight on hover.
  var interactive = true
  @ViewBuilder let content: Content
  @Environment(\.isEnabled) private var isEnabled
  @State private var hovering = false

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 8)
    content
      .padding(10)
      .frame(maxWidth: .infinity, alignment: .leading)
      .foregroundStyle(
        prominent ? Ink.onAccent : Ink.primary, prominent ? Ink.onAccent : Ink.secondary,
        prominent ? Ink.onAccent : Ink.tertiary
      )
      // The opaque base keeps the box neutral inside a tinted card, such as a held question's.
      .background(shape.fill(fill).background(shape.fill(.background)))
      .overlay(shape.strokeBorder(border, lineWidth: ticked ? 1.5 : 1))
      .contentShape(shape)
      // A custom button style doesn't dim a disabled button by itself.
      .opacity(isEnabled ? 1 : 0.5)
      .onHover { hovering = interactive && $0 }
  }

  private var fill: Color {
    let lit = isEnabled && (pressed || hovering)
    if prominent { return Surface.accent.opacity(OptionCardFill.prominentOpacity(pressed: pressed, lit: lit)) }
    return Color.primary.opacity(pressed ? 0.12 : lit ? 0.08 : 0.04)
  }

  private var border: Color {
    if prominent { return .clear }
    if ticked { return Surface.accent }
    return Color.primary.opacity(isEnabled && hovering ? 0.3 : 0.18)
  }
}

enum OptionCardFill {
  /// The opacity of a prominent box's fill. At 0.8, the label's contrast can be under 4.5 in light mode, because the
  /// blend depends on the display's color space.
  static func prominentOpacity(pressed: Bool, lit: Bool) -> Double { pressed ? 0.88 : lit ? 0.94 : 1 }
}

/// A button drawn as an option's box. The whole box takes the click.
struct OptionCardStyle: ButtonStyle {
  var prominent = false
  var ticked = false

  func makeBody(configuration: Configuration) -> some View {
    OptionCardChrome(prominent: prominent, ticked: ticked, pressed: configuration.isPressed) {
      configuration.label
    }
  }
}

/// What an option's box shows: a checkbox or radio for a pick, the title,
/// the description and a note under it, and a chevron for an option that
/// acts on a click.
struct OptionCardLabel: View {
  enum Mark {
    /// The click acts at once.
    case go
    case radio(Bool)
    case checkbox(Bool)
    /// The key that picks a decision's option. A multi-select option has a checkbox too.
    case number(Int, on: Bool, checkbox: Bool)
    case none

    /// A decision's options use the card's type scale.
    var isNumber: Bool { if case .number = self { true } else { false } }

    /// Whether the mark shows its row as selected. The row's border and its selected trait read this.
    var isOn: Bool {
      switch self {
      case .radio(let on), .checkbox(let on), .number(_, let on, _): on
      case .go, .none: false
      }
    }
  }

  let mark: Mark
  let title: String
  var description: String?
  var note: String?
  var tag: String?
  var shortcut = false

  var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
      OptionMark(mark: mark)
      VStack(alignment: .leading, spacing: 2) {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
          InlineText(plain: title, links: false).font(mark.isNumber ? TypeScale.summary.font : nil).fontWeight(
            .semibold)
          if let tag, mark.isNumber {
            Text(tag).secondaryCaption()
          } else if let tag {
            Text(tag).captionFont(.bold).padding(.horizontal, 5).padding(.vertical, 1)
              .overlay(Capsule().strokeBorder(.secondary))
              .secondaryText()
          }
        }
        if let description, !description.isEmpty {
          InlineText(plain: description, links: false).font(
            mark.isNumber ? TypeScale.body.font : TypeScale.secondary.font
          )
          .secondaryText()
        }
        if let note { InlineText(plain: note, links: false).secondaryCaption() }
      }
      .multilineTextAlignment(.leading)
      .fixedSize(horizontal: false, vertical: true)
      Spacer(minLength: 0)
      if shortcut {
        Text(AppShortcut.primaryAction.glyphs).secondaryCaption().accessibilityHidden(true)
      }
      if case .go = mark {
        Image(systemName: "chevron.right").captionFont(.bold).foregroundStyle(.secondary)
          .accessibilityHidden(true)
      }
    }
  }
}

/// The checkbox, the radio button, or the number that leads an option's box.
struct OptionMark: View {
  let mark: OptionCardLabel.Mark

  var body: some View {
    Group {
      switch mark {
      case .radio(let on): pickMark(on ? "largecircle.fill.circle" : "circle", on: on)
      case .checkbox(let on): pickMark(on ? "checkmark.square.fill" : "square", on: on)
      case .number(let number, let on, let checkbox):
        if checkbox { pickMark(on ? "checkmark.square.fill" : "square", on: on) }
        Text("\(number)").font(TypeScale.secondary.font.weight(.semibold)).monospacedDigit()
          .foregroundStyle(on ? Ink.onAccent : Ink.secondary)
          .frame(width: 20, height: 20)
          .background(RoundedRectangle(cornerRadius: 5).fill(on ? Surface.accent : Color.primary.opacity(0.1)))
      case .go, .none: EmptyView()
      }
    }
    .accessibilityHidden(true)
  }

  private func pickMark(_ symbol: String, on: Bool) -> some View {
    Image(systemName: symbol).font(TypeScale.body.font).foregroundStyle(
      on ? AnyShapeStyle(Surface.accent) : AnyShapeStyle(.secondary))
  }
}

enum TypedAnswer {
  static let prompt = "Type another answer"
}

/// The last option of a question: a field for an answer in the user's own words, in an option's box. A click
/// anywhere in the box focuses the field.
struct TypedAnswerRow<Field: View>: View {
  let mark: OptionCardLabel.Mark
  var notes: [String] = []
  let focus: () -> Void
  @ViewBuilder let field: Field

  var body: some View {
    OptionCardChrome(ticked: mark.isOn) {
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        OptionMark(mark: mark)
        VStack(alignment: .leading, spacing: 2) {
          HStack(alignment: .firstTextBaseline) { field }
            .textFieldStyle(.plain)
            .font(mark.isNumber ? TypeScale.summary.font : nil)
          ForEach(notes, id: \.self) { InlineText(plain: $0, links: false).secondaryCaption() }
        }
      }
    }
    .onTapGesture(perform: focus)
  }
}

extension View {
  /// Gives the view ⇧⌘Return when `on`. One control per card owns it.
  func primaryShortcut(_ on: Bool) -> some View { shortcut(on ? .primaryAction : nil) }
}

/// The ticked options of a multi-select card, by 1-based number. The picks
/// belong to the item that the user saw, so a new item starts with none.
struct OptionPicks: Equatable {
  private(set) var ref: String
  /// The option that the user ticked at each number.
  private var ticked: [Int: TriageOption] = [:]

  init(ref: String = "") { self.ref = ref }

  mutating func toggle(_ number: Int, _ option: TriageOption) {
    if ticked.removeValue(forKey: number) == nil { ticked[number] = option }
  }

  /// These picks when they belong to the item, else none. A rule can remove
  /// or replace an option without a change to the item's ref. This keeps a
  /// pick only while its number still holds the option that the user ticked.
  /// That option must also still be tickable, and sbd must not hold an earlier answer to its card.
  func on(_ item: TriageItem) -> OptionPicks {
    guard item.ref == ref else { return OptionPicks(ref: item.ref) }
    var kept = self
    kept.ticked = ticked.filter { number, option in
      (try? item.option(String(number))) == option && item.canTick(option)
    }
    return kept
  }

  func contains(_ number: Int) -> Bool { ticked[number] != nil }

  var canSubmit: Bool { !ticked.isEmpty }

  /// The picks as `choose` names them, in the options' order.
  var keys: [String] { ticked.keys.sorted().map(String.init) }

  /// The label of each pick, in the order of `keys`.
  var labels: [String] { options.map(\.label) }

  /// The text that each pick sends, in the order of `keys`. Only an option that sends a text can be ticked.
  var messages: [String] { options.compactMap(\.sentText) }

  private var options: [TriageOption] { ticked.sorted { $0.key < $1.key }.map(\.value) }

  static let prompt = "Tick the options that apply."

  /// What Submit sends, which its box shows because it sends text as the user.
  func effect(in item: TriageItem) -> String {
    let chosen = (try? item.picks(keys)) ?? []
    guard !chosen.isEmpty else { return Self.prompt }
    guard chosen.count > 1, chosen[0].action == .send else { return Triage.combined(chosen).effect(mergeMethod: nil) }
    // `effect` puts the text on one line. Several messages read better as the list that they send.
    return "Sends:\n" + chosen.map { "- \(oneLine($0.messageOrLabel, max: 200))" }.joined(separator: "\n")
  }
}

/// A card's options as full-width boxes, stacked like its callouts. A click
/// on a box runs its option. On a multi-select card the user ticks boxes and
/// then clicks Submit, which sends the picks as one reply.
struct OptionList: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let item: TriageItem
  /// The indices of the options to draw. Each keeps its number in the item.
  let indices: [Int]
  /// False when another control on the card answers ⌘⇧Return.
  var takesShortcut = true
  @State private var picks = OptionPicks()

  /// The picks for the item on screen. A pick made on another item, such as
  /// the session's last card, is not one.
  private var current: OptionPicks { picks.on(item) }

  enum ShortcutOwner: Equatable {
    case option(Int)
    case submit
    case none
  }

  /// The control that ⌘⇧Return clicks. A multi-select card's recommended
  /// option is a checkbox, so Submit takes the shortcut there.
  static func shortcutOwner(_ item: TriageItem) -> ShortcutOwner {
    if item.hasTickable { return .submit }
    return item.primaryIndex.map(ShortcutOwner.option) ?? .none
  }

  /// Whether `control` answers ⌘⇧Return on this list.
  static func claimsShortcut(_ control: ShortcutOwner, item: TriageItem, takesShortcut: Bool) -> Bool {
    takesShortcut && shortcutOwner(item) == control
  }

  var body: some View {
    let owner = Self.shortcutOwner(item)
    let primary = item.primaryIndex
    VStack(alignment: .leading, spacing: 8) {
      ForEach(indices, id: \.self) { i in
        let option = item.options[i]
        optionView(i, option, primary: i == primary).disabled(item.holdsAnswer(for: option))
      }
      if owner == .submit { submit }
      if item.options.contains(where: item.holdsAnswer) {
        Text("Your answer is waiting for Claude to take it. To add to it, send a message.")
          .secondaryCaption()
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private func optionView(_ i: Int, _ option: TriageOption, primary: Bool) -> some View {
    if option.takesText {
      TextOption(
        session: session, ref: item.ref, number: i + 1, option: option,
        draft: model.optionDraft(session: session.id, item: item, index: i),
        shortcut: Self.claimsShortcut(.option(i), item: item, takesShortcut: takesShortcut)
      )
      .id(MessageDrafts.optionKey(session: session.id, item: item, index: i))
    } else if item.isTickable(option) {
      tickBox(i, option)
    } else if option.action == .requestReview {
      RequestReviewOption(
        session: session, ref: item.ref, number: i + 1, option: option, primary: primary,
        shortcut: Self.claimsShortcut(.option(i), item: item, takesShortcut: takesShortcut))
    } else {
      OptionButton(
        session: session, ref: item.ref, number: i + 1, option: option, primary: primary,
        shortcut: Self.claimsShortcut(.option(i), item: item, takesShortcut: takesShortcut))
    }
  }

  private func tickBox(_ i: Int, _ option: TriageOption) -> some View {
    let ticked = current.contains(i + 1)
    return Button {
      picks = current
      picks.toggle(i + 1, option)
    } label: {
      OptionCardLabel(
        mark: .checkbox(ticked), title: option.label, description: option.detail,
        tag: option.recommended ? "Recommended" : nil)
    }
    .buttonStyle(OptionCardStyle(ticked: ticked))
    .accessibilityLabel(option.recommended ? "\(option.label), recommended" : option.label)
    .accessibilityHint(option.detail ?? "")
    .accessibilityAddTraits(ticked ? .isSelected : [])
  }

  private var submit: some View {
    let picks = current
    let canTick = item.options.contains(where: item.canTick)
    return Button {
      model.choose(session.id, picks: picks)
    } label: {
      OptionCardLabel(
        mark: .go, title: "Submit", note: canTick ? picks.effect(in: item) : nil, shortcut: picks.canSubmit)
    }
    .buttonStyle(OptionCardStyle(prominent: picks.canSubmit))
    .disabled(!picks.canSubmit || model.choosing.contains("\(session.id)/picks"))
    .primaryShortcut(takesShortcut)
  }
}

/// An option's box. A click runs the option's action, or `onClick` when it
/// is set. The main option is filled. The option that owns the shortcut
/// answers ⌘⇧Return.
struct OptionButton: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let ref: String
  let number: Int
  let option: TriageOption
  let primary: Bool
  var shortcut = false
  var onClick: (() -> Void)?

  var body: some View {
    let effect = option.effect(mergeMethod: session.pr?.mergeMethod)
    VStack(alignment: .leading, spacing: 4) {
      Button {
        if let onClick {
          onClick()
        } else {
          model.choose(session.id, ref: ref, option: number, option)
        }
      } label: {
        OptionCardLabel(
          mark: .go, title: option.label, description: option.detail,
          note: option.showsEffect ? effect : nil, shortcut: shortcut)
      }
      .buttonStyle(OptionCardStyle(prominent: primary))
      .modifier(OptionControl(session: session, number: number, option: option))
      .primaryShortcut(shortcut)
      if option.action == .pause, model.isChoosing(session.id, option: number, on: ref) { SlackCheckProgress() }
    }
  }
}

/// The state and the descriptions that every button that runs an option shares. The modifier disables the button
/// while its option runs. It also disables a merge option's button while the session merges, and the options that sbd
/// refuses while the session is paused.
struct OptionControl: ViewModifier {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let number: Int
  let option: TriageOption

  func body(content: Content) -> some View {
    content
      .disabled(
        model.isChoosing(session.id, option: number)
          || (option.action.isMerge && model.merging.contains(session.id))
          || (session.pause != nil && option.action.waitsForResume)
      )
      .help(option.effect(mergeMethod: session.pr?.mergeMethod))
      .accessibilityLabel(option.accessibilityLabel(pr: session.pr?.number))
      .accessibilityHint(option.accessibilityHint(mergeMethod: session.pr?.mergeMethod))
  }
}

extension TriageOption {
  /// Whether the option's box holds a field: a reply, or a pause without a link.
  var takesText: Bool { action == .reply || needsThreadLink }
}

/// A choice that needs typing: the option's box holds its title, its
/// description, a field, and a button that sends the reply or pauses the session.
struct TextOption: View {
  @EnvironmentObject var model: BoardModel
  let session: SessionSummary
  let ref: String
  let number: Int
  let option: TriageOption
  @ObservedObject var draft: MessageField.Draft
  var shortcut = false
  /// Why the app refused the text.
  @State private var refusal: String?

  private var pauses: Bool { option.action == .pause }

  var body: some View {
    let effect = option.effect(mergeMethod: nil)
    let running = model.isChoosing(session.id, option: number)
    let verb = pauses ? "Pause" : "Send"
    OptionCardChrome(interactive: false) {
      VStack(alignment: .leading, spacing: 8) {
        // The text field reads the whole label.
        OptionCardLabel(
          mark: .none, title: option.label, description: option.detail, note: pauses ? effect : nil,
          tag: option.recommended ? "Recommended" : nil, shortcut: shortcut
        )
        .accessibilityHidden(true)
        HStack {
          TextField(
            pauses ? "Slack message link" : option.placeholder ?? option.label, text: $draft.text, axis: .vertical
          )
          .textFieldStyle(.roundedBorder)
          .sendsOnReturn(send)
          .accessibilityLabel(pauses ? "\(option.label), Slack message link" : option.label)
          .accessibilityHint(pauses ? option.accessibilityHint(mergeMethod: nil) : option.detail ?? "")
          Button(verb, action: send)
            .disabled(draft.text.isBlank || running)
            .primaryShortcut(shortcut)
            .accessibilityLabel("\(verb): \(option.label)")
        }
        if pauses, model.isChoosing(session.id, option: number, on: ref) { SlackCheckProgress() }
        RefusalLabel(refusal: refusal)
      }
    }
    .announcesRefusal(refusal)
    .onChange(of: draft.text) { refusal = nil }
  }

  private func send() {
    refusal = Self.submit($draft.text, session: session.id, ref: ref, option: number, option, to: model)
  }
}
