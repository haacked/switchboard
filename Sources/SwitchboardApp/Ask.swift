import Foundation
import SwitchboardCore

/// What an ask panel shows. The answer lives only as long as the panel.
struct AskState: Equatable {
  enum Phase: Equatable {
    case editing
    case asking
    case answered(String)
    case failed(String)

    var answer: String? {
      if case .answered(let text) = self { return text }
      return nil
    }
  }

  /// The question that the running ask or the shown answer belongs to.
  var asked: String?
  var phase = Phase.editing
}

/// Runs the asks of one panel. Only the newest ask may show its result.
@MainActor
final class AskRunner {
  /// Asks run apart from the model's `worker`, because one can take a minute and `worker` runs one action at a time.
  private let queue: DispatchQueue
  private var running: CallCancel?

  init(label: String) { queue = DispatchQueue(label: label) }

  /// Runs `ask` on the runner's queue and hands `show` its outcome. It cancels an ask that is still running first.
  func start(
    _ ask: @escaping @Sendable (CallCancel) throws -> String, show: @escaping @MainActor (AskState.Phase) -> Void
  ) {
    cancel()
    let token = CallCancel()
    running = token
    queue.async {
      let result = Result { try ask(token) }
      Task { @MainActor in
        guard self.running === token else { return }
        switch result {
        case .success(let answer): show(.answered(answer))
        case .failure(let error): show(.failed("\(error)"))
        }
      }
    }
  }

  func cancel() {
    running?.cancel()
    running = nil
  }
}
