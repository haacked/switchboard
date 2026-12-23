@testable import SwitchboardCore

/// Every session kind. The switch has no default, so a new kind stops this file from compiling until it is listed.
public let everyKind: [SessionKind] = [SessionKind.work, .manager, .chat, .operator, .operatorChat].map {
  (kind: SessionKind) -> SessionKind in
  switch kind {
  case .work, .manager, .chat, .operator, .operatorChat: kind
  }
}
