# Switchboard

A macOS app that runs 20 to 100 Claude Code sessions at once and shows which ones need you.

Each session is the real `claude` CLI in its own folder or git worktree, under your Claude subscription. Switchboard sorts the sessions by what they need from you, answers their prompts from one place, follows their pull requests, and stops the idle ones so a hundred sessions fit on one Mac.

![The Switchboard window: the rail at the left picks the view, the Inbox lists what needs you, and the detail shows a session's decisions with a recommended answer for each](docs/images/hero.png)

## What it does

### The Inbox: answer sessions without opening a terminal

Every session that needs you gets one item in the Inbox. A permission prompt shows as a card with Allow and Deny. A question from Claude shows its options. When Claude's reply asks you to make several decisions, the Inbox lists them with the answer Claude recommends, and you send all your answers as one message. Before you answer one, you can ask the session about it in the decision's step. Its reply shows under that decision while the session keeps its place in the Inbox, and the session gets your question with a request to answer in text only (see [Decision lists](docs/inbox.md#decision-lists)). ⌘J moves to the next item, and ⌥⌘] and ⌥⌘[ step to the next and previous Inbox session from anywhere.

![A permission card in the Inbox, with the Bash command Claude wants to run and buttons to allow or deny it](docs/images/inbox-permission.png)

See [The Inbox](docs/inbox.md).

### The Board: every pull request from In progress to Merging

The Board puts each session's task in a column: In progress, Waiting, In review, Approved, or Merging. It has a lane per repo or per project. A card says what it waits on, such as a reviewer or CI, and offers the next step, such as Merge, Nudge, or a request to merge main in.

![The Board, with lanes for four repos and cards in the In progress, Waiting, In review, Approved, and Merging columns](docs/images/board.png)

See [Sessions](docs/sessions.md#the-board).

### Project chats and the Manager

Put related sessions in a project, and the project gets a chat: a Claude session that starts, follows, and messages only that project's sessions. The Manager is a conversation that does the same across every session. Both work through `sb`, so they can start sessions, set waits, and report back. A project chat and the Manager can each hold several conversations. The Chats view lists them, and a column beside a project chat lists the project's, where you start, switch between, rename, and delete them. `sb chat <project> --new`, `--ls`, and `--session` do the same for a project chat from a terminal, and `sb rename` renames a conversation. Only the app deletes a conversation.

![The Chats view: the Operator and the conversations in the list, and the Payments project's chat with its own conversations beside Claude's terminal](docs/images/group-chat.png)

See [Projects](docs/projects.md) and [The Manager](docs/manager.md).

### Usage across Claude accounts

The rail's gauge button names the active account and its 5-hour and weekly usage in its tooltip, and opens the account menu. The menu lists every signed-in account with its sessions and limits, and a click makes it the account for new sessions. A session keeps its account until you move it. Codex accounts (`~/.codex` and `~/.codex-*`) are listed too, with the limits that `codex app-server` reports, or those of their newest Codex session when it can't. A Codex account can't become the account for new sessions, so pick it with `sb new --account` or the New Session sheet. `sb account add <name> --agent codex` makes one and prints the command that signs it in.

![The account menu, listing three Claude accounts with their session counts and their 5-hour and weekly usage](docs/images/accounts.png)

See [Accounts](docs/accounts.md).

### Codex sessions

`sb new --account <codex account>` starts a session that runs OpenAI's `codex` CLI on this Mac instead of claude. It shows in `sb ls` like any session, holds a card for each permission request unless auto mode hands the request to Codex's own reviewer, and resumes its thread on its next launch. A Codex session doesn't have plan mode, images, hosts, account moves, the allow extras (`sb allow --auto` and `sb allow --always`), question cards, a resume after a failed login, tool-failure status, slash commands, PR links from its transcript, recognition of claude's own notifications in its prompts, or the empty prompt box check. `sb spawn`, follow-ups, projects, and the app's New Session sheet take Codex accounts too, and the app names a Codex session's agent in its header and hover card. Headless scheduled runs (`sb schedule --headless`), the Manager, and chats run only on Claude accounts. See [Codex sessions](docs/accounts.md#codex-sessions).

### Waits and notes

A wait says what a session is waiting on: CI, a review, a merge, a deploy, another session, or a time. Switchboard resolves most waits on its own and then resumes the session with what happened. Notes and to-dos stay with the session. The session view lists its waits, schedules, notes, artifacts, and links in a panel beside its terminals. At the top of the panel, a brief says what the session's PR is for, what could break, and how to undo it.

<img src="docs/images/session-panel.png" width="240" alt="A session's side panel, with a brief of its PR, a wait on CI, a manual wait, an hourly schedule, a to-do, and a note">

See [Waits, pauses, schedules, and notes](docs/waits-and-notes.md) and [The PR brief](docs/sessions.md#the-pr-brief).

### Live cap and fast switching

`sbd` runs at most 10 `claude` processes at once by default. It stops idle sessions, queues new starts, and resumes a stopped session when you open it, click its terminal, or send it a message. A stopped session costs a few MB instead of 300 to 500. ⌘K searches every session by name, repo, branch, PR, issue, or notes, and ⌘[ and ⌘] go back and forward through the places you went. Press ? when no text field has focus, or choose Help > Keyboard Shortcuts (⌘/), to see the shortcuts for the view you are in.

![The session search panel, matching "search" against session names, repos, and PR titles](docs/images/search.png)

See [Live cap and auto-continue](docs/live-cap.md).

### PostHog self-driving reports

`sbd` can list the self-driving inbox reports that PostHog suggests for the reviewers you pick, and start PostHog's own cloud agent run on one. It reads a PostHog personal API key from the login Keychain and never stores the key anywhere else. To set it up:

1. Open Settings ▸ Self-driving. Create Key… opens PostHog's personal API key page with the Agent CLI preset applied. The key needs Inbox: Write, Task: Write, Project: Read, and Organization member: Read, and you can turn off the preset's other scopes. A new scope can take about 2 minutes to work.
2. Paste the key into the pane's masked field. `sbd` checks it with PostHog, names any missing scope, and saves it to the login Keychain as `switchboard-posthog`. When a working key is already saved, a paste only checks the new key, and Save Key or Return replaces the saved one. From a terminal, `sb self-driving key` checks and saves the key and prompts for it without echo.
3. Pick the project and the reviewers from the lists that the key can read, turn on Show the Self-driving view, and press Save. PostHog suggests reports to people, not teams, so the reviewers are members of your organization. While no reviewer is saved, the pane checks the box for the key's owner, the row marked (you), and Save saves that choice like any other. `sb self-driving setup` prints the same projects and reviewers, and `sb self-driving settings --enable --project 2 --reviewer <UUID> [--reviewer <UUID>]…` saves them, as does `config.json`. This example lists the reports of the people on PostHog's Feature Flags team:

```json
{
  "selfDriving": {
    "enabled": true,
    "projectId": 2,
    "reviewers": [
      "01991b99-37a2-0000-f5df-b09b03210908",
      "0179f65d-1090-0000-2a9c-4e8901b967bb",
      "019dce4e-0071-0000-5b35-24b38f438c98",
      "019b9f73-bcec-0000-ff65-665d224c9274",
      "01921fb4-cb6c-0000-1302-79a5a572c3b0"
    ],
    "tags": ["feature-flags", "cohorts", "realtime-cohorts"]
  }
}
```

Once the feature is on, the rail's Self-driving view (⌘5) lists the reports, highest priority first. Its flags button keeps only the reports with one of the configured tags. Select a report to read its summary, and Run in PostHog starts PostHog's cloud agent on a report that no one has claimed. Each Run makes a new cloud task, so the button turns into Open Run once the task exists. `sb self-driving` lists the reports, `sb self-driving show <id>` prints one, and `sb self-driving refresh` reads the list again. For another PostHog region, set `url` (the MCP endpoint) and `appURL` in the section. `appURL` is the app that links open and the REST API that setup sends the key to, so it must be a PostHog host you trust.

Start Session, beside Run in PostHog, starts a local session on a report that no one has claimed, in the project that its picker names. A report that names no repository offers Start Session in… instead, which asks for the folder. With a shared `hogli` devbox in `hosts`, the button has an arrow whose menu offers Start on Devbox, which starts the session there in the checkout that the devbox's `repos` name. With several devboxes, the menu has a `Start on <host name>` item for each. An item is disabled, with the reason, when `repos` don't have the report's repository. Before `sbd` claims the report, it checks that the devbox runs, that the checkout is there, that the report's branch isn't, and that git can make the branch. If the devbox is stopped, `sbd` starts it and claims nothing, and you start the session again once it runs. With `"autoStart": false` on the host, start the devbox yourself with `sb host connect <host>`. When someone else holds the report, the pane names them and since when, and Take Over… asks before it takes the claim, because PostHog notifies the person who held it. The session then starts where you chose to start it, on this Mac or the devbox. `sb self-driving start <id> [--path <folder>] [--project <project>]` starts a session on this Mac from a terminal. It never uses the devbox, and it never takes a report over: when someone else holds the report, it prints who and fails. `sbd` claims the report in PostHog for you, so teammates see it held by "<your first name>'s Switchboard", and starts the session on a worktree of the report's repository. On this Mac, it finds the checkout in the top-level `repos`, else under `repoRoots`. `--path` picks the folder instead, and it is required when the report names no repository. `sbd` refuses a folder whose remotes don't include the report's repository on github.com. The session starts in manual mode, because PostHog writes reports from collected signals. It launches without `claudeArgs`, and `sbd` refuses a start in a project on a Codex account before it claims the report. `sbd` attaches the session's GitHub PR to the claim and releases the claim when you remove the session. `sb self-driving release <session>` releases the claim and keeps the session. A release that fails is retried, waiting up to 30 minutes between tries, until PostHog releases the claim or says that it is no longer active, and `sb self-driving` says how many claims wait to be released.

## Quick start

On a Mac with macOS 14 or later, Xcode 26 or later, `tmux`, `gh` signed in, and Claude Code signed in:

```
curl -fsSL https://raw.githubusercontent.com/haacked/switchboard/main/bin/bootstrap | bash
```

This clones the repo to `~/dev/haacked/switchboard`, builds the app into `~/Applications`, links `sb` into `~/.local/bin`, starts the `sbd` service, and opens the app. From a checkout, `bin/install` and `bin/start` do the same, and `bin/update` updates to the latest `main`. See [Install](docs/install.md). Sign in with `glab` as well to follow GitLab merge requests.

In the app, press ⌘N, pick a repository, turn on Create a worktree, and give the session its first prompt. Or start one from a terminal:

```
sb new ~/dev/myrepo --worktree --name "Fix the flaky test" --prompt "Fix the flaky test in foo_test.py"
```

The commands people use most:

```
sb ls                        # every session, with its state and why
sb triage                    # what needs you, in the order to go through it
sb send <session> "Yes, push it."
sb focus <session>           # shows the session in the app
sb wait <session> --kind ci  # resume the session when its PR's checks finish
sb note <session> --todo "Tell Alex the fix shipped"
sb rm <session> --worktree   # removes the session and its worktree
```

Most of what the app does also works from `sb`, and every command takes `--json`. A request that answers for you, such as `allow` or `merge`, works only from the app. See [The sb command](docs/cli.md).

## Documentation

- [Install](docs/install.md)
- [Sessions](docs/sessions.md): the window, filters, the Board, messages, deleting, and cleanup
- [The Inbox](docs/inbox.md): triage, session summaries, and decision lists
- [Waits, pauses, schedules, and notes](docs/waits-and-notes.md)
- [The sb command](docs/cli.md)
- [Accounts](docs/accounts.md)
- [The Manager](docs/manager.md)
- [Projects](docs/projects.md): project chats and plan documents
- [Live cap and auto-continue](docs/live-cap.md)
- [Follow-ups, issues, and docket reviews](docs/follow-ups-and-issues.md)
- [sb on a remote host](docs/remote-hosts.md)
- [Extensions](docs/extensions.md): add the tickets or bugs of another tool as a tab, and write or publish an extension
- [Settings](docs/settings.md)
- [Usage metrics](docs/metrics.md): weekly metrics on the Inbox, navigation, and failed opens
- [How it works](docs/how-it-works.md)
- [Develop](docs/develop.md)

**Status:** v0.1, a first version to try. See [Develop](docs/develop.md) for what it covers and where the design plan lives.
