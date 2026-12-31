import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

/// The devboxes that the Start of a report or an item offers. sbd accepts only a host that runs before the start, so
/// the app offers the shared hogli hosts.
@MainActor
@Suite struct StartDevboxTests {
  private nonisolated static let posthog = ["PostHog/posthog": "~/posthog"]
  private static let report = reportFixture("0f1e2d3c-0000-4000-8000-00000000000a", repoSlug: "PostHog/posthog")

  private static func choices(for report: InboxReport? = nil, hosts: [HostStatus]) -> [StartDevbox] {
    StartDevbox.choices(repository: (report ?? Self.report).validRepoSlug, noun: "report", hosts: hosts)
  }

  private static func shared(_ name: String, _ repos: [String: String]? = posthog) -> HostStatus {
    HostStatus(name: name, kind: "hogli", layout: "shared", repos: repos)
  }

  /// Hosts that the app must not offer, although each lists the repository.
  private nonisolated static let others = [
    HostStatus(name: "boxes", kind: "hogli", layout: "perSession", repos: posthog),
    HostStatus(name: "mini", kind: "ssh", layout: "shared", repos: posthog),
    HostStatus(
      name: "typo", kind: "hogli", problem: "a hogli host with the shared layout needs a workspace", layout: "shared",
      repos: posthog),
  ]

  @Test func noHostsGiveNoChoice() {
    #expect(Self.choices(hosts: []).isEmpty)
  }

  /// The one devbox needs no name in its title.
  @Test func oneSharedHogliHostIsTheDevbox() throws {
    let choices = Self.choices(hosts: [Self.shared("work")])

    let choice = try #require(choices.first)
    #expect(choices.count == 1)
    #expect(choice.host == "work")
    #expect(choice.title == "Start on Devbox")
    #expect(choice.refusal == nil)
  }

  @Test(arguments: others)
  func aHostThatIsNoSharedDevboxGivesNoChoice(_ host: HostStatus) {
    #expect(Self.choices(hosts: [host]).isEmpty)
  }

  /// The hosts that the app doesn't offer don't count as devboxes in the title either.
  @Test func theOtherHostsLeaveTheOneDevboxItsTitle() {
    let choices = Self.choices(hosts: Self.others + [Self.shared("work")])

    #expect(choices.map(\.host) == ["work"])
    #expect(choices.map(\.title) == ["Start on Devbox"])
  }

  /// Each devbox has its own item, and only the one without the repository is refused.
  @Test func severalDevboxesAreNamedAndSortedAndRefusedOnTheirOwn() {
    let choices = Self.choices(
      hosts: [Self.shared("west"), Self.shared("east", ["Acme/Ledger": "~/ledger"])])

    #expect(choices.map(\.host) == ["east", "west"])
    #expect(choices.map(\.title) == ["Start on east", "Start on west"])
    #expect(
      choices.map(\.refusal) == [
        "east has no checkout of PostHog/posthog. Add it to its repos in config.json.", nil,
      ])
  }

  /// sbd matches the repository without case, so the app must not refuse what sbd takes.
  @Test func aRepositoryKeyInAnotherCaseMatches() {
    let choices = Self.choices(hosts: [Self.shared("work", ["posthog/PostHog": "~/posthog"])])

    #expect(choices.map(\.refusal) == [nil])
  }

  @Test(arguments: [nil, [:], ["PostHog/posthog-private": "~/private"]] as [[String: String]?])
  func aDevboxThatDoesNotListTheRepositoryIsRefusedWithTheReason(_ repos: [String: String]?) {
    let choices = Self.choices(hosts: [Self.shared("work", repos)])

    #expect(choices.map(\.host) == ["work"])
    #expect(
      choices.map(\.refusal) == ["work has no checkout of PostHog/posthog. Add it to its repos in config.json."])
  }

  @Test(arguments: [nil, "", "PostHog", "../../etc", "PostHog/posthog "] as [String?])
  func aReportWithNoUsableSlugIsRefusedOnEveryDevbox(_ slug: String?) {
    let report = reportFixture("0f1e2d3c-0000-4000-8000-00000000000c", repoSlug: slug)

    let choices = Self.choices(for: report, hosts: [Self.shared("east"), Self.shared("west")])

    #expect(choices.map(\.refusal) == ["The report names no repository.", "The report names no repository."])
  }

  /// The text names what the source lists.
  @Test func anItemWithoutARepositoryIsRefusedAsAnItem() {
    let choices = StartDevbox.choices(repository: nil, noun: "item", hosts: [Self.shared("work")])

    #expect(choices.map(\.refusal) == ["The item names no repository."])
  }

  /// No devbox can take a session of the source, although one lists the repository.
  @Test func aRefusalOfTheSourceAppliesToEveryDevbox() {
    let choices = StartDevbox.choices(
      repository: "PostHog/posthog", noun: "item", refusal: "The source stays on this Mac.",
      hosts: [Self.shared("east"), Self.shared("west", [:])])

    #expect(choices.map(\.host) == ["east", "west"])
    #expect(
      choices.map(\.refusal) == ["The source stays on this Mac.", "The source stays on this Mac."])
  }
}
