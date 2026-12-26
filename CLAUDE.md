# Switchboard

A macOS app and background service that run many Claude Code sessions and show which ones need the user. See README.md for the user-facing description.

## What to read first

Start from the task's brief or issue and the code it touches. Read more only when one of these applies, and then read only the part you need:

- **You need to know how a feature behaves now:** search the file for its area in `docs/`, such as `docs/inbox.md` or `docs/sessions.md`, with `grep -n <term> docs/<area>.md | cut -c1-200`, then read the lines that match. Don't read a whole file, because some are over 40 KB. `docs/how-it-works.md` is short and covers how `sbd`, `sb`, and the app fit together.
- **The task names a plan:** read that plan. Plans are in `~/dev/haacked/notes/Dev/repositories/haacked/switchboard/plans/`, and finished ones are in `archive/` there.
- **The change alters the architecture or reverses a design decision, or the code and docs don't say why something works as it does:** read the matching section of the design plan, `switchboard.md` in that plans folder. List its sections with `grep -n '^#'`, then read one by its line numbers. Never read the whole file, which is 90 KB.

The design plan is history. It was last updated on 2026-11-12, and its phases are not a to-do list. Where it disagrees with the code or `docs/`, follow the code and `docs/`.

## Names

- **Switchboard:** the app.
- **`sb`:** the CLI.
- **`sbd`:** the background service, a launchd agent.
- **`SB_SESSION_ID`:** the environment variable that each session gets.

## Constraints

- Swift for the app and the service.
- Sessions run the unmodified `claude` CLI under the user's Claude subscription. Never call the Claude API with a subscription login.
- Try a change against a private `sbd` with its own short `SB_HOME`, such as `/tmp/sb-try`. Never test against the user's running `sbd`, whose state is in `~/.sb`.
- This Mac builds with Xcode 27.2 (Swift 6.4), which xcode-select selects. The Command Line Tools alone can't build the app, because the SwiftUI macros in the macOS 27 SDK need a plugin that only Xcode ships. The service, the CLI, and the app bundle build with SwiftPM.

## Building and testing

Build and test only through `bin/build`, `bin/test`, `bin/test-gui`, and `bin/bundle`. Never run bare `swift build`, `swift test`, or `swift run`, because they skip the build queue and overload the machine. Extra arguments pass through to SwiftPM, for example `bin/build --product sb` and `bin/test --filter X`. `bin/fmt` does not compile, so run it directly.

The scripts wait for a machine-wide build slot, so at most `SB_BUILD_SLOTS` builds or test processes (3 by default) share the CPU at once. They also cap each build's compile jobs, which `SB_BUILD_JOBS` sets. `bin/test` prints both values when it starts. Many sessions share this machine, so a wait of several minutes is normal.

Never pass `--shards` or `--force-shards` to `bin/test` locally. Each shard takes its own build slot, so a local sharded run holds several slots at once and makes other sessions wait. Sharding is for CI. `bin/test --shards` prints a warning outside CI.

Always start these scripts with `run_in_background`. The wait for a slot counts toward a foreground Bash call's timeout, which kills the call after 2 minutes by default and 10 at most.

A waiting script prints `waiting for a build slot (N ahead)`. That line means the script is queued, not hung. Don't kill it or start a second copy, because a killed script loses its place in the queue.

## Tests

CI runs in the `swift-test`, `gui-test`, and `linux-integration` jobs. A draft PR runs none of them. Marking a PR ready, and each push to a ready PR, runs the last two `swift-test` parts, which hold the unit tests and MacOnlyTests, unless only Markdown files at the root changed. It also runs `gui-test`, and all of IntegrationTests on Linux in four `linux-integration` jobs, when the changed files can affect them (`bin/lib/ci-jobs`). No PR runs IntegrationTests on macOS. A merge to main starts the Linux jobs and no macOS run. The macOS jobs, IntegrationTests included, run on main twice a day. Don't start a run on main unless the user asks, because it holds all of the account's macOS runners. About 15 sessions share this Mac, so a local full run repeats CI's work and slows the other sessions.

- `SwitchboardCore`, `SwitchboardService`, `sb`, `sbd`, and IntegrationTests must also compile on Linux without warnings. The `linux-build` job checks that on each draft PR that changes them, and the `linux-integration` jobs check it on a ready one. Its log names the call that Linux lacks. Put a replacement in a file named `…+Linux.swift` or behind `#if os(Linux)`, leave the macOS code as it is, and make the Linux code refuse when it can't make a check.
- Before you push, run `bin/test`. With no arguments it runs only the tests that your changes against `origin/main` can affect, and it prints what it picked and why. It never runs all of IntegrationTests, which takes about an hour here, or all of MacOnlyTests. A change to `Sources/` leaves both to CI. A changed helper, stub, or fixture runs the suites that name it, or the smoke suites in `Tests/smoke-suites` when more than 10 files do. A change it can't map, such as `Package.swift` or a `bin/` script, runs the unit tests, the smoke suites, and the integration suites that name the changed path.
- After you mark the PR ready or push to a ready PR, wait for `swift-test`, `gui-test`, and `linux-integration`, then fix what they report in a follow-up commit. The `ci-monitor` step of `/go` does the waiting. A change that breaks CI and gets fixed after the push costs less than an hour-long local run in every session.
- A test that needs macOS, such as its sandbox, the stop of an orphaned process, or the Mac tools that a `bin/` script runs, goes in `Tests/MacOnlyTests`. Every other test that runs `sbd` goes in `Tests/IntegrationTests`. Helpers that both use go in `Tests/IntegrationSupport`, with no `public` and no import (`docs/develop.md`).
- A helper that several unit test targets use goes in `Tests/SwitchboardTestSupport`, marked `public`. A target that uses it lists the library as a dependency in `Package.swift` and re-exports it in one file, as `Tests/SwitchboardCoreTests/TestSupport.swift` does, so its test files need no import.
- A new SwitchboardCore test file goes in the target that matches its area, which `docs/develop.md` lists. Keep each of those seven targets under 2,000 tests, because an edit to one test file rebuilds its whole target's module file. No suite's name may be part of a test target's name, because `--filter` with that suite would then run the whole target. So don't name a suite `InboxTests` or `AgentTests`.
- Run `bin/test --all` only to reproduce a CI failure. A local run never needs the full integration suite.

## Design before adding code

Before you implement a feature or fix, read the code it touches and ask whether the current design makes the change easy. If it doesn't, refactor first, then implement. Examples are a type or view that does two jobs, logic duplicated where the change would add a third copy, a missing abstraction the change would hard-code around, or a long function the change would make longer.

- Refactor only what the change touches or what makes it simpler. Don't clean up unrelated code.
- A refactor doesn't change behavior. Keep the tests passing, and put it in its own commit before the feature commits.
- If the refactor is large enough to review on its own, open it as a separate PR first and build the feature on top.
- In the plan, list the refactors as their own stage before the implementation stages.
- In the PR description, say what you restructured and why the feature needed it.
- In review, treat code that works around a design problem instead of fixing it as a finding.

## PR titles

Write every PR title as a [Conventional Commits](https://www.conventionalcommits.org/) title: `type: summary` or `type(scope): summary`. Add `!` after the type or scope when the change breaks existing behavior, for example `feat!: Rename the sb list command`. The types are `feat`, `fix`, `perf`, `refactor`, `docs`, `test`, `build`, `ci`, and `chore`. The summary starts with a capital letter and an imperative verb, for example `feat: Print the changes since the last update`.

This applies when you open a PR and when you edit its title later. It also applies when the `create-pr` skill suggests a different form. CI's `pr-title` check runs `bin/check-pr-title` on the title and fails the PR when the title breaks this rule. Run it locally to check a title first.

GitHub writes the PR title as the first line of the merge commit's body, and `bin/changelog` prints that line. `bin/update` shows it to the user as a changelog entry, so write a single line that a user can read without opening the PR.

This rule covers PR titles only. Write the commit messages inside a PR the way the commit skill writes them.

## Branch upkeep and merging

Every session in this repo follows the `/go --yolo` workflow. Don't stop to ask about routine branch upkeep.

- When the PR conflicts with main or falls behind it, merge `origin/main` into the branch, resolve the conflicts, run the tests, push, and continue. Don't ask first.
- Never rebase a pushed branch, and never force-push.
- When `/go` is done, its merge gate passed, and CI is green, merge with `gh pr merge <n> --merge --match-head-commit <sha>`, where `<sha>` is the head commit that CI passed on. Never use `--admin` or `--auto`.
- If the merge gate or the merge command refuses, say so in one line and stop. Don't try another way to merge. The Manager merges finished Switchboard PRs.
