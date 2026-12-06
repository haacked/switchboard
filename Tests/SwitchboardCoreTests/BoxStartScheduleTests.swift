import Foundation
import Testing

@testable import SwitchboardCore

private let minute: Int64 = 60_000
private let hour = 60 * minute
/// The time of the first failure in these tests.
private let first: Int64 = 1_794_377_500_000

/// `next` returns the time of the next start, in ms since the epoch, or nil to give up.
@Suite struct BoxStartScheduleTests {
  @Test func theFirstFailureRetriesAfter5Minutes() {
    #expect(BoxStartSchedule.next(failures: 1, firstFailureAt: first, now: first) == first + 5 * minute)
  }

  @Test func theSecondFailureRetries10MinutesAfterIt() {
    let now = first + 5 * minute

    #expect(BoxStartSchedule.next(failures: 2, firstFailureAt: first, now: now) == now + 10 * minute)
  }

  @Test func theThirdAndFourthFailuresRetry20MinutesAfterEach() {
    let third = first + 15 * minute
    let fourth = first + 35 * minute

    #expect(BoxStartSchedule.next(failures: 3, firstFailureAt: first, now: third) == third + 20 * minute)
    #expect(BoxStartSchedule.next(failures: 4, firstFailureAt: first, now: fourth) == fourth + 20 * minute)
  }

  /// The delays count from each failure, so a retry that ran late moves every later one.
  @Test func theDelayCountsFromTheFailureAndNotFromTheScheduledTime() {
    let late = first + 7 * minute

    #expect(BoxStartSchedule.next(failures: 2, firstFailureAt: first, now: late) == late + 10 * minute)
  }

  /// Failures at 0, 5, 15, 35, and 55 minutes each retry. The failure at 75 minutes comes after the hour and gives
  /// up.
  @Test func theFullScheduleRetriesFiveTimesAndGivesUpOnTheSixthFailure() {
    var now = first
    var starts: [Int64] = []
    var failures = 0
    while true {
      failures += 1
      guard let next = BoxStartSchedule.next(failures: failures, firstFailureAt: first, now: now) else { break }
      starts.append(next - first)
      now = next
      if failures > 20 { break }
    }

    #expect(starts == [5, 15, 35, 55, 75].map { $0 * minute })
    #expect(failures == 6)
  }

  @Test func aFailureJustBeforeTheHourStillRetries() {
    let now = first + hour - 1

    #expect(BoxStartSchedule.next(failures: 5, firstFailureAt: first, now: now) == now + 20 * minute)
  }

  @Test(arguments: [hour, hour + 1, 2 * hour, 24 * hour])
  func aFailureAnHourOrMoreAfterTheFirstGivesUp(after: Int64) {
    #expect(BoxStartSchedule.next(failures: 6, firstFailureAt: first, now: first + after) == nil)
  }

  /// The hour decides, not the count of failures.
  @Test func anHourGivesUpWhateverTheCountOfFailures() {
    #expect(BoxStartSchedule.next(failures: 2, firstFailureAt: first, now: first + hour) == nil)
  }

  @Test func failuresPastTheFourthStayAt20MinutesWithinTheHour() {
    let now = first + 30 * minute

    #expect(BoxStartSchedule.next(failures: 9, firstFailureAt: first, now: now) == now + 20 * minute)
  }

  /// `sb host connect` resets the schedule, so the failure after it is a first failure again, and its hour starts
  /// then.
  @Test func aResetScheduleStartsAgainAt5MinutesWithANewHour() {
    let reset = first + 3 * hour

    #expect(BoxStartSchedule.next(failures: 6, firstFailureAt: first, now: reset) == nil)
    #expect(BoxStartSchedule.next(failures: 1, firstFailureAt: reset, now: reset) == reset + 5 * minute)
    #expect(
      BoxStartSchedule.next(failures: 5, firstFailureAt: reset, now: reset + 55 * minute)
        == reset + 75 * minute)
  }

  /// The first failure starts the hour, and a later one keeps it.
  @Test func afterFailureCountsTheFailureAndKeepsTheFirstFailuresTime() {
    let firstOne = BoxStartSchedule.afterFailure(failures: 0, firstFailureAt: nil, now: first)
    let secondOne = BoxStartSchedule.afterFailure(failures: 1, firstFailureAt: first, now: first + 5 * minute)

    #expect(firstOne.failures == 1)
    #expect(firstOne.firstFailureAt == first)
    #expect(firstOne.retryAt == first + 5 * minute)
    #expect(secondOne.failures == 2)
    #expect(secondOne.firstFailureAt == first)
    #expect(secondOne.retryAt == first + 15 * minute)
  }

  @Test func afterFailureGivesUpAnHourAfterTheFirstFailure() {
    let after = BoxStartSchedule.afterFailure(failures: 5, firstFailureAt: first, now: first + hour)

    #expect(after.failures == 6)
    #expect(after.retryAt == nil)
  }
}
