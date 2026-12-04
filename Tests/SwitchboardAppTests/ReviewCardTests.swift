import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

@MainActor
@Suite struct ReviewCardTests {
  @Test func requestReviewSendsThePickedReviewersWithTheItemsRef() async {
    let sent = await firstRequest {
      $0.choose("s1", ref: "rule:x", option: 1, action: .requestReview, text: "ann,@copilot")
    }

    #expect(sent.op == "choose")
    #expect(
      sent.args == ["session": "s1", "option": "1", "ref": "rule:x", "action": "requestReview", "text": "ann,@copilot"])
  }

  @Test func reviewSuggestionsAsksSbdAndReadsTheSuggestions() async throws {
    let model = offlineModel()
    let asked = MessageAttachmentTests.Sent()
    model.send = { op, args in
      asked.add(op, args)
      return [
        "session": "s1",
        "suggestions": [
          ["login": "ann", "reason": "committed to the changed files"], ["login": "@copilot", "reason": "x"],
        ],
      ]
    }

    let got = try await model.reviewSuggestions("s1")

    #expect(got.map(\.login) == ["ann", "@copilot"])
    #expect(asked.all.map(\.op) == ["review"])
    #expect(asked.all.first?.args == ["session": "s1"])
  }

  @Test func reviewSuggestionsPassesSbdsErrorOn() async {
    let model = offlineModel()
    model.send = { _, _ in throw APIError("gh: not logged in") }

    await #expect(throws: (any Error).self) { try await model.reviewSuggestions("s1") }
  }

  @Test func pickedReviewersKeepTheSuggestionsOrder() {
    let suggestions = ["ann", "bob", "@copilot"].map { ReviewerSuggestion(login: $0, reason: "") }

    #expect(ReviewerPicker.chosen(suggestions, ["@copilot", "ann"]) == ["ann", "@copilot"])
  }
}
