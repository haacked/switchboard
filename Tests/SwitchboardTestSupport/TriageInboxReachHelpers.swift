@testable import SwitchboardCore

/// The kinds whose Inbox shows only what stops their turn.
public let conversationKinds = everyKind.filter { $0.inboxItems == .blockingPrompts }
