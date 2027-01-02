import SwiftUI
import SwitchboardCore

/// What the user does to the open decision list, from a click or a key, for each view that shows a part of the step.
@MainActor
struct DecisionActions {
  let model: BoardModel
  let session: String
  let list: DecisionList
  @Binding var step: DecisionStep?

  var steps: DecisionSteps { DecisionSteps(list) }
  var current: DecisionStep { steps.resolve(step) }
  var decision: PendingDecision? {
    guard case .decision(let n) = current else { return nil }
    return list.decisions.first { $0.number == n }
  }

  /// Picks the option, or on a multi-select decision ticks or unticks it.
  /// Unticking the last ticked option sends nothing, because sbd keeps an
  /// answer until another one replaces it.
  func pick(_ number: Int) {
    guard let decision, list.pendingAskReason == nil else { return }
    var picks = [number]
    if decision.multiSelect {
      let labels = list.answer(decision.number)?.labels ?? []
      var ticked = Set(decision.options.indices.filter { labels.contains(decision.options[$0].label) }.map { $0 + 1 })
      if ticked.remove(number) == nil { ticked.insert(number) }
      guard !ticked.isEmpty else { return }
      picks = ticked.sorted()
    }
    let here = DecisionStep.decision(decision.number)
    let target = steps.step(afterAnswering: decision.number, with: .options(picks))
    step = here
    model.answerDecision(session, ref: list.ref, number: decision.number, .options(picks)) {
      guard target != here else { return }
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
        // The user may have moved on in the meantime.
        if step == here { step = target }
      }
    }
  }

  func skip() {
    guard let decision, list.pendingAskReason == nil else { return }
    model.answerDecision(session, ref: list.ref, number: decision.number, .skip)
  }

  /// Runs the action of a key pressed in a view of the step that has the keyboard focus. It leaves the key alone when
  /// it has no action, and when the action is Submit and `submit` is nil.
  func handle(
    _ press: KeyPress, focus: FocusState<DecisionFocus?>.Binding, openAsk: () -> Void, submit: (() -> Void)?
  ) -> KeyPress.Result {
    guard
      let action = DecisionSteps.keyAction(
        press.key, modifiers: press.modifiers, onReview: current == .review, options: decision?.options.count ?? 0,
        focus: focus.wrappedValue)
    else { return .ignored }
    switch action {
    case .next: step = steps.next(from: current)
    case .previous: step = steps.previous(from: current)
    case .review: step = .review
    case .pick(let n): pick(n)
    case .focusOther: focus.wrappedValue = .other
    case .focusAsk: openAsk()
    case .skip: skip()
    case .submit:
      guard let submit else { return .ignored }
      submit()
    }
    return .handled
  }

  /// Sends the answers. `confirmStale` asks the user first when the session replied since the decisions.
  func submit(confirmStale: () -> Void) {
    guard list.message != nil, list.pendingAskReason == nil else { return }
    if list.stale { confirmStale() } else { model.submitDecisions(session) }
  }
}
