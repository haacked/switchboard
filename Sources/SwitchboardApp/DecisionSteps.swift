import SwiftUI
import SwitchboardCore

/// A step of the decision view: one decision by its number, or Review.
enum DecisionStep: Hashable {
  case decision(Int)
  case review
}

/// What the Inbox keeps about the open list with `ref`.
struct DecisionStepEntry: Equatable {
  var ref: String
  var step: DecisionStep?
  /// Whether the ask field is open, by decision number. A decision without a value has an open field while its
  /// question has unsent text.
  var asking: [Int: Bool] = [:]
}

/// What the user answers a decision with. `options` holds 1-based option numbers.
enum DecisionReply: Equatable, Sendable {
  case options([Int])
  case text(String)
  case skip
}

enum DecisionKeyAction: Equatable, Sendable {
  case next, previous
  case pick(Int)
  case focusOther, focusAsk, skip, review, submit
}

/// What the Inbox's summary of a session draws above the kept drafts.
enum InboxContent {
  case failedRemoval
  case pauseDue(PauseDue)
  case item(TriageItem)
  case noItem
}

extension SessionSummary {
  var inboxContent: InboxContent {
    if removal?.state == .failed { return .failedRemoval }
    if let pauseDue { return .pauseDue(pauseDue) }
    return triage.map(InboxContent.item) ?? .noItem
  }

  /// The item that the Inbox draws. Nil while it draws something else in the item's place.
  var shownItem: TriageItem? {
    guard case .item(let item) = inboxContent else { return nil }
    return item
  }

  /// The list that the step view shows. Nil while the item doesn't carry the
  /// list, as a held prompt's item doesn't, even when a list is open.
  /// Nil too while the Inbox draws something else in place of the item.
  var stepList: DecisionList? {
    guard let item = shownItem, item.hasDecisionList else { return nil }
    return shownDecisions
  }
}

/// Which step Next, Back, an answer, and a key go to. The reply numbers its
/// decisions, and the numbers need not run 1, 2, 3, so the steps follow the
/// list's order.
struct DecisionSteps {
  let list: DecisionList
  private var numbers: [Int] { list.decisions.map(\.number) }

  init(_ list: DecisionList) { self.list = list }

  /// The step to show for `step`: the step itself while the list has it,
  /// else the first unanswered decision, else Review.
  func resolve(_ step: DecisionStep?) -> DecisionStep {
    if let step, step == .review || numbers.contains(where: { .decision($0) == step }) { return step }
    return list.unanswered.first.map(DecisionStep.decision) ?? .review
  }

  func next(from step: DecisionStep) -> DecisionStep {
    guard case .decision(let n) = step, let i = numbers.firstIndex(of: n), i + 1 < numbers.count else {
      return .review
    }
    return .decision(numbers[i + 1])
  }

  func previous(from step: DecisionStep) -> DecisionStep {
    guard let last = numbers.last else { return step }
    guard case .decision(let n) = step else { return .decision(last) }
    guard let i = numbers.firstIndex(of: n), i > 0 else { return step }
    return .decision(numbers[i - 1])
  }

  /// Where the view goes once sbd accepts the answer. A pick on a one-choice
  /// decision goes to the next unanswered decision, wrapping to an earlier
  /// one, and to Review when none is left. A pick on a multi-select decision,
  /// a typed answer, and a skip stay, so the user can tick more or read what
  /// they wrote. `list` is the list before the answer.
  func step(afterAnswering number: Int, with reply: DecisionReply) -> DecisionStep {
    let stay = DecisionStep.decision(number)
    guard case .options = reply, list.decisions.first(where: { $0.number == number })?.multiSelect != true else {
      return stay
    }
    let open = list.unanswered.filter { $0 != number }
    let i = numbers.firstIndex(of: number) ?? 0
    let after = open.first { numbers.firstIndex(of: $0)! > i }
    return (after ?? open.first).map(DecisionStep.decision) ?? .review
  }

  /// The action of a key pressed in the step view, or nil to leave the key
  /// alone. `focus` is what has the keyboard, and a text field keeps every key.
  /// `options` is the number of options on the current decision. Only ⇧⌘Return
  /// takes a modifier. Command, Option, and Control leave every other key to
  /// the menus.
  static func keyAction(
    _ key: KeyEquivalent, modifiers: EventModifiers, onReview: Bool, options: Int, focus: DecisionFocus? = nil
  ) -> DecisionKeyAction? {
    guard focus != .other, focus != .ask else { return nil }
    let modifiers = modifiers.intersection([.shift, .command, .option, .control])
    if key == .return { return modifiers == [.command, .shift] ? (onReview ? .submit : .next) : nil }
    guard modifiers.isDisjoint(with: [.command, .option, .control]) else { return nil }
    switch key {
    case "]", .rightArrow: return .next
    case "[", .leftArrow: return .previous
    case "r": return .review
    case "o": return onReview ? nil : .focusOther
    case "s": return onReview ? nil : .skip
    case "a", "/": return onReview ? nil : .focusAsk
    default:
      guard !onReview, let n = Int(String(key.character)), n >= 1, n <= options + 1 else { return nil }
      // The typed answer is the last option.
      return n > options ? .focusOther : .pick(n)
    }
  }
}
