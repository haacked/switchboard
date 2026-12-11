import Foundation
import SwitchboardCore

/// The You panel's stats and profile. Only the panel observes it, so a load redraws no other view.
@MainActor
final class YouStore: ObservableObject {
  /// The stats, read when the panel opens.
  @Published var stats: UserStats?
  @Published var statsLoading = false
  @Published var statsError: String?
  /// The user's profile as sbd last answered it, or nil before the first read.
  @Published var profile: UserProfile?
  @Published var profileError: String?
}

extension BoardModel {
  /// Reads the You panel's stats in this Mac's calendar. `refresh` makes sbd read GitHub again instead of answering
  /// from its cache.
  func loadStats(refresh: Bool = false) {
    you.statsLoading = true
    perform(
      "stats", StatsBuckets.requestArgs(calendar: .current, refresh: refresh), on: youWork,
      then: { reply in
        do {
          self.you.stats = try JSONCoding.convert(reply, to: UserStats.self)
          self.you.statsError = nil
        } catch {
          self.you.statsError = "can't read sbd's stats: \(error)"
        }
      },
      failed: { self.you.statsError = "\($0)" },
      finally: { self.you.statsLoading = false })
  }

  func loadProfile() { profileRequest([:]) }

  /// Saves every field of `profile`. An empty field clears it in config.json.
  func saveProfile(_ profile: UserProfile) {
    let set = (try? JSON(encoding: profile).object) ?? [:]
    let fields = UserProfile.CodingKeys.allCases.map { ($0.stringValue, set[$0.stringValue] ?? .string("")) }
    profileRequest(["profile": .object(Dictionary(uniqueKeysWithValues: fields))])
  }

  private func profileRequest(_ args: [String: JSON]) {
    perform(
      "profile", args, on: profileWork,
      then: { reply in
        do {
          self.you.profile = try JSONCoding.convert(reply, to: UserProfile.self)
          self.you.profileError = nil
        } catch {
          self.you.profileError = "can't read sbd's profile: \(error)"
        }
      }, failed: { self.you.profileError = "\($0)" })
  }
}
