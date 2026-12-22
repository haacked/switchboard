import Charts
import SwiftUI
import SwitchboardCore

/// The toolbar's You button. Its popover shows the user's stats and the profile that every session's prompt ends
/// with.
struct YouButton: View {
  @EnvironmentObject var model: BoardModel

  var body: some View {
    Button {
      model.showingYou.toggle()
    } label: {
      Label("You", systemImage: "person.crop.circle")
    }
    .help("Your stats and profile")
    .popover(isPresented: $model.showingYou, arrowEdge: .bottom) {
      YouPanel()
    }
  }
}

enum YouTab: String {
  case stats, profile
}

struct YouPanel: View {
  @EnvironmentObject var model: BoardModel
  @AppStorage("youTab") private var tab = YouTab.stats

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Picker("View", selection: $tab) {
        Text("Stats").tag(YouTab.stats)
        Text("Profile").tag(YouTab.profile)
      }
      .pickerStyle(.segmented)
      .labelsHidden()
      .clickAnchor("you-tabs")
      switch tab {
      case .stats: YouStats(you: model.you)
      case .profile: YouProfileForm(you: model.you)
      }
    }
    .padding()
    .frame(width: 420)
  }
}

extension StatsPeriod {
  var label: String {
    switch self {
    case .day: "Day"
    case .week: "Week"
    case .month: "Month"
    }
  }

  var current: String {
    switch self {
    case .day: "today"
    case .week: "this week"
    case .month: "this month"
    }
  }

  var previous: String {
    switch self {
    case .day: "yesterday"
    case .week: "last week"
    case .month: "last month"
    }
  }
}

struct YouStats: View {
  @EnvironmentObject var model: BoardModel
  @ObservedObject var you: YouStore
  @AppStorage("youStatsPeriod") private var period = StatsPeriod.week

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Picker("Period", selection: $period) {
          ForEach(StatsPeriod.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        Button {
          model.loadStats(refresh: true)
        } label: {
          Label("Refresh", systemImage: "arrow.clockwise")
        }
        .labelStyle(.iconOnly)
        .help("Read GitHub again")
        .disabled(you.statsLoading)
      }
      if let stats = you.stats {
        let buckets = stats[period]
        MetricRow(title: "Sessions started", buckets: buckets, count: { $0.sessions }, period: period)
        MetricRow(title: "PRs merged", buckets: buckets, count: \.merged, period: period)
        MetricRow(title: "PRs reviewed", buckets: buckets, count: \.reviewed, period: period)
        MetricRow(
          title: "Interventions per merged session", buckets: buckets,
          value: { $0.mergedSessions?.interventionsPerSession }, format: StatsFormat.average, period: period
        )
        .help(
          "How often you sent a prompt after the first one, or answered a question or a permission request, before a session's PR merged"
        )
        MetricRow(
          title: "Tokens per merged session", buckets: buckets, value: { $0.mergedSessions?.tokensPerSession },
          format: StatsFormat.tokens, period: period
        )
        .help(Self.tokenHelp(buckets.last?.mergedSessions))
        if let line = Self.unattendedText(buckets.last?.mergedSessions, period) {
          Text(line).font(.caption).foregroundStyle(.secondary)
        }
        Divider()
        footer(stats)
      } else if let error = you.statsError {
        Text(error).foregroundStyle(.secondary)
      } else {
        ProgressView().frame(maxWidth: .infinity)
      }
    }
    .onAppear { model.loadStats() }
  }

  @ViewBuilder private func footer(_ stats: UserStats) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(Self.streakText(stats.streak(), window: stats.streakWindow))
      if let since = stats.since {
        Text(
          "Counting sessions since \(Date(timeIntervalSince1970: Double(since) / 1000).formatted(date: .abbreviated, time: .omitted))"
        )
        .foregroundStyle(.secondary)
      }
      if stats.readingTokens == true {
        Text("Still reading transcripts, so tokens can be too low").foregroundStyle(.secondary)
      }
      if let line = stats.githubError.map({ "No PR counts: \($0)" })
        ?? you.statsError.map({ "Couldn't refresh: \($0)" })
      {
        Text(line).foregroundStyle(.secondary).lineLimit(3)
      }
    }
    .font(.caption)
  }

  static func unattendedText(_ merged: MergedSessionStats?, _ period: StatsPeriod) -> String? {
    merged.map { "\($0.unattended) of \($0.sessions) sessions merged \(period.current) without you" }
  }

  static func tokenHelp(_ merged: MergedSessionStats?) -> String {
    let meaning = "Every token that a session and its subagents used until its PR merged, cache reads included"
    guard let usage = merged?.usage, usage.total > 0 else { return meaning }
    func part(_ count: Int, _ name: String) -> String { "\(StatsFormat.tokens(Double(count))) \(name)" }
    let parts = [
      part(usage.input, "input"), part(usage.output, "output"), part(usage.cacheRead, "cache read"),
      part(usage.cacheWrite, "cache write"),
    ]
    return "\(meaning). All sessions in this period: \(parts.joined(separator: ", "))"
  }

  static func streakText(_ days: Int, window: Int) -> String {
    switch days {
    case 0: "No streak yet"
    case window...: "\(window)+ day streak"
    case 1: "1 day streak"
    default: "\(days) day streak"
    }
  }
}

/// One metric's current value, the previous bucket's value, and a bar for each bucket, the current one last.
private struct MetricRow: View {
  let title: String
  let buckets: [StatsBucket]
  let value: (StatsBucket) -> Double?
  let format: (Double) -> String
  let period: StatsPeriod

  init(
    title: String, buckets: [StatsBucket], value: @escaping (StatsBucket) -> Double?,
    format: @escaping (Double) -> String, period: StatsPeriod
  ) {
    self.title = title
    self.buckets = buckets
    self.value = value
    self.format = format
    self.period = period
  }

  init(title: String, buckets: [StatsBucket], count: @escaping (StatsBucket) -> Int?, period: StatsPeriod) {
    self.init(
      title: title, buckets: buckets, value: { count($0).map(Double.init) }, format: { String(Int($0)) },
      period: period)
  }

  private func text(_ value: Double?) -> String { value.map(format) ?? "–" }

  var body: some View {
    let values = buckets.map(value)
    HStack(alignment: .center, spacing: 12) {
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.caption).foregroundStyle(.secondary)
        Text(text(values.last ?? nil)).font(.title2.monospacedDigit().weight(.semibold))
        Text("\(period.current) · \(period.previous): \(text(values.dropLast().last ?? nil))")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
      .frame(width: 185, alignment: .leading)
      Chart(Array(zip(buckets, values).enumerated()), id: \.offset) { i, item in
        let (bucket, value) = item
        BarMark(x: .value("Bucket", String(i)), y: .value("Value", value ?? 0))
          .foregroundStyle(i == values.count - 1 ? Color.accentColor : Color.secondary.opacity(0.4))
          .accessibilityLabel(
            Date(timeIntervalSince1970: Double(bucket.start) / 1000).formatted(date: .abbreviated, time: .omitted)
          )
          .accessibilityValue(value.map(format) ?? "no count")
      }
      .chartXAxis(.hidden)
      .chartYAxis(.hidden)
      .frame(height: 40)
      .accessibilityLabel("\(title) for each \(period.label.lowercased())")
    }
  }
}

struct YouProfileForm: View {
  @EnvironmentObject var model: BoardModel
  @ObservedObject var you: YouStore
  @State private var draft = UserProfile()
  /// The profile that the draft started from. An answer from sbd replaces the draft only while the draft still
  /// equals it, so text typed while a save is in flight stays.
  @State private var seeded = UserProfile()

  private func text(_ field: WritableKeyPath<UserProfile, String?>) -> Binding<String> {
    Binding(get: { draft[keyPath: field] ?? "" }, set: { draft[keyPath: field] = $0 })
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      // sbd's first answer replaces the draft, so the fields wait for it instead of taking text that it would drop.
      Group {
        TextField("Name", text: text(\.name))
        TextField("Pronouns", text: text(\.pronouns), prompt: Text("Pronouns, such as she/her"))
        TextField("Role", text: text(\.role), prompt: Text("Role, such as staff engineer"))
        TextField("Time zone", text: text(\.timeZone), prompt: Text(TimeZone.current.identifier))
        Text("How I like to work").font(.caption).foregroundStyle(.secondary)
        TextEditor(text: text(\.notes))
          .font(.body)
          .frame(height: 110)
          .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.secondary.opacity(0.3)))
          .accessibilityLabel("How I like to work")
      }
      .disabled(you.profile == nil)
      if let error = you.profileError {
        Text(error).font(.caption).foregroundStyle(.red)
      }
      HStack {
        Text("Sessions see this the next time claude starts in them. Switchboard doesn't send it anywhere else.")
          .font(.caption)
          .foregroundStyle(.secondary)
        Spacer()
        Button("Save") { model.saveProfile(draft.normalized()) }
          .keyboardShortcut(.defaultAction)
          .disabled(you.profile == nil || draft.normalized() == you.profile)
      }
    }
    .textFieldStyle(.roundedBorder)
    .onAppear { model.loadProfile() }
    .onChange(of: you.profile, initial: true) {
      guard let profile = you.profile else { return }
      if draft.normalized() == seeded.normalized() { draft = profile }
      seeded = profile
    }
    // A refused save leaves the focus and the fields as they were. Without this announcement, VoiceOver says nothing.
    .onChange(of: you.profileError) {
      if let error = you.profileError { AccessibilityNotification.Announcement(error).post() }
    }
  }
}
