# The sb command

sbd takes a request that answers for you, such as `allow`, `merge`, `note --resolve`, `rm --resolve`, or a `choose` that answers a card or a report, merges, or requests a review, only from the Switchboard app. `sb` in a session sends as that session's Claude. `sb` anywhere else, your terminal included, sends as a Claude whose session sbd can't tell, so sbd refuses those requests from `sb`. A session's `sb ack` can acknowledge another session's item but not its own, and sbd refuses `sb ack` from `sb` outside the sessions. Most of what the app does also works from `sb`, and every command takes `--json`:

```
sb new ~/dev/myrepo --branch haacked/fix-thing --prompt "Fix the flaky test in foo_test.py"
sb new ~/dev/myrepo --branch haacked/fix-thing --base HEAD   # starts a new branch without asking the remote for it
sb new ~/dev/myrepo --worktree --name "Fix the flaky test"   # names the branch itself
sb new ~/dev/myrepo --worktree --prompt "Fix the login redirect"  # a model renames it, e.g. to fix-login-redirect, once it answers
sb new '~/dev/myrepo' --host devbox --branch haacked/fix-thing  # runs it on the remote host devbox of config.json; the quotes keep ~ for the host
sb new '~/dev/myrepo' --host devbox --branch haacked/fix-thing --request-id <id>  # tries a failed start again without making a second session; the failed sb new prints the id
sb new '~/posthog' --host boxes --branch haacked/fix-thing --prompt "Fix it."  # on a perSession hogli host, creates the session's own devbox and returns at once; the folder is a value of the host's repos as typed
sb spawn --repo PostHog/posthog --branch haacked/flag-cache --prompt "Cache flag lookups."
sb spawn --repo PostHog/posthog --host devbox --branch haacked/flag-cache --prompt "Cache flag lookups."  # on devbox, in a worktree of the checkout that devbox's repos name
sb spawn --repo PostHog/posthog --branch haacked/flag-cache --prompt "Cache flag lookups." --host local  # inside a session on a remote host: starts nothing, and asks you in the app for a session on this Mac; see remote-hosts.md
sb spawn --pending 42 --timeout 0   # inside that session: your decision on its request
sb new ~/dev/myrepo --worktree --name "Rework the cache" --plan-mode   # plans first, edits after you approve
sb ls
sb ls --brief                # one line per session: id, name, state, reason, PR, open waits, and url
sb get <session> --brief --json  # the same fields as JSON, in a few hundred bytes
sb brief <session>           # the model's brief of the session's PR: what it is for, what could break, and how to undo it
sb send <session> "Yes, push it."
sb send <session> --image ~/Desktop/shot.png "What is wrong on this page?"
sb attach <session>          # this terminal shows the Claude pane; --shell for the shell
sb focus <session>           # shows the session in the app, launching the app if needed
sb shell <session> --close     # ends the shell pane; --open starts it again
sb wait <session> Alex said he would reply tomorrow
sb wait <session> --kind date --until 2h --note "check the dashboard"
sb wait <session> --kind session --target flag-cache
sb wait <session> --clear
sb schedule <session> --every 30m "Run the Waiting audit"
sb schedule Operator --every 30m --topup --project Infra --repo owner/name --target 5 --template-file template.md --rubric-file rubric.md
sb schedule ls                # the schedules, the next due first; ls <session> for one session's
sb schedule pause|resume|rm <id>
sb schedule <session> --every 1h --timeout 5m --script 'git fetch --prune'   # runs a shell command; see Script schedules
sb schedule <session> --every 1h --headless --model haiku "Check CI"   # its own claude -p turn; see Headless schedules
sb schedule edit <id> --every 1h "Run the Waiting audit"   # change the interval, the prompt, or both
sb schedule edit <id> --timeout 2m 'git fetch'   # a script's timeout and command
sb schedule edit <id> --model ''   # a headless schedule's model goes back to the session's; --account '' does the same
sb schedule run <id>          # run it now, or once its session is free
sb schedule log <id> --run 2  # a headless or script run's output: the newest without --run, 2 for the one before
sb schedule --pending 42 --timeout 0   # the decision on a script that a session proposed; see Script schedules
sb note <session> Stacked on #1190
sb note <session> --todo Tell Alex in #flags that the fix shipped
sb note <session> --resolve <id>   # resolves a to-do; only you can
sb note --resolved            # the resolved to-dos, newest first; --limit N (default 50)
sb link add <session> https://example.com/rfc --title "Flag RFC"   # any http or https link; only a session adds one, and only to itself
sb link rm <session> <id>    # a session deletes a link that Claude added on itself; only the app removes a link you added or hides one that sbd found
sb issue <session> 174       # sets the issue that the tile shows; also owner/name#174 or an issue URL
sb issue <session> --clear
sb done <session>            # also stops the detached processes that the session left in its worktree. sbd then stops claude and its jobs once the turn ends, and removes the worktree; sb resume makes it again, and sb get says what kept it. A session on a host keeps its worktree, claude, and every process. One whose repository has doneWorktrees off keeps its worktree and claude
sb pause <session> --reason "free CPU" --until "#1190"   # stops claude and holds its messages until #1190 merges or you resume it. A merge request URL names a GitLab merge request the same way, and in a GitLab session on this Mac a bare #12 is the session's own project's !12.
sb pause <project> --until 2h  # pauses each session in the project; --project <project> when a session has the same name
sb pause <session> --reason "waiting on the deploy" --remind-after 5d   # moves it to Needs you in 5 days; it stays paused and its messages stay held
sb pause <session> --remind-again 1d   # moves a paused session's reminder; --clear-reminder clears it
sb pause <session> --reason "waiting on Slack" --until <slack thread link> --remind-after 5d   # moves it to Needs you with the link when someone else answers in the thread, or after 5 days; it never resumes on its own
sb pause <session> --keep-waiting   # drops the Slack answer and waits for a later reply; the pause stays
sb pause $SB_SESSION_ID --until "#1190"   # inside a session: pauses it when its turn ends; sb resume cancels that until then
sb resume <session>          # starts it again with the pause's message, then the messages that waited; a claude that never stopped gets the default message only after the pause denied a tool call or after it paused itself. When the session's worktree is gone, this makes it again and puts back the files that sbd saved from it
sb rm <session>              # stops claude and the processes that the session started, and forgets the session; the folder and transcript stay
sb rm <session>              # on a perSession host, keeps the box and prints the coder delete that removes it
sb rm <session> --worktree   # also deletes its worktree and the files that sbd saved from it, and stops every detached process left in it, whoever started it
sb rm $SB_SESSION_ID --worktree   # inside a session: checks the worktree now and removes the session when its turn ends; a new prompt, a message, or sb resume cancels that
sb rm <session> --worktree --delete-branch  # also deletes its local branch
sb rm <session> --resolve <id> --resolve <id>  # resolves each open to-do and removes the session
sb rm --done --worktree       # deletes every Done session that passes the checks, after listing them; skips the rest
sb auto-remove 7             # sbd deletes each session Done for 7 days, as rm --done --worktree does; off turns it off
sb done-worktree             # whether sbd removes the worktree of a session marked done, and each repository with its own setting; Settings in the app changes it
sb rm --keep <session>       # cancels the session's failed delete and keeps the session, as Keep does
sb cleanup <session>         # removes a merged PR's worktree and local branch; the session stays in Done
sb reclaim <session> --dry-run  # runs every check without deleting, prints each check's verdict, and lists the ignored files a reclaim would delete, keep, and leave
sb reclaim <session>         # deletes a stopped session's rebuildable files; they come back before claude next starts
sb reclaim --list --project api  # lists each work session with what a reclaim would free, or why it can't
sb restore <session>         # runs a reclaimed session's restore command now, then starts claude
sb restore <session> --skip-command  # ends the reclaim without the restore command and starts claude
sb merge <session|#N|MR URL> # merges or enqueues a Ready to merge session's pull request, or merges a GitLab merge request from its URL, then resumes the session. A project with a merge train is refused. An MR URL does not merge a GitHub pull request with the same path and number, and a bare #N names only a GitHub pull request, so merge a merge request by its session or its URL.
sb review <session|#N>       # lists the suggested reviewers of a PR that shows the review card
sb review <session> ann @copilot  # requests a review from them with gh
sb events --follow
sb cards                     # open permission prompts and questions
sb allow <session>
sb allow --auto <session>    # allow, and switch the session to auto mode
sb deny <session> Use the Makefile instead.
sb answer <session> cherry "red, blue"
sb mcp                       # the shared MCP servers
sb mcp-server [--project <project>]  # the MCP server for Claude, on stdin and stdout
sb ext                       # the installed extensions, each with its state, its sign-in, and its settings
sb ext add <file> [--yes]    # installs an extension from its manifest, or replaces it, and asks for your approval; see extensions.md
sb ext browse                # what Switchboard's own marketplace and the ones in config.json's extensions.marketplaces offer, read with gh; exits 1 only when sbd can read none of these, its own included
sb ext add <id> [--from <owner/name:path>] [--yes]  # shows where an extension of a marketplace comes from and what it can do, and installs it once you approve; --from picks the marketplace when two offer the id
sb ext update [<id>] [--yes]  # updates one extension from its marketplace, or each that has an update, and asks when its permissions, repository, or publisher changed; with an id, it also repairs a damaged one
sb ext approve <id> [--yes]  # shows what the extension can do and asks for your approval, unless you already approved it
sb ext set <id> <key>=<value>  # sets one of its settings; <key>= clears it, and only <key> reads an API key from stdin
sb ext on|off <id>           # turns the extension on or off
sb ext rm <id>               # removes the extension and its sign-in or API key
sb ext signin <id>           # signs sbd in to the extension's MCP server in the browser, prints the page's URL, and waits until the sign-in ends; asks first when the sign-in uses different hosts, with the server's URL and each host, and then exits 1 without a terminal or with --json
sb ext signout <id>          # deletes sbd's tokens for the extension and its cached items; the server can still list the sign-in
sb host                      # the remote hosts in config.json, each host's ssh link, a hogli host's devbox as coder list shows it, and the count of a perSession host's boxes
sb host connect <host>       # opens the host's ssh link, keeps it open, and sets up ~/.sb there (needs tmux, git, python3); an open link keeps a devbox running, and a hogli host's stopped devbox starts first. sbd closes a hogli host's link once nothing has used it for the host's linkIdleSeconds, after a connect too
sb host disconnect <host>    # closes the host's ssh link
sb host setup <host> [--json]   # starts a hogli host's devbox whatever autoStart says, opens the link, installs tmux with `sudo -n apt-get install -y tmux` when it is missing, sets up ~/.sb, then runs the doctor's checks; on a perSession host it runs only the checks on this Mac
sb host doctor <host> [--json]  # checks the host without opening its link or starting its devbox: one line per check (ok, fail, or skip, its name, and what it found), or [{check, result, detail}] with --json; exits 1 when a check fails, except signing-key, whose fail is a warning
sb repo                      # the repositories that the New Session sheet offers, most recently used first
sb repo add <path>           # adds the repository that holds the folder; a worktree adds its main checkout
sb triage                    # what needs you, in the order to go through it
sb next                      # the first item
sb audit                     # the sessions whose state, Inbox item, last reply, and Board line disagree
sb audit --fresh             # the same after reading every PR, with each transcript's last reply compared
sb choose <session> 1        # click an option, by number or label
sb choose <session> 3 --text "Use v2"   # a reply option sends the text
sb choose <session> "Address review comments" --threads 123,456   # fix those review threads and draft a decline for the rest
sb decide <session>          # the item's decisions, with your answers so far
sb decide <session> 2 to-do  # answer decision 2 with an option, by number or label
sb decide <session> 3 --skip # or --text "..." for a typed answer
sb decide <session> --submit # send every answer as one message
sb decide <session> --resend # send them again when sbd can't tell whether they arrived
sb decide <session> --ask 2 "why not B?"  # ask the session about decision 2 and print its reply
sb reply <session>           # the session's last reply, as Markdown
sb explain <session> [question]  # what the last reply means, from a separate claude that only reads
sb context <session>         # Claude's steps up to the session's Inbox item (--steps N)
sb summary set < card.json   # inside a session: write its Inbox card for this turn
sb summary help              # the card's format
sb draft post <session> 1    # post draft 1 to GitHub as you, which sbd takes only from the app (--text to edit, --text - for stdin)
sb draft check <session> 1   # read the comment that draft 1 replies to again, or look for a post that sbd lost track of
sb argocd login              # logs sbd in to PostHog's ArgoCD in the browser; the login lasts 30 days
sb argocd                    # whether sbd is logged in to ArgoCD, and as whom; exits 0 only when it is
```

## Extensions from a marketplace

[Extensions](extensions.md) says how to install, update, and publish an extension, and what your approval covers.

`sb ext add <word>` takes the word as a file when it contains `/` or a file with that name exists, and otherwise as an extension's id when it can be one. With `--from`, the word is always an id. `sbd` installs only the version that you saw: when the marketplace changes its entry before your answer, the install fails and you start again. `sb ext add <id>` refuses an id that you installed from a local file or from another marketplace, until you remove it with `sb ext rm <id>`. A file replaces an installed extension with the same id, wherever that one came from.

The question of `sb ext update` marks what the new version adds with `+` and what it drops with `-`. Until you answer yes, the old version stays and keeps working. Without an id, a no or a failure doesn't stop the other updates, and `sb` then exits with 1. `sbd` never updates an extension that you added from a file.

With `--json` and without `--yes`, `add <id>` and `update <id>` ask nothing: they print the offer when it needs your approval, and otherwise install it and print the extension. Both exit with 0. Only an offer has the key `needsReview`, and then nothing was installed or changed. `sb ext update --json` prints a list with one object for each extension that has an update or that `sbd` can't check, such as when it can't read the marketplace or skips the extension's entry there. Each has the `id` and one of `installed`, `offer`, and `error`. An offer alone doesn't change the exit status. An extension that its marketplace no longer lists has no update, so it gets no object. An extension whose marketplace is no longer in `extensions.marketplaces` gets a warning on stderr and no object, and doesn't change the exit status either.

## Naming a session

A session is an id, a unique id prefix, or a unique name. A session id looks like `swb_eb4ec`, and sessions made before that form have ids like `seb4ec`. Both forms work wherever an id does. `sb send` pastes into a live idle session, queues the message while a turn runs, and resumes a stopped session with the message as its first prompt. For a stopped session on a host, it starts Claude first and then pastes the message. The paste also submits anything you typed but didn't send in that session's Claude terminal.

The `sb ls` table shows `@<host>` after the name of a session on a remote host, such as `devbox-smoke-test @devbox`. The host isn't part of the name, so leave it out when you name the session in a command. The table cuts a long name to make room, and never cuts the host.

## Brief output

`sb get --brief` and `sb ls --brief` show only what a caller needs to decide whether to act on a session, for a few hundred bytes per session where the full form takes 2 to 13 KB. The text form is one line per session. With `--json`, each session is an object with `id`, `name`, `url`, `state`, and `reason`, plus `acknowledged` when set, `paused` (always `true`) while the session is paused, `pr` with the PR's `number`, `repo`, `state`, `status`, and `checks` when the session has a PR, and `waitLine` when it has open waits. `reason` is the reason on one line, cut at 200 characters. `waitLine` names what each open wait waits on, joined with `; `, and stops at 200 characters with a count of the waits left out. The MCP `list_sessions` and `get_session` tools return this form unless they are called with `full: true`. Plain `sb get` and `sb ls` don't change.

## PR briefs

`sb brief <session>` prints the PR and the last [brief](sessions.md#the-pr-brief) of it, with a line for each part that the brief has: `goal:`, `touches:`, `could break:` with the source in parentheses, `undo:`, and `not checked:`. The lines "The PR changed since the brief." and "The brief did not read the diff." follow when they apply. For a PR without a brief it prints "no brief yet", or "no brief: only a work session's open GitHub PR gets one" when sbd won't write one. It says so when the session has no PR. From a terminal or a session it only prints, and never starts a new brief. sbd [starts briefs](sessions.md#the-pr-brief) by itself when no turn runs, and when you look at the session in the app. It is not the `--brief` option, which shortens `sb get` and `sb ls`.

`sb get` prints the same lines under the PR. When the brief has no goal, or there is no brief, `sb get` prints a `goal:` line above the PR instead, with the goal that a model wrote from the session's first prompt. `sb brief --json`, `sb get --json`, and `sb ls --json` have the brief as `prBrief`, with `goal`, `touches`, `breaks` (each with `what` and `source`), `undo`, `unchecked`, `diffRead`, and `outOfDate`, and the session's own goal as `goal`.

## Script schedules

`sb schedule <session> --every <interval> --script <command>` stores a shell command that `sbd` runs on the interval in the session's folder, with your login shell (`$SHELL -l -c`) and stdin from `/dev/null`. It runs outside the session's conversation and under the same holds as a prompt schedule: it waits while the session's turn runs, while a card or a message waits, and while the session is paused, done, or being removed, and then it runs once. A session on a remote host refuses a script. The run's environment holds the session's `SB_SESSION_ID`, so `sb` inside the run acts as the session, and `SB_SCHEDULE_RUN`, which names the schedule and the run.

`--timeout` takes one number and one unit, from 10s to 2h, and no longer than the interval. Without it, a run may take 10m, or the interval when that is shorter. When a run passes its timeout, `sbd` sends SIGTERM to every process that the run started, then SIGKILL 5 seconds later, and records the run as failed. At most 2 script and headless runs run at once across `sbd`, and a schedule never has two runs in flight. A due script that finds 2 runs in flight, or its own run still in flight, waits and runs once after one ends. Removing the schedule or the session ends its run. A run that was in flight when `sbd` restarted is recorded as failed with "sbd restarted during the run", and `sbd` stops its processes.

Each run records its exit status, how long it took, and its last line of output. Exit status 0 records `ran`, and anything else records `failed`, which the Loops tab shows. `sb schedule ls` shows the command after `$ ` and the last run, such as `last: ran 5m ago · exit 0 · Fetched 3 refs`. Each run's output, stdout and stderr together, goes to `~/.sb/sessions/<session>/schedules/<schedule>/<run time>.log`, cut at 1 MiB, and `sb schedule log <id> [--run N]` prints it. `sbd` keeps the logs of the 10 newest runs.

Only you, from the app, or a Manager conversation can add a script, or change a script's command or timeout. Claude in any other session, except the Operator, proposes it instead: `sb schedule`, or MCP's `add_schedule` or `edit_schedule`, stores nothing, opens a `script` card on the session that asked, and prints `waiting for your approval: card N`, or `{pending: N, decision: "pending"}` with `--json` and through MCP. `--reason`, or MCP's `reason`, says why on one line. The card shows the session that the script runs on and its folder, the interval, the timeout, the whole command with control characters escaped, the reason, and for an edit the command that it replaces. You allow or deny it in the Inbox or on the card above the session's terminals. Only you can allow or deny it: `sbd` takes the answer only from the app, and refuses `sb allow` and `sb deny` wherever they run, a Manager conversation included, and a host. Allow stores exactly the card's values, with Claude as the author, after the same checks as an add. A check that fails, such as a session that has 10 schedules or a duplicate, leaves the card open with the reason. An edit's card closes as `stale` when the schedule's command, timeout, or interval changed since the card opened, or when the schedule is gone. A session has at most one open `script` card, a proposed command has at most 2,000 characters, and a card that nobody decides expires after a day. `sb schedule --pending N` waits up to `--timeout` seconds (60 by default) for the decision and prints it: `pending`, `approved` with the schedule's id, `denied`, `expired`, or `stale`. The Operator can neither add nor propose a script, and a request that names a caller other than the session it runs in is refused. Anyone who may edit the schedule may change its interval alone, pause it, resume it, run it, or remove it, because none of those changes what runs. A command that runs a file inside the session's worktree, such as `bin/sync`, `make`, or `npm run sync`, runs code that the session's Claude can edit.

## Headless schedules

`sb schedule <session> --every <interval> --headless [--account A] [--model M] <prompt>` stores a prompt that `sbd` runs on the interval as its own `claude -p` turn in the session's folder, instead of sending it into the session. Each run starts with empty context, and its reply goes to the run's log, never to the session's conversation. `--account` picks the Claude account that the run uses, by name, and `--model` picks its model. Without them, the run uses the session's account and the model that the session's next launch would pass. `--account` and `--model` need `--headless`, because a schedule that sends its prompt into the session runs on the session's account and model. A Codex account is refused, when the schedule is added and again at each run. `sb schedule edit <id> --account A --model M` changes them, and an empty value resets one to the session's. MCP's `add_schedule` takes `headless`, `account`, and `model`, and `edit_schedule` takes `account` and `model`.

The run has the session's permission mode, its MCP servers, the `claudeArgs` that the session saved when its conversation started, or none for a session that sbd started in manual mode (see [Settings](settings.md)), and the environment of the session's pane, with `SB_SESSION_ID` and `SB_SCHEDULE_RUN` set as for a script. In print mode, a tool call that needs your approval is denied, so a run on a session in manual mode can use only what its allow rules allow. A run on a Manager conversation or the Operator also gets that conversation's system prompt. `sbd` passes no hook settings, and `sb hook` sends nothing inside a run, so a run changes nothing about its session. Only a Manager conversation, the Operator, or you can add a headless schedule to a Manager conversation or the Operator, or change its prompt, account, or model, because the run can arm actions as that conversation can.

A headless run obeys the holds, the timeout (30m by default, or the interval when that is shorter), and the limit of 2 runs at once that a script run obeys, and `sb schedule log` prints it in the same way. Before each run, `sbd` checks the run's account for quota. A spent account records a failed run, "no quota is left for <account>", and the schedule moves on to its next due time. The run records the first line of the reply, and the log holds the reply's text and then the JSON that claude printed. An error reply, or a claude that prints none, records a failed run. `sb schedule ls` shows a headless schedule as `headless <model> on <account> · <prompt>`, and `sb usage headless` counts each run's tokens under the kind `schedule`.

## Slack threads

`sbd` reads the Slack threads among a session's links through the claude.ai Slack connector on `sbd`'s own account (the default account, or the one that `config.env` sets). Every `slack.pollSeconds` (20 minutes by default) it reads each thread whose link entered the session's list in the last 3 days, in one `claude -p` call on `slack.model` (Haiku by default), at most 20 threads per call. See [Settings](settings.md). It also reads the thread of each open `reply` wait and of each paused session's Slack `--until` (see [Waits and notes](waits-and-notes.md)), whether or not a link lists it and whatever the link's age, until the wait resolves or is cleared, the pause ends, or its session is marked done. While a pause has an answer, sbd doesn't read its thread, and it starts again after `sb pause <session> --keep-waiting`. It makes no call while no thread is watched. `sb get` shows each Slack link's status after the link, such as `3 replies, last from Alice 2h ago, read 5m ago, new reply`, and `sb get --json` and the MCP session tools called with `full: true` show it as the link's `status`: `replies`, `lastReply` (`t`, `user`, `name`, and `you`), `read`, `error`, `watched`, and `newReply`. `newReply` is true when the last reply is someone else's and came after you last looked: after the link entered the list, after you opened the link from Switchboard, and after the session's last acknowledgment, such as `sb ack`. A failed read keeps the last status and sets `error`. In the app, the side panel's Links rows and a Board lane's Links list show the same status after each Slack link's caption. Open on a session's row there counts as opening the link from Switchboard. While any of a session's Slack links has a new reply, a speech bubble marks the session's row in Sessions, its Board card, and its Inbox row.

## Session links

`sb focus` brings the app to the front, launching it if it isn't running, and selects the session as a click on its row does. A `switchboard://session/<id>` link does the same from any app, and `sb focus` opens that link. A link can also name a session, as `switchboard://session/<name>` with the name percent-encoded, such as `switchboard://session/Fix%20CI%20chat`. A name link matches an exact, case-sensitive name, and an id link matches a full id only, never an id prefix. Names aren't unique and change on rename, so the links that Switchboard writes always carry the id. A link clicked in the app selects its session at once, or the error banner says why it can't: the session was removed, the app has no session with that id or name, more than one session has the name, or the link isn't one Switchboard can open. A link from another app also fails at once for a removed session or a name that more than one session has. An id or name the app doesn't list yet, such as a session that `sb new` just made, is selected when a refresh lists it, and after three refreshes that don't, the error banner says the app has no such session. `sb get --json`, `sb ls --json`, and the MCP `get_session` and `list_sessions` tools show a session's link as `url`. The Manager guide, each project chat's guide, and the default `triage.systemPrompt` tell Claude to write a session it names as a Markdown link to that URL, such as `[fix-cache](switchboard://session/swb_eb4ec)`.

In the app, text that `sbd` or Claude wrote links the sessions it names: Manager and chat replies, Inbox cards and the replies that they open, notes, and wait lines. A live session's id shows as the session's name, linked to the session, and a removed session's id shows its name with no link. A Markdown link to a session's URL, such as `[docs-refresh](switchboard://session/sdcs7r)`, shows as its label, and a bare `switchboard://session/…` URL shows as a link. Wait lines parse no other Markdown, but they also draw the `[label](switchboard://session/…)` form as its label, so a pasted Copy Link reads as the session's name. A session wait's line, such as `docs-refresh to reach Done`, links the name to the session that the wait is on. The line keeps the name that the session had when the wait was set. Text inside a button, such as an Inbox row's title or a Board card's line, shows names with no link. A click on a session link selects the session as described above. On macOS 15 and later, resting the pointer on a session link shows a card with the session's name, id, state, and PR. For a link that doesn't resolve, the card shows the written name or id and the reason that the error banner would give. macOS 14 shows no card, and text that names a session by its id has a tooltip with the session's name and id.

Copy Link puts a session's link on the clipboard as plain text, in the form `[name](switchboard://session/<id>)`. It is in the right-click menu of a row in Sessions, a Board card, an Inbox item, and a conversation, and in the Session menu for the selected session. A newline in the name becomes a space, and a backslash goes before each Markdown character in it, so the label reads as the name where Markdown renders.
