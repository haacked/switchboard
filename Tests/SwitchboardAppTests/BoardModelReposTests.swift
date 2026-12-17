import AppKit
import SwitchboardCore
import Testing

@testable import SwitchboardApp

@MainActor
@Suite struct BoardModelRepos {
  static let alpha = KnownRepo(path: "/Users/me/dev/alpha", name: "alpha", used: 20)
  static let beta = KnownRepo(path: "/Users/me/dev/beta", name: "beta", used: 30)

  @Test func openNewSessionOpensANewSheetWithoutAGroup() {
    let model = offlineModel()

    model.openNewSession()
    let first = model.newSession

    #expect(model.presentingSheet)
    #expect(first?.group == nil)
    model.newSession = nil
    model.openNewSession()
    #expect(model.newSession?.id != first?.id)
  }

  /// A re-added repository moves to the front. The model removes its older row, so no two rows share an id.
  @Test func addRepoMovesAKnownRepoFirstWithoutADuplicate() async throws {
    let model = offlineModel()
    model.knownRepos = [Self.beta, Self.alpha]
    let added = try JSON(encoding: Self.alpha)
    model.send = { op, _ in op == "repo-add" ? added : .null }

    model.addRepo(Self.alpha.path) { _ in }
    await settle { model.knownRepos?.first == Self.alpha }

    #expect(model.knownRepos == [Self.alpha, Self.beta])
  }

  /// The next sheet's `repos` request waits behind `new`, so the kept list must already have the repository first.
  @Test func createMovesTheSessionsRepoFirstBeforeSbdAnswers() {
    let model = offlineModel()
    model.knownRepos = [Self.beta, Self.alpha]
    model.send = { _, _ in .null }

    model.create(NewSession(path: Self.alpha.path))

    #expect(model.knownRepos == [Self.alpha, Self.beta])
  }

  /// A checkout on a host can have the path of a repository on this Mac, which the session does not use.
  @Test(arguments: [(nil as String?, true), ("local", true), ("", true), ("devbox", false)])
  func createMovesTheRepoFirstOnlyForASessionOnThisMac(host: String?, moves: Bool) {
    let model = offlineModel()
    model.knownRepos = [Self.beta, Self.alpha]
    model.send = { _, _ in .null }

    model.create(NewSession(path: Self.alpha.path, host: host))

    #expect(model.knownRepos == (moves ? [Self.alpha, Self.beta] : [Self.beta, Self.alpha]))
  }

  @Test func addRepoLeavesTheListAsItIsWhenSbdRefusesThePath() async {
    let model = offlineModel()
    model.knownRepos = [Self.alpha]
    model.send = { op, _ in
      if op == "repo-add" { throw APIError("/tmp isn't in a git repository") }
      return .null
    }
    var refusal: String?

    model.addRepo("/tmp") { result in
      if case .failure(let error) = result { refusal = "\(error)" }
    }
    await settle { refusal != nil }

    #expect(refusal?.contains("isn't in a git repository") == true)
    #expect(model.knownRepos == [Self.alpha])
  }

  @Test func loadReposReplacesTheListWithSbdsAnswer() async throws {
    let model = offlineModel()
    model.knownRepos = [Self.alpha]
    let answer = try JSON(encoding: [Self.beta, Self.alpha])
    model.send = { op, _ in op == "repos" ? answer : .null }

    model.loadRepos()
    await settle { model.knownRepos?.first == Self.beta }

    #expect(model.knownRepos == [Self.beta, Self.alpha])
  }

  /// A list that never loaded becomes empty, so the picker stops showing "Loading…".
  @Test func loadReposShowsAnEmptyListWhenSbdFailsBeforeAnyLoad() async {
    let model = offlineModel()
    model.send = { op, _ in
      if op == "repos" { throw Boom() }
      return .null
    }

    model.loadRepos()
    await settle { model.knownRepos != nil }

    #expect(model.knownRepos == [])
  }

  /// The model sends requests in order on one queue, so the add's answer arrives after the failed load.
  @Test func loadReposKeepsTheListWhenSbdFails() async throws {
    let model = offlineModel()
    model.knownRepos = [Self.alpha]
    let added = try JSON(encoding: Self.beta)
    model.send = { op, _ in
      if op == "repos" { throw Boom() }
      return op == "repo-add" ? added : .null
    }

    model.loadRepos()
    model.addRepo(Self.beta.path) { _ in }
    await settle { model.knownRepos?.first == Self.beta }

    #expect(model.knownRepos == [Self.beta, Self.alpha])
  }

  static let devbox = HostStatus(
    name: "devbox", kind: "hogli", layout: "shared", repos: ["PostHog/posthog": "~/posthog"])

  @Test func loadHostsReplacesTheListWithSbdsAnswer() async throws {
    let model = offlineModel()
    let answer = try JSON(encoding: [Self.devbox])
    model.send = { op, _ in op == "hosts" ? answer : .null }

    model.loadHosts()
    await settle { !model.hosts.isEmpty }

    #expect(model.hosts == [Self.devbox])
  }

  /// A failed read keeps the hosts that the sheet already offers.
  @Test func loadHostsKeepsTheListWhenSbdFails() async {
    let model = offlineModel()
    model.hosts = [Self.devbox]
    let asked = Counter()
    model.send = { op, _ in
      if op == "hosts" {
        asked.increment()
        throw Boom()
      }
      return .null
    }

    model.loadHosts()
    await settle { asked.value >= 1 }

    #expect(asked.value >= 1)
    #expect(model.hosts == [Self.devbox])
  }

  /// sbd can be restarting when the sheet opens.
  @Test func loadHostsAsksAgainAfterAFailedRead() async throws {
    let model = offlineModel()
    let answer = try JSON(encoding: [Self.devbox])
    let asked = Counter()
    model.send = { op, _ in
      guard op == "hosts" else { return .null }
      if asked.increment() == 1 { throw Boom() }
      return answer
    }

    model.loadHosts()
    await settle { !model.hosts.isEmpty }

    #expect(model.hosts == [Self.devbox])
  }

  /// The sheet of a session on a host keeps its form until sbd answers, and the window still shows a refusal.
  @Test(arguments: [true, false]) func createTellsItsCallerWhetherSbdMadeTheSession(accepts: Bool) async {
    let model = offlineModel()
    model.send = { op, _ in
      if op == "new" && !accepts { throw Boom() }
      return op == "new" ? ["id": "swb_new"] : .null
    }
    var answers: [Bool] = []

    model.create(NewSession(path: Self.alpha.path)) { answers.append($0) }
    await settle { !answers.isEmpty }

    #expect(answers == [accepts])
    #expect((model.actionError == nil) == accepts)
  }

  /// An answer without the session's id shows no session, so the sheet keeps its form.
  @Test(arguments: [JSON.null, ["id": .string("")]]) func createTakesAnAnswerWithoutASessionIdAsNoSession(answer: JSON)
    async
  {
    let model = offlineModel()
    model.send = { _, _ in answer }
    var answers: [Bool] = []

    model.create(NewSession(path: Self.alpha.path)) { answers.append($0) }
    await settle { !answers.isEmpty }

    #expect(answers == [false])
    #expect(model.actionError != nil)
    #expect(model.selection == nil)
  }

  /// A New Session sheet that opened while sbd didn't answer gave up on its hosts after its tries.
  @Test func theHostsAreReadAgainWhenSbdAnswersAgain() async throws {
    let model = offlineModel()
    let answer = try JSON(encoding: [Self.devbox])
    model.send = { op, _ in op == "hosts" ? answer : .null }

    model.apply(.failure(Boom()), followups: nil)
    #expect(model.hosts.isEmpty)
    model.apply(.success([]), followups: nil)
    await settle { !model.hosts.isEmpty }

    #expect(model.hosts == [Self.devbox])
  }

  /// `new` waits on no `hosts` request, which can take as long as sbd's read of `coder list`.
  @Test func createDoesNotWaitForAHostsRead() async {
    let model = offlineModel()
    let release = DispatchSemaphore(value: 0)
    let created = Counter()
    model.send = { op, _ in
      if op == "hosts" { release.wait() }
      if op == "new" { created.increment() }
      return .null
    }

    model.loadHosts()
    model.create(NewSession(path: Self.alpha.path))
    await settle { created.value == 1 }
    #expect(created.value == 1)
    release.signal()
  }
}
