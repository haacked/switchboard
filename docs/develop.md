# Develop

**Status:** v0.1, a first version to try. It runs sessions, shows which need you, stops idle ones, keeps follow-ups that haven't started, and tracks each session's GitHub pull request or GitLab merge request, and a GitHub PR's Depot CI run. Waits on a time, another session, a PR's checks, reviews, approval, or merge, or a PostHog deploy resolve themselves. Messages can carry dropped or pasted images. It puts sessions in projects, sends one message to a project, and reads and updates plan documents attached to a project, with model-written status updates that wait for your approval. Each project can have a chat, a Claude session that manages only that project's sessions. The design plan is in `~/dev/haacked/notes/Dev/repositories/haacked/switchboard/plans/switchboard.md`, and v0.1's scope is in `plans/v0.1-app.md` next to it.

```
bin/build           # swift build with bin/test's flags; extra arguments go to swift build
bin/test            # the tests that the files changed against origin/main can affect, and never all of IntegrationTests, which CI runs once the PR is ready for review, when the change can affect it; builds only the test bundles that hold them, and prints what it picked and why
bin/test --all      # every unit test, and integration tests that run a private sbd against a stub claude; only for reproducing a CI failure
bin/test --claude   # also the tests that run the installed claude with Haiku, in about 4 minutes
bin/test-gui        # runs the app in a hidden window, checks the bytes its terminal sends and a file drop on it, that sessions survive an app relaunch, message drafts, and drops on the Inbox message field; needs a logged-in Mac session
bin/test-gui drops  # runs only the named checks: terminal, relaunch, drafts, drops
bin/measure         # starts 25 and then 50 stub sessions on a private sbd and prints memory and `sb ls` times
bin/measure --running  # prints the memory of the sbd that runs now, with its real claude processes; starts and stops nothing
bin/fmt             # formats Sources, Tests and Package.swift with swift format; --check lists files that differ and exits 1
bin/bundle          # build/Switchboard.app
bin/icon            # re-renders assets/icon/AppIcon.icns from AppIcon.svg after you edit it; needs rsvg-convert
bin/screenshots     # redraws the README's images in docs/images from made-up sessions, in a hidden window; `bin/screenshots board` draws one
```

To see a view change, build only the app and draw one image from the build you just made: `bin/build --product Switchboard && bin/screenshots --bin "$(swift build --show-bin-path)" --out .notes/shots board`. After an edit to one view file, the build takes about 8 s and `bin/screenshots` takes about 12 s, 6 s of which is the app's delay before it draws. The PNG lands in `.notes/shots/board.png`. Without `--out`, the script overwrites the README's image in `docs/images`. Name a different image to see another screen: `hero`, `inbox-permission`, `board`, `group-chat`, `accounts`, `session-panel`, or `search`. Plain `bin/screenshots board` also builds `sbd` and `sb`, which a view edit does not change. To put the app into another state, launch the built `Switchboard` with the `SB_*` hooks that `Sources/SwitchboardApp/Snapshot.swift` lists, such as `SB_SNAPSHOT=<png>` and `SB_SELECT=<session id>`. The recipe rebuilds only the app, but `--bin` also runs the `sbd` and `sb` in that folder, and it stops with `no sbd in …` when they are missing. After a Core or Service edit, or in a worktree that has not built `sbd` and `sb` yet, run plain `bin/screenshots --out .notes/shots board`, because `sbd` links Service and Core and `sb` links Core. Run `bin/test` only to check behavior, because it builds the test bundles too.

`bin/test` builds only the test bundles that its selection names, each in its own `swift build --product <bundle>`, and then runs with `--skip-build`. A bundle that it does not build keeps its last build, so every `--filter` names only a target whose bundle it just built. The selection already names every test target that depends on a changed target, so a Core source edit builds the Core, Service, and App test bundles and leaves IntegrationTests to CI. An edit to one Core test file builds only `SwitchboardCoreTests`. `swift test --skip-build` fails when any test target's bundle is missing, so `bin/test` builds every bundle when a test target has no bundle of its own in the build folder. That happens on the first run in a new worktree, and on every run with Swift before 6.4, whose native build system makes one bundle for all test targets. `bin/test --all` builds every bundle. Each part of CI's `swift-test` job sets `SB_TEST_TARGETS` (`use_part_targets` in `bin/lib/swift-testing.sh`), and `Package.swift` then leaves out the test targets that the part does not run.

CI's `Test` workflow runs on GitHub's macOS runners, which few jobs can use at once, so `bin/lib/ci-jobs` starts only the jobs that a change can affect. A draft PR runs none, and a change whose only files are Markdown files at the repository root runs none. Otherwise, marking a PR ready, and each push to a ready PR, runs the last `swift-test` part, which builds every target but IntegrationTests, fails on a warning, and runs the test targets it builds. The `swift-test` parts before it build and run IntegrationTests and no other test target, and they run unless every changed file is a Swift file of a target that IntegrationTests neither depends on nor reads. `gui-test` runs unless every changed file is a Swift file of a test target that neither `bin/test-gui` nor a file in `bin/lib` names, and it always runs when `bin/test-gui` builds the tests. Any other file outside every target runs every job. The `changes` job's log says why each file runs what it runs.

A merge to main starts no run. The `Test` workflow runs every job on main twice a day, and skips them when a scheduled or manual run already passed at main's latest commit. When a scheduled run fails, it opens an issue named "The scheduled test run fails on main" and assigns it to the repository's owner, or comments on that issue when it is still open. To test main sooner, such as after a batch of merges that didn't wait for their checks, start a run with `gh workflow run test.yml --ref main`. It uses all of the account's macOS runners for about an hour.

`bin/test --filter <pattern>` also builds only the bundles that can hold a matching test, then runs with `--skip-build` and a `--skip` for each bundle it did not build. A pattern that starts with `^<target>\.`, holds after that only names, `/`, `\.`, `|`, and parentheses, and has no `|` outside parentheses, such as the patterns that `bin/test` prints, builds that target's bundle. A bare name such as `AgoTests` builds each test target whose name, file paths, or source text contain it, so `bin/test --filter AgoTests` builds only `SwitchboardCoreTests`. Any other pattern, filters that every bundle could match, and any argument besides `--filter` run plain `swift test`, which builds every bundle in one build.

`bin/build`, `bin/test`, `bin/bundle`, and the builds in `bin/test-gui`, `bin/measure`, and `bin/shard-weights` wait for a machine-wide build slot (`bin/lib/build-slot`), so many worktrees can build without overloading the CPU. At most 3 hold a slot at once, and the rest wait in the order they arrived and print `waiting for a build slot (N ahead)`. `bin/test` holds one slot for its build and its tests. `bin/test --shards N` takes one slot for its build and one for each shard, so each `swift test` process that runs tests counts against the limit. Sharding is for CI, and `bin/test --shards N` prints a warning when `CI` is not `true`, unless `--force-shards` follows the count. `bin/test` prints the slot and job limits in effect when it starts. A slot frees when its holder exits, even from `kill -9`. Each compiling `swift build` and `swift test` runs with `--jobs 4`, or the CPU count when that is lower (`bin/lib/swiftpm`). `SB_BUILD_SLOTS` sets the slot count, and `0` turns the queue off. `SB_BUILD_JOBS` sets the job count, and `0` lets SwiftPM start one job per core. `SB_BUILD_SLOTS_DIR` moves the queue's folder from `~/Library/Caches/Switchboard/build-slots`. That folder must hold only the queue's files, because the helper deletes its own stale temp files there and overwrites its `mutex` and `counter` files.

Integration suites declare `.blocking(timeLimit:)` in place of `.timeLimit`. Each test waits for a free slot without holding a thread, and its time limit starts once it has the slot. One test process runs 4 such tests at once, or one fewer than there are CPUs when that is lower. `SB_TEST_SLOTS` sets another count, and a count above one fewer than the CPUs counts as that, which keeps one of Swift's pool threads free for async tests. The count applies to each test process, so `bin/test --shards N` runs up to N times as many at once. A test that starts a private `sbd` in a suite without the trait records an issue. App tests build `BoardModel` with `offlineModel()`, whose client finds no `sbd`, so a test never reads the sessions of the `sbd` you run.

## Prompts

The text that a model reads as a prompt or a guide lives in `prompts/<name>.md`, not in Swift: the Manager guide and the operator's role (`manager-guide.md`, `operator.md`), the project chat guide, the triage card format that `sb summary help` prints, and the system prompts of the summarizer, the skill classifier, the merge brief, the quick ask, the reply explanation, the top-up pick, the operator's judge, the session namer, plan updates, and the Slack thread poll's thread read and user id lookup (`slack-threads.md`, `slack-self.md`), and the Slack answer judge (`slack-judge.md`). The `Prompt` enum in `Sources/SwitchboardCore/Prompts.swift` lists them. Each file is the exact text, minus the newline that ends the file. `{{key}}` marks a value that code fills, such as a length limit or the text of `ChildQuestions.guidance`. `Prompt.values` says which keys a file must name. A file that names another key, or leaves one out, stops sbd with an error that names the file. The `ReviewPrompt` enum lists the `review-*.md` templates of the messages that the review options send, which sbd fills each time it sends one. Each one says which keys a file may name and which it must name, and a shipped file that breaks those rules stops sbd too. A user may override these templates (see [Review prompts](settings.md#review-prompts)). A bad override doesn't stop sbd: sbd logs it and sends the shipped text.

To change a prompt, edit the file and restart sbd. Nothing recompiles. Where sbd looks, in this order:

- `SB_PROMPTS_DIR`, when it is set.
- `Contents/Resources/Prompts` of the Switchboard app that holds the sbd. `bin/bundle` copies `prompts/` there and ends by running `sbd --check-prompts` on the bundle, so a bundle without its prompts fails to build. `bin/install` and `bin/update` ship the bundle, so an installed sbd reads the copy in the installed app. To change an installed prompt, run `bin/install`.
- `prompts/` in the checkout that compiled the sbd, for an sbd that SwiftPM built. Run the checkout's sbd, such as `.build/debug/sbd --home /tmp/sb-try`, edit a file, and restart it.

A missing or unreadable file stops sbd at start with an error in `sbd.log` and no fallback. A copy of the text compiled into the binary would give a stale prompt after a broken install, and nobody would see it. The tests read the same files through `Prompts.text`, so a test cannot pass against a copy.

The app draws its terminals with SwiftTerm.

`bin/test-gui` runs the app's `TerminalSelfTest` (`SB_TERMINAL_TEST`) against a private `sbd` whose `claude` is `Tests/GUI/received-bytes-stub`, a stand-in that shows every byte it receives. The test sends keys, a paste, a scroll, and a resize to the Claude pane, and then compares the bytes that `sb screen` shows with the expected ones. It then launches the app again with `SB_TERMINAL_DROP_TEST`, which checks that AppKit's drag hit test picks `PaddedTerminalView` in the Claude pane's side margin, over its copy button when one shows, and on the shell pane, and drops two image files whose names need escapes on the Claude pane. The check then compares the stand-in's new bytes with one bracketed paste of the files' escaped paths. It opens a real window that it hides, so it needs a logged-in macOS session with a display, and it refuses to run from an SSH or background session (`SB_GUI_ANY_SESSION=1` tries anyway). It uses a short `SB_HOME` under `/tmp`, because a Unix socket path cannot exceed 103 bytes, and ends the app, `sbd`, tmux, and the stand-in and deletes the folder when it exits, even when it fails. It leaves the app's log, the final screen, and the pane PNGs in `.build/gui-test/terminal`, and after any failure also the `sbd` log in `.build/gui-test/sbd.log`. Before it sends keys, the self test waits up to 180 s until the session reports a tmux client on its Claude pane, the window holds a terminal view, and `bin/test-gui` has seen the stand-in take the app's size. It then checks that a session keeps running when the app quits or is killed. It types into the stand-in and the session's shell, quits the app (`SB_QUIT_FILE`, which makes the app quit as ⌘Q does), and compares the session record, both panes' pids, and the stand-in's screen before and after, with the app gone and again once a new app has attached. It then does the same after `kill -KILL` of the app, and checks that the shell is the same process. Last, through the app's `ShellSelfTest` (`SB_SHELL_TEST`), it closes the shell of the Manager, a work session, an Inbox item, and a chat with the pane's close button, `exit`, Ctrl-D, and the Session menu. It checks that the shell stays closed after a relaunch and a switch to another session, and that the Claude terminal keeps its tmux client throughout. It also sends ⇧⌘], ⇧⌘[, ⌘L, ⌘T, ⌘[, ⌘], ⌘Y, and ⌘K to the menu bar as a US keyboard types them, and checks that each reaches its menu item. It checks that File holds New Loop…, that View holds the Show items and Filter Sessions…, that Go holds Back, Forward, Show Recent Places, Next Needing You, Next and Previous Session, Next and Previous Inbox Item, Open Operator, Open Manager, Search Sessions…, Ask Switchboard…, and both Move Focus items, and that the Session menu holds none of them, holds Stop Claude, and holds no Message Claude. Then it selects two sessions, posts presses of mouse buttons 4 and 5 to the app, and checks that they go back and forward between them. After that it runs the app's `DropSelfTest` (`SB_DROP_TEST`) on the Inbox message field. A script can't move the mouse without the Accessibility permission, so the test calls the drag-destination methods of the view that AppKit's own drag hit test picks under the message field, with file URLs on a pasteboard of its own. It drops sets of images, a text file, and a folder, with the field unfocused and focused, drags text and a link, pastes several images, and clicks Send. It checks the chips, the errors, and the copies that sbd made, and leaves `chips.png`, a picture of 20 chips, in `.build/gui-test/drops`. The shortcuts check walks the menu bar and checks that each item with a key has the key of the `AppShortcut` entry that names it, and that each menu entry in `AppShortcut` has an item. It then posts ? to the Inbox and to the overlay's sheet, and checks that the shortcuts overlay opens and closes, and that Help > Keyboard Shortcuts opens and closes it too. `AppShortcut` in `Sources/SwitchboardApp/AppShortcut.swift` lists every keyboard shortcut, and the menus, buttons, help tags, and the overlay read it. `AppShortcutTests` fails when a source file binds a key with a raw `keyboardShortcut` call or spells a shortcut glyph by hand, so a new shortcut goes into that list. CI's `gui-test` job runs every check but drops (`SB_GUI_SKIP=drops`).

`SB_ORG_FILTER=posthog,(local)` starts the app with that org filter, `SB_GROUP_FILTER=<project id>,(ungrouped)` starts it with that project filter, and `SB_ORGS=open` opens the filter's menu once `sbd` lists the sessions. None of them saves a filter. `SB_HISTORY=board,<id>,inbox` goes to each place in turn once `sbd` lists the sessions, so each one adds to the Back history. `SB_HISTORY_BACK=<n>` then goes back n times, and `SB_HISTORY_MENU=open` then opens Recent Places. A launch that sets `SB_SNAPSHOT`, `SB_TERMINAL_TEST`, `SB_TERMINAL_DROP_TEST`, `SB_DRAFT_TEST`, `SB_SHELL_TEST`, `SB_DROP_TEST`, or `SB_QUIT_FILE` runs the app in the background, and every launch in `bin/test-gui` sets one of them. The app then has no Dock icon and never becomes the active app. Its windows and sheets are fully transparent, and clicks pass through them to the windows below. A test run therefore never takes your keyboard focus or covers your windows. AppKit still lays out and draws the windows at their usual size, so the checks and the PNGs match those of a visible run, except that `pane-preedit.png` draws the marked text on row 2 instead of the cursor row. The test app's menu bar item still appears while it runs. To watch a run, for example to debug a failing check, set `SB_TEST_VISIBLE=1`: `SB_TEST_VISIBLE=1 bin/test-gui` shows the window and brings the app to the front, as a normal launch does.

`bin/measure 10 25 100` measures each count in turn. It builds `sb` and `sbd` in release mode, runs the panes in your login shell, and reports the memory of `sbd`, of the terminals, and of the stub claudes, with the median of 5 runs of `sb ls` and `sb ls --json`. sbd's live cap limits how many stubs run: `--cap N` sets it, and sbd's default applies otherwise. The stub stands in for claude, so the numbers leave out claude's own memory.

`bin/measure --running` measures the `sbd` at `SB_HOME` (`~/.sb` by default) as it runs, through the `sb` on your `PATH` or the one in `SB_BIN_DIR`. It prints the session count, the live claude processes, and the memory of five groups: `sbd`, the terminals and shared MCP servers, the live claude processes, the processes that claude started (tools and hooks), and the app. `--json` prints the same as JSON.

Both modes report physical footprint, which is the number Activity Monitor shows, and the sum of resident sizes beside it. Each claude process maps about 230 MB of its binary, and those pages are in memory once however many processes map them. A sum of resident sizes counts them once per process, so it overstates the total by about 230 MB for each live claude after the first.

`MeasureTests` in `bin/test` checks that `sb ls` answers in under 1 s with 25 sessions, and skips the timing when the load average is above the core count. `MeasureRunningTests` checks `bin/measure --running --json` on a private `sbd`.

The stub plays the hook payloads that `bin/test --claude` records in `Tests/IntegrationTests/Fixtures/claude/`. After a Claude Code update, run `bin/test --claude` and read `git diff` on that folder to see what the new version sends.

`spikes/phase0/` holds the Phase 0 tests that measured the Claude Code and GitHub behaviors this relies on.

`SwitchboardCore/Deploys.swift` reads PostHog's deploy signals: the deploy comment on PostHog/posthog PRs, the PostHog/charts state files, and the charts deploy runs' sync jobs. `SwitchboardCore/DeployWaits.swift` turns them into a deploy wait's outcome, and `GitHubPoller+Deploys.swift` makes the REST calls.

## Work items from a fixture

A work item source lists tickets, issues, or findings from an outside tool, and every source answers the same requests (`Sources/SwitchboardService/WorkItemSource.swift`). The source `fixture` reads a JSON file, for tests and for work on the app. Every other source is an [extension](#work-items-from-an-extension). Name the file in `config.json` and restart sbd:

```json
{"extensions": {"fixture": "~/items.json"}}
```

```json
{
  "views": [{"id": "open", "title": "Open"}, {"id": "mine", "title": "Mine"}],
  "actions": [{"id": "snooze", "title": "Snooze", "confirm": "Snooze this item?"}],
  "items": [
    {
      "id": "SEC-12", "title": "Rotate the key", "url": "https://example.com/SEC-12", "repo": "acme/ledger",
      "views": ["open", "mine"], "body": "The key is 400 days old.", "fields": [{"label": "Team", "value": "Infra"}]
    }
  ]
}
```

An item needs only an `id` and a `title`. An item without `views` is in every view, and a file without `views` has one view, `all`. The first view is the default, and `sb items` counts its items. An item that names a view the file doesn't have makes the whole file fail. An item with a `holder`, such as `{"name": "Ana", "isYou": false}`, can't start. An item without a `repo` starts only when the request names a folder. Items go by `rank`, the lower first, then the ones without a `rank`. Items with the same rank, or with none, keep the file's order. The app shows each source as a tab after the built-in ones, and a tab groups its items by `section`. The sections go in the order of their first items, and the items without a `section` come last, whatever their rank. `sb items` lists the sources, `sb items fixture --view mine` lists a view, `--refresh` reads the file again, and `sb items show fixture SEC-12` shows one item.

sbd takes a start, an action, or a release only from the Switchboard app, so `sb items start` from a terminal is refused. A fixture action changes nothing and answers with the action and the item's id. A release of a fixture's session always fails, because the fixture has no tracker and so nothing to release. A session on a remote host can list the items and show an item that a view lists. sbd refuses to show it any other item, because sbd reads items with this Mac's login.

A start makes a worktree on `<branchPrefix><source>-<id>-<title>` and a session in manual mode. Its first prompt names the item's id and URL, then adds the preset's text, which holds the title and the body only where the preset names `{title}` and `{body}`. An item without a URL gets both either way, because the session has nowhere else to read them. Each of these values is inside tags that the prompt marks as data. An item has one session at a time. A paused, stopped, or done session still counts, so remove the session and its branch to start the item again. sbd refuses a start under a Codex account, because sbd can't be sure that Codex would ask before it acts. Like every session in manual mode, an item's session launches without the `claudeArgs` of `config.json`, because an option there can turn the permission checks off. It also refuses a start whose first prompt is over 512 KiB, which a long body reaches only under a preset that names `{body}` several times.

## Work items from an extension

An extension is a JSON manifest that maps the tools of one MCP server to a source of work items. sbd makes every call itself, and calls only the tools that the manifest names, only on its server. `sb ext add ./tickets.json` installs one, prints what it can do, and asks for your approval. The source then shows as a tab, and in `sb items`.

```json
{
  "schema": 1,
  "id": "acme.tickets",
  "name": "Tickets",
  "version": "1.0.0",
  "icon": "ticket",
  "server": {
    "transport": "http", "url": "https://tickets.example.com/mcp", "auth": "apiKey",
    "apiKey": {"header": "Authorization", "prefix": "Bearer ", "setting": "token"}
  },
  "settings": [
    {"key": "token", "label": "API key", "type": "secret"},
    {"key": "team", "label": "Team", "type": "string", "optional": true}
  ],
  "list": {
    "tool": "list_tickets", "rows": "$.tickets", "total": "$.count", "pollSeconds": 600,
    "paging": {"offset": "skip", "limit": "take", "pageSize": 50},
    "views": [
      {"id": "open", "title": "Open", "args": {"phase": "open"}},
      {"id": "team", "title": "My team", "args": {"teams": ["{setting.team}"]}, "needs": ["team"]}
    ]
  },
  "item": {
    "id": "$.key", "title": "$.name", "url": "$.link", "repo": "$.repository", "status": "$.phase",
    "caption": ["$.team"],
    "badges": [{"value": "$.urgency", "tones": {"high": "critical", "low": "info"}}],
    "rank": {"value": "$.urgency", "order": ["high", "low"]},
    "section": {"value": "$.phase", "titles": {"OPEN": "Open"}}
  },
  "detail": {
    "tool": "read_ticket", "args": {"key": "{item.id}"}, "body": "$.notes",
    "fields": [{"label": "Team", "value": "$.team"}],
    "holder": {"name": "$.owner", "when": {"path": "$.phase", "equals": "TAKEN"}}
  },
  "start": {"branch": "{item.id}-{item.slug}", "prompt": "Fix ticket {item.id}.\n\n{title}\n\n{body}"},
  "actions": [{"id": "close", "title": "Close", "confirm": "Close it?", "tool": "close_ticket", "args": {"key": "{item.id}"}}],
  "link": {
    "start": [{"tool": "take_ticket", "args": {"key": "{item.id}", "note": "Switchboard: {session.name}"}}],
    "startToken": "$.claim.id",
    "takeover": [{"tool": "take_over_ticket", "args": {"key": "{item.id}"}}],
    "pullRequest": [{"tool": "add_ticket_link", "args": {"key": "{item.id}", "url": "{pr.url}"}}],
    "endWithPullRequest": [{"tool": "set_ticket_phase", "args": {"key": "{item.id}", "phase": "REVIEW"}}],
    "endMerged": [{"tool": "close_ticket", "args": {"key": "{item.id}"}}],
    "endWithoutPullRequest": [{"tool": "drop_ticket", "args": {"key": "{item.id}", "claim": "{link.token}"}}]
  }
}
```

- **Keys:** `description`, `icon`, `settings`, `detail`, `start`, `actions`, and `link` are optional. sbd refuses a manifest with a key that it doesn't know. `list` needs only `tool`, `rows`, and `views`, `item` needs only `id` and `title`, and `detail` needs only `tool`. `list.args` holds arguments for every view, and a view's own `args` win over them. `item` also takes `createdAt` and `updatedAt`, and `holder` also takes `since`. A tone is `neutral`, `info`, `warning`, `critical`, or `good`, and a value without one is `neutral`. Sign-in in the browser and stdio servers aren't supported yet.
- **`id`:** lowercase letters, digits, dots, and hyphens. It starts with a letter and has at least one dot.
- **`server`:** the URL is `https`. `http://127.0.0.1` passes only while config.json sets `extensions.allowLoopback`. `auth` is `none` or `apiKey`.
- **Paths:** `$`, then `.name` or `[index]` steps. A path in `item` starts at one row, and a path in `detail` starts at the tool's answer. A path in `item` has to end at text, a number, or a boolean. sbd drops a row without an `id`, a `url` that isn't `https`, and a `repo` that isn't `owner/name`. A row without a title shows its id. The paths of `item` also read the detail's answer, and the row fills what they don't find there. An answer with the id of another item is an error.
- **Placeholders:** `{setting.<key>}` works in every tool's `args` and in the prompt when the setting is required. An optional setting works only in the `args` of a view that lists it in `needs`. The API key works in no placeholder. `{item.id}`, `{item.slug}`, `{item.url}`, and `{item.repo}` work in the `args` of `detail` and `actions`, and in `start`. The prompt also takes `{title}`, `{url}`, and `{body}`. sbd puts each item value in the prompt inside tags that mark it as data, except `{item.slug}` and `{item.repo}`, which hold only characters that sbd allows. When an item lacks a value that the `args` of `detail` or an action name, the call fails and sends nothing. If the call is `detail`, the item can't start either. In `start`, a missing URL or repo becomes empty text. The table under [What the tracker hears about a session](#what-the-tracker-hears-about-a-session) lists the placeholders of `link`.
- **`start`:** sbd writes the `branch` text as lowercase letters, digits, and dashes, at most 80 characters, after `branchPrefix`. It puts the extension's id in front of text that starts with a digit. Without `branch`, the branch is named as for a fixture's item. `prompt` replaces the default preset, and a preset that you pick in the app replaces `prompt`.
- **Settings:** `sb ext set acme.tickets team=infra` sets one, and `sb ext set acme.tickets token` reads the API key from stdin. The key is in the login Keychain as `switchboard-ext-<id>`, for the server's origin only, so a manifest that moves to another server needs the key again. A view with `needs` shows once those settings have a value.
- **Reading:** sbd reads every view at once, with 30 seconds for each, up to 1,000 items a view. With `paging`, it sends the number of rows that it has read as the `offset` argument and the page's size as the `limit` argument, so a server that takes page numbers or cursors doesn't work. It stops at `total` rows, at an empty page, or, without `total`, at a short page. Without `paging`, it makes one call for each view. A list that ends before `total` says that it shows only the first items. sbd answers from a cache in `~/.sb/extensions/<id>/items.json`, and reads again in the background when a tab or a command asks for items older than `pollSeconds`, which is 60 to 86,400 and 600 by default. After a failed read it waits twice as long each time, up to 30 minutes, or `pollSeconds` when that is longer.
- **Approval:** it covers the server's URL, the sign-in, each tool with its arguments, the views' ids, the actions' titles and whether they ask first, the start's prompt, and everything that `link` can do: which calls it makes for each event, `startToken`, where the values in those calls come from, and what sbd compares before it gives an item back. sbd refuses a manifest whose tools, arguments, or prompt hold an invisible character, because you couldn't see it when you approve. Adding the file again replaces the manifest. When the new one asks for something else, sbd makes no call until you approve it.

Only the app can run an action, a start, or a release, as for the fixture. sbd refuses `sb ext` inside a session, except to list the extensions.

### What the tracker hears about a session

`link` says which tools sbd calls when a session starts on an item, gets a PR, and ends. Without `link`, the tracker hears nothing. `link` needs at least one event, and each event holds 1 to 5 calls, which sbd makes in order. `startToken` and `endWithoutPullRequest` need `start` or `takeover`.

| Event | When sbd makes the calls |
| --- | --- |
| `start` | Before it makes the session. When the first call fails, no session starts. When a later one fails, sbd gives the item back. |
| `takeover` | In place of `start`, when you choose Take Over… on an item that someone holds. Without it, a takeover makes the calls of `start`. Take Over… needs `detail.holder`. |
| `pullRequest` | Once for each PR on github.com that sbd sees on the session. sbd never sends the URL of a PR anywhere else. |
| `endWithPullRequest` | At the end of a session with a PR, also one that was closed without a merge. |
| `endMerged` | At the end of a session whose PR has merged. Without it, sbd makes the calls of `endWithPullRequest`. |
| `endWithoutPullRequest` | At the end of a session without a PR that sbd saw, and when a start fails after it took the item. It gives the item back, so it needs `detail.holder`. |

A session's work on the item ends when you remove the session, or when you choose Release the Item in its menu, which keeps the session. Done and Pause end nothing. sbd sends a PR that it hasn't sent yet before the calls of the end. A PR that merges after the end changes nothing in the tracker. When the PR isn't on github.com and a call of the end names `{pr.url}`, sbd makes no call and the item stays as it is.

| Placeholder in `link` | Where it works |
| --- | --- |
| `{item.id}`, `{item.slug}`, `{item.url}`, `{item.repo}` | Every event |
| `{setting.<key>}` of a required setting | Every event |
| `{session.name}`, `{session.branch}` | Every event. They are the name and the branch that the session started with. |
| `{session.id}`, `{pr.url}` | `pullRequest`, `endWithPullRequest`, and `endMerged` |
| `{link.token}` | `pullRequest` and the three ends, when the manifest has `startToken`. It is the value at that path in the first answer of `start` or `takeover`. |

sbd keeps the values from the start, so a setting that you change later doesn't change an open link. An item that lacks a value that any event names, such as a URL, can't start.

- **Giving an item back:** when the manifest has `endWithoutPullRequest`, sbd reads the item with `detail` after each call of a start that worked, and remembers its holder and its status. Before the first call of `endWithoutPullRequest`, it reads the item again and goes on only when it reads the same, because the calls would otherwise undo what someone else did. When the item reads differently, or sbd can't tell, sbd leaves it as it is and writes why to its log. Release the Item then says so too. Without `endWithoutPullRequest`, sbd gives nothing back.
- **Retries:** a call of `pullRequest` or of an end that fails waits 30 seconds, then twice as long each time, up to 30 minutes. sbd tries an end until it works or you remove the extension, and goes on after the calls that worked. A call whose answer got lost, as after a timeout, can run twice, so use tools that can. If the server refuses the second try, sbd counts the first one as done. A PR that the server refuses at the end of a session doesn't stop the end. When the first call of a start times out, sbd can't know whether it ran, so it starts no session, sends no end, and asks you to check the item.
- **When a link waits:** sbd makes no call while the extension is off, unapproved, or unreadable, while it lacks its key or a setting, and while its URL isn't the one that the item was started at. It tries again after each change of the extension, and every 5 minutes. While the extension is on, its tab and `sb items` count the items that wait for their end calls. A session that still runs isn't counted, also while a call of `pullRequest` waits for its next try. Such an item can't start again until its link has ended. A link whose extension has new calls ends with the new ones, once you approve them. An end that was partly done begins again when its calls changed, except that sbd leaves an item as it is when it was partly given back and now reads differently.
- **Removing the extension:** `sb ext rm` forgets its links, says how many, and leaves their items as they are in the tracker.
