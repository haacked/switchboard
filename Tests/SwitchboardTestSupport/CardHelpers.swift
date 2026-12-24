@testable import SwitchboardCore

public let fruitQuestions: JSON = [
  "questions": [
    [
      "question": "Which fruit?", "header": "Fruit", "multiSelect": false,
      "options": [["label": "apple", "description": "Red"], ["label": "Cherry"]],
    ],
    [
      "question": "Which colors?", "header": "Colors", "multiSelect": true,
      "options": [["label": "red"], ["label": "Blue"], ["label": "green"]],
    ],
  ]
]

public func ask(_ input: JSON = fruitQuestions, id: String? = "q1") -> [String: JSON] {
  tool("AskUserQuestion", input.object ?? [:], id: id)
}

public let touch = tool("Bash", ["command": "touch x"])

public let touchCall = tool("Bash", ["command": "touch x"], id: "b1")

/// Events of a turn whose call opens a prompt. The PermissionRequest is
/// event 3, so its card's id is 3.
public func promptTurn(_ call: [String: JSON], _ request: [String: JSON]) -> [Event] {
  [
    event("UserPromptSubmit", 0, ["prompt": "go"]), event("PreToolUse", 1, call),
    Event(id: 3, session: "s1", t: 2, kind: "PermissionRequest", data: .object(request)),
  ]
}

public func permissionTurn() -> [Event] { promptTurn(touchCall, touch) }

public func questionTurn() -> [Event] { promptTurn(ask(), ask(id: nil)) }

/// A turn whose call opens a prompt for a tool whose dialog sbd can't tell apart.
public func fetchTurn() -> [Event] {
  let fetch = ["url": JSON.string("https://example.com")]
  return promptTurn(tool("WebFetch", fetch, id: "f1"), tool("WebFetch", fetch))
}
