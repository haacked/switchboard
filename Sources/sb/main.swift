import Foundation
import SwitchboardCore

let usage = """
  Usage: sb <command> [arguments] [--json]

  sbd takes a request that answers for you, such as allow, merge, note
  --resolve, or a choose that answers a card or a report, merges, or
  requests a review, only from the Switchboard app. sb in a session sends
  as that session's Claude, and sb elsewhere, your terminal included, sends
  as a Claude whose session sbd can't tell, so sbd refuses those requests
  from sb. A session's Claude can ack another session's item, but not its
  own.

  Sessions:
    ls [--org O1,O2] [--local] [--project P1,P2] [--no-project] [--brief]
                                  list sessions by state, or only those in the
                                  GitHub orgs O1 and O2, or with no GitHub
                                  remote, and in the projects P1 and P2, or in no
                                  project. --brief prints one line per session:
                                  its id, name, state, reason, PR, open waits,
                                  and url. The text and --brief lists leave out
                                  the operator. --json keeps it
    ls --removed                  list the sessions that sbd removed, newest
                                  first, with the name each had
    new <folder> [--branch B | --worktree] [--base REF] [--name N] [--prompt P]
        [--model M] [--account A] [--project P] [--no-auto] [--plan-mode]
        [--host H] [--request-id ID]
                                  start a session in the folder, or in a new
                                  worktree of its repo with --branch or
                                  --worktree. --worktree names the branch from
                                  --name. Without --base, a branch that isn't
                                  in the repo starts at the remote's branch of
                                  that name, or at HEAD when the remote has
                                  none. It fails when the remote can't be asked.
                                  It joins the project P, else its
                                  parent's project. It runs under the project's
                                  account, else the account A, else its
                                  parent's, else the active account. It fails
                                  when the project has an account and A names
                                  another. It starts in auto mode unless
                                  --no-auto or the autoMode setting is false.
                                  --plan-mode starts it in plan mode, which
                                  it keeps until the plan is approved.
                                  --host runs it on the remote host H of
                                  config.json, in a folder there that is
                                  absolute or starts with ~. --host local
                                  runs it on this Mac. Inside a session on a
                                  host, --host local takes owner/name for the
                                  folder and only asks, as spawn says
                                  --request-id repeats a start that failed or
                                  got no answer: it returns the session that an
                                  earlier try with the same ID made. sb prints
                                  the ID when a start on a host fails, or when
                                  sbd gives no answer
    spawn --repo R --branch B --prompt P [--followup [--after pr:N]] [--name N]
        [--base REF] [--model M] [--account A] [--no-auto] [--plan-mode]
        [--wait STATE] [--host H]
                                  start a session on a new branch B in a new
                                  worktree of R, which is owner/name, a name, or
                                  a folder. Inside a session, that session is
                                  its parent. --followup adds it unstarted.
                                  --after makes it ready when PR N of R merges.
                                  --wait, inside a session, resumes that session
                                  once the new one reaches STATE, such as done.
                                  --host runs it on the remote host H of
                                  config.json, where R is a key of the host's
                                  repos, a name, or a folder on H. --host local
                                  runs it on this Mac. Without --host, it runs
                                  on its parent's host. A remote host takes
                                  no --followup or --account. Inside a session
                                  on a host, --host local starts nothing. It
                                  asks the user in the Switchboard app and prints
                                  the request's number. R is then owner/name,
                                  and only --name, --base, --model, --no-auto,
                                  and --plan-mode go with it
    spawn --pending N [--timeout S]
                                  on a host, wait up to S seconds (default 60,
                                  at most 540) for the user's decision on this
                                  session's request N, and print it: pending,
                                  approved, denied, expired, or failed
    account                       list the Claude and Codex accounts, each with
                                  its agent, and the active one, which is a
                                  Claude account. Sessions run only on Claude
                                  accounts for now
    account add <name> --agent claude|codex
                                  make ~/.claude-<name> or ~/.codex-<name> and
                                  print the command that signs it in
    account use <name|folder> [--move | --new-only]
                                  run new sessions under this account. --move
                                  moves the sessions whose claude is stopped
                                  too. A terminal asks when neither is given
    account move <name|folder> [--session <ref>]... [--stop] [--dry-run]
                                  move the sessions whose claude is stopped.
                                  --session moves only the sessions it names,
                                  by id, id prefix, or name, and exits nonzero
                                  when one of them stays. --stop stops a named
                                  session's claude first
    usage                         show each account's use of its 5-hour and
                                  weekly limits, and when each resets
    usage headless [--since 7d]   sum the tokens of sbd's own claude -p calls
                                  per day and kind
    usage sessions [--since 7d]   sum the tokens of each session's claude and its
                                  subagents, removed sessions included. --json
                                  splits them by day, model, and subagent
    manager [<conv>] [<text>]     open a Manager conversation, a session that manages
                                  the others: the one named by id or name, else the
                                  most recent, starting one the first time. With
                                  text, send it a message
    manager new [--name N] [--mcp <server>,…|all|none] [<text>]
                                  start a conversation. Without --name, its first
                                  prompt names it. --mcp picks the MCP servers it
                                  loads besides switchboard, in place of
                                  manager.mcp in config.json. sbd takes --mcp
                                  other than none only from the Switchboard app
    manager ls                    list the conversations, newest activity first
    manager <conv> --log          the conversation's last messages
    manager <conv> --read         mark the conversation's replies read. sbd
                                  takes it only from the Switchboard app
    manager pin|unpin <conv>      pin the conversation, or a project chat's
                                  conversation, to the top of its list in the
                                  app, or unpin it
    manager end <conv> [--drop <id>]… [--new [--name N]]
                                  end the conversation: stop its claude and remove
                                  it. Its transcript stays on disk. Its own waits
                                  and schedules block the end until --drop names
                                  each one. Waits it handed to the operator stay.
                                  --new starts a conversation with its account,
                                  MCP servers, and pin
    manager hint <conv> [--dismiss]
                                  the suggestion to end the conversation: every
                                  session it started is done, or its context
                                  passed conversationHintTokens. --dismiss hides
                                  it until it changes
    manager mcp <conv> [add <server>… | rm <server>… | --all | --none]
                                  show or change the MCP servers that the
                                  conversation loads besides switchboard. A new
                                  conversation loads manager.mcp from config.json,
                                  none by default. --all loads the full
                                  setup, which a claude.ai connector needs. A change
                                  restarts its claude, after the turn when one runs.
                                  sbd takes add and --all only from the Switchboard
                                  app
    manager model                 show the model of each Manager conversation and
                                  project chat, sonnet by default. To change it,
                                  set manager.model in config.json and run sb
                                  service install
    manager skills [<conv>]       list the skills that the Manager conversations
                                  and the operator can load, or only those of
                                  the conversation's account, each labeled work
                                  or safe. A work skill belongs in a session of
                                  its own. config.json's managerSkills.work and
                                  managerSkills.safe set a label by name
    manager skills relabel [<name>…]
                                  scan the skill folders again, then label the
                                  named skills again, or every skill
    ask <question>                answer a question about Switchboard from a
                                  snapshot of its state. The answer comes from
                                  claude with no tools, so it changes nothing.
                                  Ctrl-C ends it
    operator [<text>]             open the Operator chat, which starts and
                                  manages sessions for you, creating it the first
                                  time. With text, send it a message. Only you
                                  write to it: a session's message is refused
    operator --log                the last messages of the Operator chat's
                                  current task
    operator clear                start a new task in the Operator chat: its
                                  claude gets a fresh, empty conversation. It
                                  fails while a turn, a background job, a
                                  message, or a card needs the current one.
                                  sbd takes it only from the Switchboard app,
                                  so this command gets a refusal wherever it
                                  runs
    operator tasks                list the Operator chat's tasks, newest first,
                                  with the state of each session they started
    operator background [<text>]  open Follow-through, the background session
                                  that follows through on the waits that
                                  conversations hand it, creating it the first
                                  time. With text, send it a message. The app
                                  doesn't show a sidebar row for it. Its work
                                  shows in the Loops tab's Background Activity
                                  list, whose Transcript button opens its
                                  transcript
    operator background --log     the last messages of Follow-through's current
                                  conversation. sbd starts a fresh one after
                                  operator.maxTurns turns (20) or
                                  operator.resetEverySeconds (1 day)
    operator report [--needs-you] [--session S] <text>
                                  record a report. Only the operator runs it.
                                  S is the session that it is about.
                                  --needs-you makes it a question on S's Inbox
                                  item, or without S, on the conversation that
                                  handed over the work. It stays open until
                                  you answer or acknowledge it
    operator approve <wait>       approve the merge that a "judgment needed"
                                  message asks about, after reading the
                                  session's last reply in it. Only the operator
                                  runs it, in its own pane
    operator model                show the model of the operator and of its judges,
                                  sonnet by default. To change it, set
                                  operator.model in config.json and run sb service
                                  install
    operator judge --kind reply-gate|ci-failure|pick-issues --input <file> [--model M]
                                  run one judgment through the operator's judge
                                  path, for comparing models. The file is JSON
                                  with the arguments of the kind's prompt: see
                                  bin/operator-eval. It acts on nothing
    operator reports [--all]      list the operator's reports, oldest first, and
                                  whether each is open. --all lifts the limit of
                                  \(Event.defaultLimit)
    get <session> [--brief]       show one session. --brief shows only its id,
                                  name, state, reason, PR, open waits, and url
    brief <session>               print the model's brief of the session's PR: its goal, what it
                                  touches, what could break, how to undo it, and what was
                                  not checked. From the Switchboard app, it also starts a
                                  new one when the brief is missing or out of date
    focus <session>               show the session in the Switchboard app, launching
                                  the app if it isn't running
    slash <session>               the commands that the session's claude takes
                                  after /: its skills, its commands, and Claude
                                  Code's built-ins
    send <session> <text>         send a message: paste it, queue it, or resume with it
    send <session> --image <path> [--image <path>…] [<text>]
                                  send images with the message. sbd keeps a copy of
                                  each (png, jpg, gif, webp, heic, up to 20 MB) until
                                  the session is removed
    send <session> --run-here <text>
                                  send a message that starts with a work skill,
                                  such as /go, to a Manager conversation or the
                                  operator, past the block. The skills that its
                                  turn calls run too. sbd takes it only from the
                                  Switchboard app
    send --project P [--yes] <text>
                                  send a message to every session in the project,
                                  after listing them and asking. Inside a Claude
                                  session, it sends nothing and shows the message
                                  in Switchboard, where the user sends or cancels
                                  it. Outside a session, sbd lists the sessions
                                  but refuses the send
    send --pending N [--timeout S] wait up to S seconds (default 60) for the user's
                                  decision on project message N
    open <session> [--terminals]  resume the session if its claude is stopped.
                                  --terminals also starts the panes and prints
                                  their tmux targets as JSON
    stop <session>                stop the session's claude and wait up to 5 s
                                  for it to exit
    pause <session|project> [--until WHEN] [--reason R] [--message M]
          [--remind-after WHEN]
                                  stop the session's claude once its current
                                  tool call finishes (on a host or for Codex,
                                  once its turn ends), and keep it stopped.
                                  sb stop stops it at once. Nothing starts it
                                  or types into it, and every message waits
                                  until the resume. --message sets
                                  the text that the resume sends. --until resumes
                                  it on its own at a time (2h, 2026-11-15 09:00),
                                  when a PR merges (#123, pr:owner/name#123, a PR
                                  URL), or when another session reaches a state
                                  (session:<name>[=<state>], Done by default).
                                  A Slack thread link never resumes it: sbd
                                  checks at once that it can read the thread,
                                  and moves the session to Needs you with the
                                  link when someone other than you or a bot
                                  answers the question. A reply that only
                                  acknowledges it doesn't count. --remind-after (5d, 2026-11-15
                                  09:00) moves it to Needs you at that time. It
                                  stays paused.
                                  A project pauses each session in it that has
                                  started, isn't done, and isn't paused. A project
                                  takes no --remind-after and no Slack --until
    pause <session> --remind-again WHEN | --clear-reminder
                                  move a paused session's reminder to WHEN, or
                                  clear it. The pause stays as it was
    pause <session> --keep-waiting
                                  drop the Slack answer that moved a paused
                                  session to Needs you, and wait for a later
                                  reply. The pause stays as it was
    resume <session|project> [--message M]
                                  resume the session's claude. A paused session
                                  gets M, else the pause's message, else a note
                                  that it was paused, then the messages that
                                  waited. --prompt is another name for --message.
                                  When the session's worktree is gone, resume
                                  makes it again and puts back the files that sbd
                                  saved from it
                                  A project resumes each paused session in it
    pause|resume --project P ...  name the project when a session has its name
    done <session>, undone <session>
                                  mark it done, or not. done also stops the
                                  detached processes that the session left in
                                  its worktree on this Mac. Unless done-worktree
                                  says otherwise, sbd then waits for the turn to
                                  end, stops claude and its jobs, and removes the
                                  worktree. The session and its branch stay, and
                                  resume makes the worktree again. get says what
                                  keeps a worktree
    wait <session> <note>         wait on something by hand
    wait [<session>] --kind K [--target T] [--who W] [--env E] [--service S]
         [--state S] [--until WHEN] [--since WHEN] [--note N]
         [--then resume|notify|merge|rm-worktree|rm|report] [--needs-you] [--here]
                                  wait on a PR, a deploy, another session, a
                                  Slack reply, or a time. Inside a session, the
                                  session is optional.
                                  A wait that Claude sets in a Manager
                                  conversation and that resumes goes to the
                                  operator, unless it reads the conversation's
                                  own PR. --here keeps it on the conversation.
                                  --then merge, rm-worktree, rm, or report has
                                  sbd run the action with its own checks when
                                  the wait is met: merge lands the target's PR
                                  (state ready_to_merge, in a repo that
                                  operator.mergeRepos lists) once the operator
                                  approves, rm-worktree removes the target and
                                  its worktree after its PR merged (state done,
                                  or --kind merge), rm removes the target (state
                                  done), and report records --note as a report.
                                  A wait that ends unmet runs nothing and
                                  resumes the wait's holder
    wait [<session>] --block [--timeout S] --kind K ...
                                  set the wait and block until it resolves, then
                                  print the wait-resolved event as JSON. Exits 0
                                  when it resolves, 2 after S seconds, 3 when sbd
                                  can't be reached, and 1 when it is cleared. The
                                  session doesn't resume. The timeout and Ctrl-C
                                  clear the wait
    wait [<session>] --clear [--id W]
                                  clear the waits, and a conversation's waits
                                  that went to the operator
    wait <session> --resolve <what happened> [--id W]
    schedule <session> --every <interval> <prompt>
                                  send the prompt to the session on an interval,
                                  one number and one unit (s, m, h, d, or w) of
                                  at least 1m, such as 30m. sbd keeps it across
                                  restarts. A session holds 10 at most. Inside
                                  a session, name it too: $SB_SESSION_ID
    schedule <session> --every <interval> --topup --project P --repo R
      --target N --template-file F --rubric-file F2 [<prompt>]
                                  a work queue top-up: on each run sbd counts
                                  the active work sessions of project P in repo
                                  R (owner/name). Unless a session needs a
                                  merge or cleanup that no wait covers, or sbd
                                  can't read one, it sends nothing: with the
                                  target N (1 to 20) met it records the check,
                                  and when short it starts the open issues and
                                  follow-ups that a judge picks by the rubric
                                  F2, each issue with the template F as its
                                  prompt. Otherwise, or when the top-up fails,
                                  it sends the prompt with the status, the
                                  rubric, and the template. Without a prompt
                                  sbd writes one. Only a Manager conversation,
                                  Follow-through, the Operator chat, or you
                                  can add or edit one
    schedule <session> --every <interval> [--timeout <duration>] --script
      <command>                   run the shell command in the session's
                                  folder on the interval, with your login
                                  shell, under the same holds as a prompt.
                                  Each run ends after the timeout, 10s to 2h
                                  and no longer than the interval (default 10m
                                  or the interval). Only a Manager conversation
                                  or you, from the Switchboard app, can add one
                                  or change its command or timeout. In another
                                  session, but not Follow-through, it opens a
                                  card that waits
                                  for you to allow or deny it, with --reason R
                                  as why. A command that runs a file in the worktree
                                  runs code that the session's Claude can edit
    schedule --pending <card> [--timeout S]
                                  wait up to S seconds (default 60) for the
                                  decision on a proposed script, and print
                                  it: pending, approved with the schedule's
                                  id, denied, expired, or stale
    schedule <session> --every <interval> [--timeout <duration>] --headless
      [--account A] [--model M] <prompt>
                                  run the prompt on the interval as its own
                                  claude -p turn in the session's folder, with
                                  empty context, under the account A and the
                                  model M (default: the session's), with the
                                  session's permission mode and MCP servers.
                                  The reply goes to the run's log, not to the
                                  session. Each run ends after the timeout
                                  (default 30m or the interval). Only a Manager
                                  conversation, Follow-through, the Operator
                                  chat, or you can add one to a Manager
                                  conversation or Follow-through
    schedule ls [<session>]       list the schedules, the next due first
    schedule rm <id>              remove a schedule
    schedule pause|resume <id>    pause a schedule, or resume it one interval
                                  from now
    schedule edit <id> [--every <interval>] [--timeout <duration>]
      [--account A] [--model M] [<prompt>]
                                  change a schedule's interval, its prompt or
                                  command, a headless or script schedule's
                                  timeout, a headless schedule's account or
                                  model (an empty value resets it to the
                                  session's), or several. A new interval
                                  brings the next run to one interval from now
                                  when that is sooner
    schedule run <id>             run a schedule now, or once its session is
                                  free
    schedule log <id> [--run N]   print the output of a headless or script
                                  schedule's newest run, or of its Nth newest
    note <session> [<text>]       add a note, or list the notes: open to-dos,
                                  then plain notes, then resolved to-dos
    note <session> --todo <text>  add a to-do, a task for you that blocks
                                  removing the session until you resolve it
    note <session> --resolve <id> resolve a to-do. sbd takes it only from the
                                  Switchboard app
    note <session> --rm <id>      remove a note. It refuses an open to-do
    note --resolved [--limit N]   list the resolved to-dos, newest first
                                  (default 50). The record outlives the session
    link add <session> <url> [--title T]
                                  add an http or https link; the title defaults
                                  to the URL. sbd takes link add and link rm
                                  only from inside a session, on that
                                  session's own links
    link rm <session> <link-id>   remove a link that Claude added. Only the
                                  Switchboard app removes a link you added or
                                  hides one that Switchboard found
    rename <session> <name>
    issue <session> <ref>|--clear set the issue that the session's tile shows:
                                  123, #123, owner/name#123, or a GitHub or
                                  GitLab issue URL. It replaces the issue that
                                  sbd finds in the PR body or the branch name
    parent <session> [<parent> | --clear]
                                  show the session's parent, move it to another
                                  parent, or unlink it with --clear. The parent
                                  stops hearing what changed in it. Its project,
                                  account, host, and waits stay. Refuses the
                                  session that runs it
    rm <session> [--worktree [--delete-branch [--delete-remote-branch]]] [--resolve <id>]...
                                  remove the session and stop the processes that it started. --worktree
                                  also removes its worktree and stops every detached process left in it,
                                  whoever started it, and deletes the files that sbd saved from it.
                                  It refuses uncommitted files, unpushed commits, and a folder sbd
                                  didn't make.
                                  --delete-branch also deletes the local branch, and refuses unless the
                                  session's PR is merged and the branch has no commit after it.
                                  --delete-remote-branch also deletes the branch on its remote, and keeps
                                  it, with an error, unless it is at the merged PR's head in the PR's own
                                  repo. A branch on a fork stays, and so does one that git pushes to
                                  another repo than its remote names.
                                  It refuses a session with an open to-do unless a
                                  --resolve names each one, which resolves them all.
                                  --resolve doesn't run inside Claude
    rm --done [--worktree [--delete-remote-branch]] [--yes] [--no-wait]
                                  remove every Done session the same way, after listing
                                  them and the ones whose checks fail, which it skips.
                                  It leaves out a paused session that isn't marked done.
                                  --worktree also deletes each branch whose PR merged.
                                  sbd's removal job waits 5 s by default, while the app's
                                  Undo can bring them back, then deletes them one at a time,
                                  and sb waits for it. --no-wait prints what the job queued
                                  and returns. Without a terminal or inside Claude, it needs
                                  --yes. With --json and without --yes, it removes nothing
    rm --keep <session>           cancel the session's failed delete and keep the session, as the
                                  Inbox's Keep button does: move its folder back from the trash
                                  and clear the delete. Refuses a session whose delete didn't fail,
                                  whose folder can't move back, or whose worktree git dropped
    cleanup <session>             remove the worktree and the local branch of a session whose PR merged,
                                  and keep the session in Done. It also stops every detached process left
                                  in the worktree, whoever started it. Refuses uncommitted files, commits
                                  after the merge, a running turn, and a folder sbd didn't make.
    reclaim <session> [--dry-run] free disk space: delete the ignored files of a stopped session's worktree
                                  that a tool makes again, such as node_modules, and keep the checkout,
                                  .notes, and .env. The repo needs a restore command in config.json's
                                  reclaim.repos. Messages wait until the restore puts the files back.
                                  --dry-run lists what it would delete, keep, and leave
    reclaim --list [--project <p>]
                                  list the work sessions with what a reclaim would free, or why it can't
    restore <session> [--skip-command]
                                  run a reclaimed session's restore command now, then start claude.
                                  --skip-command ends the reclaim without the command
    merge <session|PR> [--dismiss]
                                  merge a Ready to merge session's PR with a merge commit, then resume
                                  the session. In a repo with GitHub's merge queue or Trunk, add it to
                                  the queue instead, and resume the session once it merges. A PR (#N,
                                  owner/name#N, or a URL) names the session by its open PR. --dismiss
                                  acknowledges the session's Ready to merge item, as sb ack does.
                                  sbd takes it only from the Switchboard app
    review <session|PR> [<reviewer>...] [--dismiss]
                                  list the suggested reviewers of a session whose PR shows the
                                  review card, or request a review from each login, org/team,
                                  or @copilot with gh. --dismiss acknowledges the card, as ack
                                  does. sbd takes it only from the Switchboard app
    ack <session> [--undo]        acknowledge the session's Inbox item: it moves to Waiting until its
                                  reason or its PR's head commit changes or a new turn starts. A
                                  question behind a PR problem or another rule takes the item's
                                  place, and a second ack covers it. Nothing else about the session
                                  changes. --undo puts it back in the Inbox.
                                  On a background follow-through question it closes the question
                                  instead, and --undo refuses. Refuses the session that runs it
    highlight <session> [--clear] ring the session in the app and put its Inbox item first. --clear
                                  removes it. Done clears it. sb ls marks it with *. Refuses the
                                  session that runs it
    import [--all] [--repo R]     list the Claude sessions outside Switchboard that
                                  run in a worktree, or every one with --all, and
                                  only those of the repo named R with --repo
    import <ref>... [--name N] [--stop]
                                  import Claude sessions by id, id prefix, or name.
                                  --stop first exits the claude of a session that
                                  waits idle at its prompt in another terminal
    attach <session> [--shell]    attach this terminal to the Claude pane or the shell.
                                  --shell starts a closed shell again
    shell <session> --open | --close
                                  start the session's shell pane, or end it. A shell
                                  that exits ends its pane too. A closed shell stays
                                  closed until --open or attach --shell
    screen <session> [--shell] [--colors]
                                  print the pane's screen, with --colors as SGR escapes
    watch <session> --until <state> [--timeout S]
    events [--session S] [--since ID] [--kind K]... [--limit N | --all]
        [--full] [--follow]
                                  the newest events, or those after an id,
                                  \(Event.defaultLimit) at a time. --all reads
                                  every matching event. --kind, which
                                  repeats, shows only those kinds. --json
                                  leaves out tool output and cuts long
                                  strings unless --full

  What needs you:
    triage                        the sessions that need you or that Claude can
                                  continue, in the order to go through them, each
                                  with a title, a summary, and options
    next                          the first of them
    audit [--fresh]               the sessions whose state, Inbox item, last
                                  reply, and Board line disagree, one line per
                                  finding. --fresh first reads every PR from
                                  GitHub and compares each transcript's last
                                  reply with the one sbd recorded
    choose <session> <option> [--threads ID,ID] [--text T]
                                  click an option, by number or label: run its action,
                                  such as send its message or merge. A reply option
                                  sends T. On a pick-any card, options separated by
                                  commas (1,3) go as one reply. Request review requests
                                  the reviewers in T. A pause option without a link
                                  takes T as the Slack message link. Address review
                                  comments fixes the threads whose ids --threads lists,
                                  or else the legit ones. sbd takes card, report,
                                  merge, and review options only from the Switchboard
                                  app
    decide <session>              the decisions of the session's item, each with its
                                  options and its answer so far. sbd takes an answer,
                                  --submit, --discard, --resend, and --ask only from
                                  the Switchboard app
    decide <session> <n> <option> | --text T | --skip
                                  answer decision n with an option by number or label,
                                  typed text, or a skip. On a pick-any decision, options
                                  separated by commas (1,3) go together. The first answer
                                  keeps a copy of the decisions until --submit or --discard
    decide <session> --submit [--stale] | --discard
                                  send every answer as one message, or drop the answers.
                                  After the session took another turn, --submit needs --stale
    decide <session> --resend     send the submitted answers again, only when sbd
                                  restarted while sending them and can't tell whether
                                  the session got them
    decide <session> --ask <n> <question> [--no-wait] [--timeout S]
                                  ask the session about decision n and print its reply,
                                  waiting up to S seconds (600 by default). The session
                                  answers in a turn that keeps its Inbox item. --no-wait
                                  prints the question's id
    reply <session>               the session's last reply, as Markdown
    explain <session> [question]  answer a question about the session's last
                                  reply, or explain it in plain words. The
                                  answer comes from a separate claude that can
                                  only read the transcript and the worktree, so
                                  nothing enters the session. Ctrl-C ends it.
                                  --json goes before the question
    context <session> [--steps N] Claude's last steps up to the session's Inbox item, with
                                  N steps before it (5 by default)
    summary set [<session>]       record the session's Inbox card for this turn, as JSON
                                  on stdin. The session defaults to $SB_SESSION_ID
    summary help                  the card's format, for a session to follow
    draft post <session> <n> [--text <text> | --text -]
                                  post the item's draft n to GitHub as you, with the draft's
                                  text, the given text, or stdin. sbd takes it only from the
                                  Switchboard app
    draft check <session> <n>     read the GitHub comment that the item's draft n replies to again,
                                  after gh couldn't read it, or look on GitHub for the reply
                                  of a post whose outcome sbd doesn't know

  Permission prompts and questions:
    cards [<session>]             list the open ones
    allow [--card N] [--auto | --always] <session>
                                  allow the session's permission prompt. --auto
                                  also switches the session to auto mode, where
                                  Claude's classifier decides further
                                  permissions. A prompt from manual or accept
                                  edits mode offers it. --always also applies
                                  the rules that the prompt suggests, as cards
                                  describes them. Some save to a settings
                                  file. On a folder trust prompt, it trusts the
                                  folder, and the whole repository when cards
                                  names one. On a prompt about new MCP servers,
                                  it enables them
    deny [--card N] <session> [message]
                                  deny it. With a message, Claude reads it and
                                  goes on. Without one, the turn stops. On a
                                  folder trust prompt, it exits claude and
                                  keeps the message that started it. On a prompt
                                  about new MCP servers, it rejects them all and
                                  claude goes on
    answer [--card N] <session> <answer>...
                                  answer the session's question, one answer per
                                  question in order. Separate the labels of a
                                  multi-select answer with commas. Text that
                                  is no option's label goes as typed.

  Projects:
    project ls                    list the projects with their sessions, then No Project
    project show [<project>]      show one project with its links, every note in
                                  full, its artifacts, and its plans. The project
                                  defaults to the one of $SB_SESSION_ID
    project history [<project> | --no-project] [--search TEXT] [--since WHEN]
        [--limit N]               list the closing records of the project's removed
                                  sessions, newest first, one line each. sbd saves
                                  a record when it removes a session. The project
                                  can be a removed one, and defaults to the one of
                                  $SB_SESSION_ID. --search needs every word, in any
                                  case. --since takes a date or time, or a duration
                                  such as 7d. --limit defaults to \(ProjectHistory.defaultLimit)
    project history --show <session>
                                  print the full record of a removed session, by
                                  its exact id
    project history --forget <session>
                                  delete that record's text for good
    project history --backfill    add records for sessions removed before sbd kept
                                  records, from the summaries in ~/.sb/audit. A
                                  session without a summary there gets none
    project add <name> [<session>...] [--note N] [--description D]
    project rm <project>          remove the project; its sessions move to No Project
    project move <session>... --to <project> | --no-project
    project note <project> <text>
    project describe <project> <text> | --clear
                                  set or clear the project's description, at
                                  most \(SessionGroup.descriptionLimit) characters
    project link add <project> <url> [--title T]
                                  add an http or https link, such as an RFC;
                                  the title defaults to the URL. A claude.ai
                                  artifact link also lists under the project's
                                  artifacts. Inside Claude, only a claude.ai
                                  artifact link can be added, without --title:
                                  its title is its URL
    project link rm <project> <link-id>
                                  remove a link. Inside Claude, only a link
                                  that Claude added can be removed
    project account <project> [<account> | --clear]
                                  show, set, or clear the Claude account that the
                                  project's sessions run under. A stopped session
                                  moves to it at its next launch. New sessions in
                                  the project use it, and a different --account is
                                  refused
    project suggest [--accept <id> | --decline <id> | --declined | --undecline <id>]
                                  list at most 3 projects suggested from
                                  dependencies, branch prefixes of two or more
                                  words, and PR title scopes, or accept or decline
                                  one. A session that you placed by hand never
                                  moves, and a finished session joins nothing.
                                  --declined lists the declined ids, and
                                  --undecline lets one be suggested again
    chat <project> [<text> | --send <text>]
                                  open the project's most recent chat
                                  conversation, a session that manages the
                                  project's sessions, starting it the first time.
                                  With text, send it a message
    chat <project> --new [--name N] [<text>]
                                  start another conversation in the project chat,
                                  named N, or for the first line of the text,
                                  or "New conversation" until its first prompt
                                  names it
    chat <project> --session <conv> [<text>]
                                  open that conversation of the project, or send
                                  it the text
    chat <project> --ls           list the project's conversations, newest first
    chat <project> --end <conv> [--drop <id>]… [--new [--name N]]
                                  remove a conversation of the project, as sb
                                  manager end does, and with --new start
                                  another in its place
    chat <project> --log [--session <conv>]
                                  the last messages of that conversation, or of
                                  the most recent one
    chat <project> --read [--session <conv>]
                                  mark its replies read. sbd takes it only from
                                  the Switchboard app

  Plan documents:
    plan attach <doc> (--project <project> | --session S) [--path P]
                                  attach a local markdown file, an issue
                                  (owner/name#N or its URL), or with --path a
                                  file in a PR. Sessions whose PRs a project's
                                  plan links join the project
    plan ls [--project <project> | --session S]
    plan get <plan>               show the plan and its out-of-date rows
    plan detach <plan>
    plan update <plan>            write the status table between
                                  <!-- sb:status --> and <!-- /sb:status -->
    plan auto <plan> on|off       write the table on its own when it changes,
                                  and apply model updates without asking
    plan propose <plan>           ask the model to rewrite the out-of-date
                                  rows' Status cells now
    plan proposals [--project <project>] [--plan P]
                                  the updates and new rows that wait for you
    plan apply <proposal>         write a proposal into the document
    plan reject <proposal>        drop it. A declined row stays declined

  Issues, open GitHub issues from the sources you pick:
    issues [--mine] [--no-backlog]
                                  list them by bucket: assigned to you, the team's
                                  unassigned, the team's assigned to others, other,
                                  and being worked on by a session. Issues with a
                                  backlog label come last, and --no-backlog leaves
                                  them out. --json marks each with "backlog"
    issues start <owner/name#N> [--preset P] [--project <project>]
                 [--path FOLDER | --host HOST]
                                  start a session on the issue in a worktree on
                                  <branchPrefix><N>-<slug>, with the preset's prompt.
                                  --host starts it on a host of config.json, in the
                                  checkout that the host's repos name
    issues source add|rm <org|owner/name> [--label L] [--person P]
                                  add or remove a source. An org needs a label or
                                  a person
    issues source ls              list the sources
    issues team [--label L]... [--person P]... [--backlog L]...
                                  show or set the labels and logins of your team,
                                  and its backlog labels. --backlog '' clears them
    ref <owner/name#N | URL | #N> [--repo owner/name]
                                  show an issue or PR: its kind, state, title,
                                  author, and labels, and a PR's checks, review,
                                  and mergeability. It reads a session's PR or
                                  the cached issues first, else GitHub. #N needs
                                  --repo

  Work items, from Issues and the sources that config.json's extensions sets up:
    items                         list the sources and their views
    items <source> [--view V] [--refresh]
                                  list a view's items. --refresh reads them again
    items show <source> <item>    show one item: its fields, holder, and body
    items start <source> <item> [--preset P] [--project <project>] [--path FOLDER]
                                  start a session on the item in a worktree, in
                                  manual mode. An item of issues starts as with
                                  issues start. sbd takes start, do, and release
                                  only from the Switchboard app
    items do <source> <item> <action>
                                  run one of the source's actions on the item
    items release <session>       release the session's claim on its item

  Extensions, each a JSON manifest that maps an MCP server to a source of work
  items. sbd refuses every command but the list from inside a session:
    ext                           list the installed extensions and their
                                  settings
    ext add <file> [--yes]        install a manifest, or replace the one with
                                  its id. It prints what the extension can do
                                  and asks for your approval
    ext browse                    list what the marketplaces of config.json's
                                  extensions.marketplaces offer
    ext add <id> [--from <owner/name:path>] [--yes]
                                  install an extension from a marketplace, once
                                  you approve what it can do. --from picks the
                                  marketplace
    ext update [<id>] [--yes]     update one extension from its marketplace, or
                                  each that has an update. It asks when the
                                  permissions, the repository, or the publisher
                                  changed. With an id, it also repairs a damaged
                                  one
    ext approve <id> [--yes]      ask for the approval again
    ext rm <id>                   remove it and its API key or its sign-in
    ext signin <id>               sign in to its server in the browser, for an
                                  extension that needs it. It prints the page's
                                  URL and waits
    ext signout <id>              delete the sign-in from this Mac
    ext on|off <id>               show or hide its source
    ext set <id> <key>=<value>    set one setting. <key>= clears it
    ext set <id> <key>            set the API key, which it reads from stdin

  Self-driving, PostHog's self-driving inbox reports for your reviewers:
    self-driving                  list the cached reports by priority, then age
    self-driving show <id>        read one report from PostHog: its state and
                                  summary
    self-driving refresh          read the list from PostHog now
    self-driving setup [--json]   check the saved key and list the projects and
                                  reviewers it can read
    self-driving key [--check]    check a key that it reads from stdin, or
                                  prompts for, and save it to the login
                                  Keychain. --check only checks it
    self-driving settings [--enable | --disable] [--project N] [--reviewer UUID]...
                         [--tag T]...
                                  show or set the PostHog project, the reviewers
                                  (user UUIDs) whose reports it lists, and the tags of the flags
                                  filter. The key lives in the login Keychain
                                  as switchboard-posthog

  ArgoCD, sbd's login to PostHog's ArgoCD for deploy tracking:
    argocd [status] [--json]      whether sbd is logged in, and as whom. It
                                  exits 1 when it isn't
    argocd login [--json]         log in through the browser. The login lives in
                                  the login Keychain as switchboard-argocd and
                                  lasts 30 days

  Follow-ups, sessions that haven't started:
    followup add <text> [--title T] [--repo owner/name] [--branch B] [--on WHEN]
                 [--after owner/name#N] [--link URL] [--parent S] [--account A]
                                  add one. Without --repo, the current folder's
                                  GitHub repo. --on and --after move it to Needs
                                  you when the time passes or the PR merges
    followup ls                   list follow-ups that haven't started
    followup start <f> [--path FOLDER] [--branch B] [--base REF]
                                  make its worktree and start claude with its text
    followup rm <f> [--resolve <id>]...
                                  remove a follow-up that hasn't started. Each open
                                  to-do needs a --resolve
    followup import [--file F]    add the open items of Followups.md that no
                                  earlier import read

  docket reviews, rows with no terminal:
    docket <pr> [--existing append|overwrite] [--name N] [--project P] [--parent S]
                                  start a docket review of the PR, or track the
                                  one docket has open, and add its row. sb rm
                                  removes the row and leaves docket's review

  Service:
    poll [--all]                  ask GitHub and Depot about the sessions' PRs
                                  now; --all reads every PR, not only those due
    poll --stats                  show the GitHub requests and points since sbd
                                  started, by query and by why each PR was
                                  read, without polling. It leaves out what sbd
                                  asks through the gh command
    sources [--json] [--recheck]  list the sources of PR changes that sbd reads
                                  besides polling, with their state and counts.
                                  --recheck first asks each unavailable source
                                  to try GitHub again
    snapshots [--write]           show how the last start built each session,
                                  from a snapshot or a full replay; --write
                                  first saves a snapshot of every session
    ping                          check that sbd answers
    mcp                           list the shared MCP servers that sbd runs
    mcp-server [--project P]      run the MCP server for Claude on stdin and stdout.
                                  --project limits its tools to the project's sessions
    host [ls]                     list the remote hosts in config.json, each
                                  host's ssh link, and a hogli host's devbox
    host connect <host>           open the host's ssh link and keep it open. An
                                  open link keeps a devbox running. A hogli
                                  host's stopped devbox starts first
    host disconnect <host>        close the host's ssh link. sbd also closes a
                                  hogli host's link after its linkIdleSeconds
                                  with no use, so Coder can stop the devbox
    host setup <host>             start the host's devbox, open its link,
                                  install tmux when it is missing, set up
                                  Switchboard there, then check the host as
                                  doctor does
    host doctor <host>            check the host without opening its link or
                                  starting its devbox. Prints ok, fail, or skip
                                  for each check and exits 1 when one fails
    repo [ls]                     list the repositories that the New Session
                                  sheet offers, most recently used first
    repo add <path>               add the repository that holds the folder. A
                                  worktree adds its main checkout
    auto-mode                     show whether new sessions start in auto mode.
                                  Settings in the Switchboard app changes it
    open-shell [on|off]           show or set whether new sessions open a shell
                                  beside Claude. Sessions that exist keep theirs
    auto-remove                   show how many days a work session stays Done
                                  before sbd removes it, as rm --done --worktree
                                  does, and the last sweep's skips. Off by
                                  default. Settings in the Switchboard app
                                  changes it
    done-worktree                 show whether sbd removes a session's worktree
                                  when the session is marked Done, and each
                                  repository with its own setting. On by
                                  default. Settings in the Switchboard app
                                  changes it, and doneWorktrees in config.json
                                  also holds the repositories
    autocontinue [on|off|status]  send "Claude can continue" sessions their
                                  next step on their own, or show what holds
                                  each one back. Off by default
    activity [on|off|status]      record resume times, the places and commands you
                                  use in the app, terminal waits, and a hash of
                                  each message you send, in a local log that sbd
                                  keeps \(ActivityLog.retentionMs / Attention.dayMs) days. Off by default
    activity report [--since 3d]  summarize the activity log
    activity metrics [--weeks 8]  show weekly metrics, such as the share of Inbox
                                  items you resolved without opening the session
    activity clear                delete the activity log, its daily counts, and
                                  the Inbox items
    profile                       print what you told Switchboard about yourself,
                                  which every session's prompt ends with
    stats [--refresh]             sessions started, PRs merged, PRs reviewed, and the
                                  interventions and tokens of merged sessions,
                                  by day, week, and month
    live [--set N | --unlimited | --next <session>]
                                  list the sessions whose claude runs and the
                                  starts that queue behind the cap, for this Mac
                                  and for each remote host, whose own cap is its
                                  liveCap key, else the top-level liveCap, with
                                  each one's livePriority entry and why each
                                  start waits. --set changes this Mac's cap and
                                  saves it in config.json. --unlimited removes
                                  this Mac's cap and saves liveCap: null in
                                  config.json. --next starts a
                                  stopped session now, stopping the
                                  lowest-priority idle session when the cap is
                                  full, and leaves a running one as it is
    service install|uninstall|status
    version

  A <session> is an id, a unique id prefix, or a unique name. For send, rename,
  and the text forms of wait, note, deny, and answer, every word after the
  session is text, except send's leading --image pairs, so put --json and
  --card before the session. SB_HOME picks the state folder (default ~/.sb).

  On a remote host, ~/.sb/bin/sb runs this Mac's sb through the host's link, in
  a sandbox that reaches only that host's socket. It sees and acts on only the
  host's sessions, and new sessions start on the host. It refuses attach, hook,
  mcp-server, service, rm, cleanup, reclaim, restore, projects, chats, the Manager, and the commands
  that act on this Mac or with its GitHub login. Its output arrives when the
  command ends, which is at most 600 s.

  Wait kinds: ci, review (needs --who), bot-review (needs --who on a GitLab
  merge request), approval, queue, merge, and deploy (--env dev, prod-us,
  prod-eu, or prod) take a PR as --target, or wait on the session's own PR.
  session takes another session as --target and a --state (default done). date
  needs --until (2h, 2026-10-26, or 2026-10-26T09:00). manual takes an
  optional --until that returns it to Needs you, a day later without one.
  reply takes a Slack message link as --target. Leave --target out only when
  the session has exactly one Slack thread among its links, because sb wait
  fails when it has none or several. It resolves when someone other than you
  replies in the thread after the wait was set. A message from a bot id, one
  that starts with B, doesn't resolve it. It needs slack.pollSeconds above 0
  in config.json. --then notify moves the session to Needs you instead of
  resuming it. --then merge (a session wait for ready_to_merge), rm-worktree
  (a session wait for done, or a merge wait on owner/name#N), rm (a session
  wait for done), and report (any kind but manual, with --note, and
  --needs-you for an Inbox item) arm an action that sbd runs when the wait is
  met. Only a Manager conversation, Follow-through, or the Operator chat can
  arm one. The Switchboard app has no control for it yet, so ask a Manager
  conversation to arm it. merge needs the PR's repository in
  operator.mergeRepos in config.json. review, bot-review, and queue take --since WHEN, a past time
  after which a review or a change in Trunk's queue counts, instead of the
  time the wait was set. A wait still open past its recheck time
  (recheckSeconds in config.json) moves the session to Needs you, once no
  background job or subagent of the session runs.
  """

struct Args {
  var positional: [String] = []
  /// Every value of each valued flag, in order, for a flag that repeats.
  var allValues: [String: [String]] = [:]
  /// The last value of each valued flag.
  var values: [String: String] { allValues.compactMapValues(\.last) }
  var switches: Set<String> = []

  /// The old spelling of each flag that sb still reads under its new name. Stored commands use them, such as the
  /// `mcp-server --group <id>` that a running project chat's claude starts its MCP server with.
  static let aliases = ["--group": "--project", "--ungrouped": "--no-project"]

  /// After `literalAfter` positional arguments, every argument is text, even
  /// one that starts with --. Flags for those commands go before the session.
  init(_ argv: ArraySlice<String>, literalAfter: Int = .max) {
    let valued = Set([
      "--branch", "--base", "--name", "--prompt", "--model", "--account", "--until", "--timeout", "--session",
      "--since", "--weeks", "--host", "--every",
      "--id", "--resolve", "--rm", "--card",
      "--title", "--repo", "--on", "--after", "--link", "--parent", "--path", "--file",
      "--to", "--note", "--accept", "--decline", "--undecline", "--existing", "--send", "--pending",
      "--plan", "--text", "--threads", "--wait",
      "--set", "--description", "--artifact", "--kind", "--version", "--limit", "--org", "--next",
      "--preset", "--label", "--person", "--backlog", "--steps",
      "--reason", "--message", "--drop", "--end", "--template-file", "--rubric-file", "--input", "--agent", "--run",
      "--mcp", "--project", "--reviewer", "--tag", "--remind-after", "--remind-again", "--view",
      "--search", "--show", "--forget", "--from", "--request-id",
    ]).union(waitFlags.keys)
    var rest = argv
    while let typed = rest.popFirst() {
      if positional.count >= literalAfter {
        positional.append(typed)
        continue
      }
      let arg = Self.aliases[typed] ?? typed
      if valued.contains(arg) {
        guard let value = rest.popFirst() else { die("\(typed) needs a value") }
        allValues[arg, default: []].append(value)
      } else if arg.hasPrefix("--") {
        switches.insert(arg)
      } else {
        positional.append(arg)
      }
    }
  }

  var json: Bool { switches.contains("--json") }

  /// The value of --limit. It ends `sb` with an error when the value is no positive number.
  var limit: Int? {
    guard let value = values["--limit"] else { return nil }
    guard let limit = Int(value), limit > 0 else { die("--limit needs a positive number") }
    return limit
  }

  func session(_ command: String) -> String {
    guard let s = positional.first else { die("\(command) needs a session") }
    return s
  }

  /// The value of each flag in `flags` that the command line gives, under its request field.
  func strings(_ flags: [String: String]) -> [String: JSON] {
    flags.reduce(into: [:]) { args, flag in
      if let value = values[flag.key] { args[flag.value] = .string(value) }
    }
  }
}

/// Escapes each control character but newline and tab. A refusal
/// from sbd can quote text that Claude wrote.
/// It can quote a manifest or a marketplace too, so the lines are broken as `String.wrapped` says.
func warn(_ message: String) {
  let shown = "sb: \(controlsEscaped(message))".wrapped(columns: terminalColumns(STDERR_FILENO))
  FileHandle.standardError.write(Data("\(shown)\n".utf8))
}

func refuseInsideAgent(_ message: String) {
  guard insideAgent() else { return }
  if insideScriptRunOnly() {
    die(message.replacingOccurrences(of: "inside Claude Code", with: "in a script schedule's run"))
  }
  die(message)
}

func die(_ message: String) -> Never {
  warn(message)
  exit(1)
}

func printJSON(_ value: JSON) {
  print(value.text)
}

let client = Client()

/// The host whose `cli` request runs this `sb`, or nil when it runs on this Mac.
let cliHost = ProcessInfo.processInfo.environment["SB_CLI_HOST"]
/// The folder on the host that the host's `sb` ran in, or nil when this `sb` runs on this Mac.
let cliCwd = cliHost == nil ? nil : ProcessInfo.processInfo.environment["SB_CLI_CWD"] ?? "/"
/// The request id that the host's `sb` picked for `sb new`. The host's `sb` prints it when this `sb`'s output doesn't
/// reach the host.
let cliRequestId = cliHost == nil ? nil : ProcessInfo.processInfo.environment["SB_CLI_REQUEST_ID"]

/// A nil `timeout` waits 60 s.
func call(_ op: String, _ args: [String: JSON] = [:], timeout: TimeInterval? = nil) -> JSON {
  do {
    return try client.call(op, args, timeout: timeout ?? 60)
  } catch {
    die("\(error)")
  }
}

/// Sends `new`. A start that failed on a host, or that got no answer from sbd, can still make its session, so the
/// error names the flag that makes a repeat return that session. An error that sbd answered for a start on this Mac
/// names the session that the start made. A command that has the flag gets only the error.
func startSession(_ args: NewSession, repeating id: String?) -> JSON {
  var args = args
  let sent = id ?? cliRequestId ?? UUID().uuidString
  args.requestId = sent
  do {
    return try client.call("new", JSON(encoding: args).object ?? [:], timeout: 300)
  } catch {
    if id == nil, !(error is APIError) || cliHost != nil || SessionHost.namesRemote(args.host) {
      warn("\(error)")
      die(
        "the session may exist. To try again without making a second one, add --request-id \(sent) to the same command")
    }
    die("\(error)")
  }
}

/// Sends `op`. With --json it prints sbd's answer and returns nil. Otherwise it returns the answer.
func resultUnlessJSON(_ a: Args, _ op: String, _ args: [String: JSON] = [:], timeout: TimeInterval? = nil) -> JSON? {
  let result = call(op, args, timeout: timeout)
  guard !a.json else {
    printJSON(result)
    return nil
  }
  return result
}

/// Sends `op`. With --json it prints sbd's answer and returns nil. Otherwise it returns the answer as a `T`.
func resultUnlessJSON<T: Decodable>(
  _ a: Args, _ op: String, _ args: [String: JSON] = [:], timeout: TimeInterval? = nil, as type: T.Type
) -> T? {
  resultUnlessJSON(a, op, args, timeout: timeout).map { decode($0, as: type) }
}

/// Prints sbd's answer with --json, and otherwise the session that it describes.
func printSessionAnswer(_ a: Args, _ result: JSON) {
  if a.json { printJSON(result) } else { printSession(summary(result)) }
}

func decode<T: Decodable>(_ value: JSON, as type: T.Type) -> T {
  do { return try JSONCoding.convert(value, to: type) } catch { die("can't read sbd's answer: \(error)") }
}

func summary(_ value: JSON) -> SessionSummary { decode(value, as: SessionSummary.self) }

func briefJSON(_ value: JSON) -> JSON {
  do { return try SessionBrief.json(value) } catch { die("can't read sbd's answer: \(error)") }
}

let noSessions = "No sessions. Start one with: sb new <folder>"

func printTable(_ sessions: [SessionSummary]) {
  if sessions.isEmpty {
    print(noSessions)
    return
  }
  let idWidth = max(2, sessions.map(\.id.count).max() ?? 0)
  var lastState: AttentionState?
  for (s, name) in zip(sessions, sessionNameColumn(sessions)) {
    if s.state != lastState {
      if lastState != nil { print("") }
      print(s.state.title)
      lastState = s.state
    }
    let live = s.live ? "●" : "○"
    let todos = s.openTodos.count
    var marker = todos == 0 ? "" : "  [\(todos) to-do\(todos == 1 ? "" : "s")]"
    if let start = s.startBranch { marker += "  [switched from \(start)]" }
    let lead = s.isHighlighted ? "* " : "  "
    print(
      "\(lead)\(live) \(s.id.padding(toLength: idWidth, withPad: " ", startingAt: 0))  \(name)  \(ago(s.since).padding(toLength: 4, withPad: " ", startingAt: 0))  \(s.reasonLine)\(marker)"
        .printable
    )
  }
}

func printSession(_ s: SessionSummary) {
  print("\(s.id)  \(s.name)".printable)
  print("  state:   \(s.state.title): \(s.reasonLine) (\(ago(s.since)))".printable)
  if s.isHighlighted { print("  highlighted: yes") }
  if s.waitsToStart {
    printFollowup(s)
    return printWaitsAndNotes(s)
  }
  if let docket = s.docket {
    printDocket(docket)
    return printWaitsAndNotes(s)
  }
  print(
    "  claude:  \(s.live ? "running, pid \(s.claudePid.map(String.init) ?? "?")" : "stopped")\(s.attached ? ", attached" : "")"
  )
  if let group = s.chat { print("  chat of: project \(group)") }
  if let activity = s.activity { print("  unread:  \(activity.text)") }
  if let group = s.group {
    let description = s.groupDescription.map { ": \($0)" } ?? ""
    print("  project: \(s.groupName ?? group) (\(group))\(description)".printable)
  }
  print("  folder:  \(s.cwd)")
  if let account = s.account { print("  account: \(Account.name(ofFolder: account))") }
  if let agent = s.agent { print("  agent: \(agent.rawValue)") }
  if let mode = s.permissionMode { print("  mode:    \(PermissionMode.title(mode))".printable) }
  if let b = s.branch { print("  branch:  \(b)") }
  if let note = s.branchSwitchNote { print("  warning: \(note)".printable) }
  // printPRBrief prints the PR's goal.
  if let goal = s.goal, s.prBrief?.value.goal == nil { print("  goal:    \(goal)".printable) }
  if let pr = s.pr { print("  pr:      \(pr.line)\(pr.sourceSuffix)  \(pr.url)") }
  if let brief = s.prBrief { printPRBrief(brief.value) }
  if let earlier = s.earlierPRs { print("  earlier PRs: " + earlier.map { "#\($0)" }.joined(separator: ", ")) }
  for issue in s.issues ?? [] {
    print(
      "  issue:   \(issue.label(from: s.pr?.repo, prHost: s.pr?.gitlabHost)) (\(issue.via.title))\(issue.url.map { "  \($0)" } ?? "")"
        .printable)
  }
  if let b = s.board {
    let back = b.back.map { "; \($0.text)" } ?? ""
    print("  column:  \(b.column.title) \(ago(b.since))\(b.line.map { "; \($0)" } ?? "")\(back)".printable)
  }
  if let owners = s.pr?.codeOwners { print("  owners:  \(owners.text(separator: "; "))".printable) }
  if let run = s.pr?.depot { print("  depot:   \(run.line)".printable) }
  for d in s.dependencies ?? [] {
    var deploy = ""
    if d.deploy {
      deploy = d.deployed == true ? ", deployed" : ", deploy"
      if let service = d.service { deploy += " of \(service)" }
      deploy += d.environmentsSuffix
      if let problem = d.problem { deploy += "; \(problem)" }
    }
    let session = d.session.map { " (session \($0))" } ?? ""
    print(
      "  depends: \(d.label(from: s.pr?.repo ?? d.repo)) \(d.state?.rawValue.lowercased() ?? "unknown")\(deploy)\(session)"
    )
  }
  if let stack = s.stack { print("  stack:   \(stack.line())") }
  for p in s.plans ?? [] { printPlan(p, indent: "  ") }
  for a in (s.artifacts ?? []).newestFirst { print("  artifact: \(a.title)  \(a.url)  (\(a.caption()))".printable) }
  for l in (s.links ?? []).reversed() { print(linkLine(l)) }
  if s.agent == .codex {
    print("  codex thread: \(s.claudeSessionId.isEmpty ? "none until the first prompt" : s.claudeSessionId)".printable)
  } else {
    print("  claude session: \(s.claudeSessionId)".printable)
  }
  if let r = s.lastReply { print("  last reply: \(oneLine(r, max: 200))".printable) }
  for line in s.doneWorktreeLines { print("  \(line)") }
  printPause(s)
  printAtTurnEnd(s)
  printQueue(s)
  printWaitsAndNotes(s)
  printSchedules(s)
}

/// The sessions that `sb import` can import, grouped by repo. ● marks a
/// session that a claude runs now, which imports once that claude exits.
func printImportable(_ list: ImportList, repo: String? = nil) {
  let titleWidth = 40
  if list.sessions.isEmpty { print("No Claude sessions to import\(list.hidden > 0 ? " in a worktree" : "").") }
  for (i, group) in list.groups.enumerated() {
    if i > 0 { print("") }
    print(group.title.printable)
    for s in group.sessions {
      let title = oneLine(s.title, max: titleWidth).padding(toLength: titleWidth, withPad: " ", startingAt: 0)
      let account = (s.account as NSString).abbreviatingWithTildeInPath
      print("  \(s.running ? "●" : "○") \(s.idPrefix)  \(title)  \(s.summary), \(account)".printable)
    }
  }
  if list.hidden > 0 {
    let command = "sb import --all" + (repo.map { " --repo \(shellWord($0))" } ?? "")
    print("\n\(list.hidden) more outside a worktree. List them with: \(command)".printable)
  }
  if list.sessions.contains(where: \.running) {
    print("● claude runs the session now. Exit it there, or stop its background job, then import it.")
    if list.sessions.contains(where: \.stoppable) { print("  Import an idle one with --stop to exit its claude.") }
  }
}

/// Sends `op` for `session`, or for the session that `a` names when `session` is nil, and prints the answer.
func sessionCommand(_ op: String, _ a: Args, session: String? = nil, extra: [String: JSON] = [:]) {
  var args = extra
  args["session"] = .string(session ?? a.session(op))
  printSessionAnswer(a, call(op, args))
}

// MARK: Commands

/// Forwards a Claude Code hook payload to sbd and prints sbd's answer. It
/// prints nothing and exits 0 when sbd is down, because Claude Code shows a
/// failed hook in the conversation. Inside a schedule's run, it sends nothing, as `ScheduleRun.hookSession` says.
func hook() -> Never {
  let input = FileHandle.standardInput.readDataToEndOfFile()
  let env = ProcessInfo.processInfo.environment
  guard let session = ScheduleRun.hookSession(env), let payload = try? JSONCoding.decoder.decode(JSON.self, from: input)
  else {
    exit(0)
  }
  // The timeout stays below the 30 s hook timeout in the session's claude-settings.json. A
  // PermissionRequest waits for its card's answer until Claude Code's own
  // timeout ends the hook.
  let held = payload["hook_event_name"]?.string == "PermissionRequest"
  let timeout = held ? TimeInterval(Card.holdSeconds + 60) : 25
  if let answer = try? client.call("hook", ["session": .string(session), "payload": payload], timeout: timeout),
    answer.object?.isEmpty == false
  {
    print(answer.text)
  }
  exit(0)
}

func attach(_ a: Args) -> Never {
  let id = a.session("attach")
  let pane: Pane = a.switches.contains("--shell") ? .shell : .claude
  let terminals: Terminals
  do { terminals = try client.open(id) } catch { die("\(error)") }
  if let problem = terminals.routeProblem { die("can't attach to \(id): \(problem)") }
  if pane == .shell { _ = call("shell", ["session": .string(id), "open": .bool(true)]) }
  let command = terminals.attachCommand(pane)
  let argv = command.map { strdup($0) } + [nil]
  execv(command[0], argv)
  die("can't run \(command[0]): \(UnixSocket.errnoText())")
}

/// Opens the session's `switchboard://session/<id>` link. When this sb sits in
/// a Switchboard app, `open -a` sends the link to that app, so Launch Services
/// can't pick one of the build/Switchboard.app copies in the checkouts.
func focus(_ a: Args) -> Never {
  let result = call("get", ["session": .string(a.session("focus"))])
  let s = summary(result)
  let app = AppBundle.containing(executable: ownExecutable())
  // SB_OPEN lets a test keep `focus` away from Launch Services.
  let open = ProcessInfo.processInfo.environment["SB_OPEN"] ?? "/usr/bin/open"
  let opened: CommandResult
  do {
    opened = try runCommand(open, (app.map { ["-a", $0.path] } ?? []) + [SessionLink.url(for: s.id).absoluteString])
  } catch { die("can't open Switchboard: \(error)") }
  guard opened.status == 0 else { die("can't open Switchboard: \(opened.problem)") }
  if a.json { printJSON(result) } else { printSession(s) }
  exit(0)
}

func watch(_ a: Args) -> Never {
  let id = a.session("watch")
  guard let until = a.values["--until"], let state = AttentionState(rawValue: until) else {
    die("watch needs --until with one of: \(AttentionState.allCases.map(\.rawValue).joined(separator: ", "))")
  }
  let deadline = Date().addingTimeInterval(Double(a.values["--timeout"] ?? "60") ?? 60)
  while true {
    let s = summary(call("get", ["session": .string(id)]))
    if s.state == state {
      if a.json { printJSON((try? JSON(encoding: s)) ?? .null) } else { printSession(s) }
      exit(0)
    }
    if Date() > deadline { die("\(id) is \(s.state.rawValue), not \(state.rawValue), after the timeout") }
    usleep(200_000)
  }
}

/// Prints the newest events, or the events after --since, and with --follow
/// keeps printing new ones. --kind, which repeats, prints only those kinds.
func events(_ a: Args) -> Never {
  var cursor = EventCursor(
    since: a.values["--since"].flatMap(Int64.init), session: a.values["--session"], kinds: a.allValues["--kind"],
    full: a.switches.contains("--full"), all: a.switches.contains("--all"))
  let limit = a.limit
  if cursor.all, limit != nil { die("pass --all or --limit, not both") }
  while true {
    let list: [Event]
    do { list = try cursor.next(limit: limit) } catch { die("\(error)") }
    for e in list {
      if a.json {
        printJSON((try? JSON(encoding: e)) ?? .null)
      } else {
        let detail =
          e.data["tool_name"]?.string ?? e.data["prompt"]?.string ?? e.data["last_assistant_message"]?.string ?? e.data[
            "text"]?.string ?? ""
        let from = e.data["from"]?.string.map { "from \($0): " } ?? ""
        print("\(e.id)  \(e.session)  \(e.kind)  \(from)\(oneLine(detail, max: 80))".printable)
      }
    }
    if !a.switches.contains("--follow") { exit(0) }
    fflush(stdout)
    #if os(Linux)
      // sb ignores SIGPIPE on Linux, so a write to a closed stdout fails there instead of ending sb.
      if ferror(stdout) != 0 { exit(1) }
    #endif
    usleep(500_000)
  }
}

let label = "com.haacked.switchboard.sbd"
// SB_LAUNCH_AGENTS lets a test keep `service` away from the real folder.
let launchAgentsFolder = (ProcessInfo.processInfo.environment["SB_LAUNCH_AGENTS"] ?? "~/Library/LaunchAgents")
  .expandingTilde
let plistPath = "\(launchAgentsFolder)/\(label).plist"

func service(_ a: Args) {
  let uid = getuid()
  // SB_LAUNCHCTL lets a test keep `service` away from the real launchd.
  let launchctl = ProcessInfo.processInfo.environment["SB_LAUNCHCTL"] ?? "/bin/launchctl"
  #if os(Linux)
    if ["install", "uninstall"].contains(a.positional.first), !FileManager.default.isExecutableFile(atPath: launchctl) {
      die("sb service needs launchd, which Linux doesn't have. Run sbd instead")
    }
  #endif
  func launch(_ args: [String]) { _ = try? runCommand(launchctl, args) }
  switch a.positional.first {
  case "install":
    let sbd = siblingExecutable("sbd")
    guard FileManager.default.isExecutableFile(atPath: sbd) else { die("no sbd next to sb at \(sbd)") }
    var plist: [String: Any] = [
      "Label": label, "ProgramArguments": [sbd], "RunAtLoad": true, "KeepAlive": true,
      "StandardErrorPath": client.home.log, "StandardOutPath": client.home.log, "ProcessType": "Interactive",
    ]
    if ProcessInfo.processInfo.environment["SB_HOME"] != nil {
      plist["EnvironmentVariables"] = ["SB_HOME": client.home.path]
    }
    do {
      try client.home.create()
      try FileManager.default.createDirectory(atPath: launchAgentsFolder, withIntermediateDirectories: true)
      let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
      try data.write(to: URL(fileURLWithPath: plistPath))
    } catch { die("can't write \(plistPath): \(error)") }
    launch(["bootout", "gui/\(uid)/\(label)"])
    // bootout returns while the old sbd still handles SIGTERM. launchd keeps the service loaded until the
    // process exits. A bootstrap before then fails with "5: Input/output error". launchd kills the process
    // after the job's exit timeout. The plist sets no ExitTimeOut, so the system default applies. The 30 s
    // wait is meant to outlast that default. SB_SERVICE_STOP_WAIT lets a test shorten the wait.
    let stopWait = ProcessInfo.processInfo.environment["SB_SERVICE_STOP_WAIT"].flatMap(TimeInterval.init) ?? 30
    let stopping = ProcessInfo.processInfo.systemUptime
    while case let left = stopWait - (ProcessInfo.processInfo.systemUptime - stopping), left > 0 {
      // print exits 113 when launchd has no service with the label. A print that fails to start or times out
      // leaves the service's state unknown.
      if let probe = try? runCommand(launchctl, ["print", "gui/\(uid)/\(label)"], timeout: min(5, left)),
        !probe.timedOut, probe.status == 113
      {
        break
      }
      usleep(100_000)
    }
    let bootstrap: CommandResult
    do { bootstrap = try runCommand(launchctl, ["bootstrap", "gui/\(uid)", plistPath]) } catch {
      die("can't run \(launchctl): \(error)")
    }
    guard bootstrap.status == 0 else {
      let output = (bootstrap.stderr + bootstrap.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
      die("launchctl bootstrap failed" + (output.isEmpty ? "" : ": \(output)"))
    }
    // sbd opens its socket only after it loads every session. A rebuild makes every snapshot unusable, so the
    // first start after an update replays every event. That took about 10 s for 57,000 events.
    // SB_SERVICE_WAIT lets a test shorten the wait.
    let wait = ProcessInfo.processInfo.environment["SB_SERVICE_WAIT"].flatMap(TimeInterval.init) ?? 60
    let start = Date()
    var told = false
    while case let elapsed = Date().timeIntervalSince(start), elapsed < wait {
      if (try? client.call("ping", timeout: 1)) != nil {
        print("sbd runs as a launchd agent (\(label)), with state in \(client.home.path)")
        return
      }
      if !told && elapsed >= 2 {
        print("waiting for sbd to load its sessions…")
        fflush(stdout)
        told = true
      }
      usleep(100_000)
    }
    die("sbd did not answer. See \(client.home.log)")
  case "uninstall":
    launch(["bootout", "gui/\(uid)/\(label)"])
    try? FileManager.default.removeItem(atPath: plistPath)
    print("removed the launchd agent \(label)")
  case "status":
    let installed = FileManager.default.fileExists(atPath: plistPath)
    let ping = try? client.call("ping", timeout: 2)
    print("launchd agent: \(installed ? plistPath : "not installed")")
    print(
      "sbd: \(ping.map { "running, pid \($0["pid"]?.int ?? 0), \(client.home.socket)" } ?? "not answering on \(client.home.socket)")"
    )
  default:
    die("usage: sb service install|uninstall|status")
  }
}

// MARK: Dispatch

var argv = CommandLine.arguments.dropFirst()
guard let command = argv.popFirst() else {
  print(usage)
  exit(0)
}
// sbd sets SB_CLI_HOST when it runs sb for a host's `cli` request. Its sandbox keeps these commands from acting
// on this Mac. They refuse here first, with a message that names the reason.
if let host = cliHost, ["attach", "hook", "mcp-server", "service"].contains(command) {
  die("sb \(command) doesn't run through \(host)'s sb")
}
// `Args` reads `--plan` as a valued flag. It would then die on a trailing
// `--plan` or swallow the next argument. `new` and `spawn` refuse it here.
if ["new", "spawn"].contains(command), argv.contains("--plan") {
  die("use --plan-mode to start in plan mode. --plan names a plan document")
}
// Scripts and running sessions can still call the removed commands with flags that `Args` doesn't know.
if ["snooze", "unsnooze"].contains(command) {
  die("sb \(command) is gone. Use sb pause <session> --until WHEN, and sb resume <session>")
}
// The text of these commands is everything after the session. All but
// `send`, `rename`, and `explain` read flags instead when the word after the
// session is one. `send` reads its leading --image pairs itself, in Send.swift,
// and `explain` its leading --json, in Ask.swift.
let flagsAfterSession = ["wait", "note", "deny", "answer", "schedule"]
// `group` and `groups` are the old words. A running session's system prompt still tells Claude to run sb group show.
let projectCommands = ["project", "projects", "group", "groups"]
var a = Args(
  argv, literalAfter: (["send", "rename", "choose", "explain"] + flagsAfterSession).contains(command) ? 1 : .max)
// The text of `sb project note` and `sb project describe` is everything after the
// project. `describe` reads flags instead when the word after the project is
// `--clear` or `--json`.
if projectCommands.contains(command), ["note", "describe"].contains(argv.first) {
  a = Args(argv, literalAfter: 2)
  if argv.first == "describe", a.positional.count > 2, ["--clear", "--json"].contains(a.positional[2]) {
    a = Args(argv)
  }
}
if flagsAfterSession.contains(command), a.positional.count > 1, a.positional[1].hasPrefix("--") { a = Args(argv) }
if ["schedule", "schedules"].contains(command), scheduleSubcommands.contains(a.positional.first ?? "") {
  a = Args(argv)
}

switch command {
case "hook":
  hook()
#if DEBUG
  case "test-proxy":
    guard let socket = a.positional.first else { die("test-proxy needs a socket path") }
    testProxy(socket)
#endif
// A removed session has no org, so `--removed` ignores `--org` and `--local`.
case "ls" where a.switches.contains("--removed"), "list" where a.switches.contains("--removed"):
  let result = call("removed-ls")
  if a.json {
    printJSON(result)
  } else {
    for r in decode(result, as: [RemovedSession].self) {
      print("\(r.id)  \(r.name)  removed \(ago(r.removed)) ago".printable)
    }
  }
case "ls", "list":
  let result = call("ls")
  var filter = SessionFilter(org: OrgFilter(list: (a.allValues["--org"] ?? []).joined(separator: ",")))
  if a.switches.contains("--local") { filter.org.insert(OrgFilter.localKey) }
  let groupRefs = (a.allValues["--project"] ?? []).flatMap(splitList)
  if !groupRefs.isEmpty || a.switches.contains("--no-project") {
    let groups = decode(call("group-ls"), as: GroupList.self).groups
    let items = groups.map { (id: $0.id, name: $0.name) }
    do {
      filter.group = GroupFilter(keys: try groupRefs.map { try resolveRef($0, "project", items) })
    } catch {
      die("\(error)")
    }
    if a.switches.contains("--no-project") { filter.group.insert(GroupFilter.ungroupedKey) }
    filter.knownGroups = Set(groups.map(\.id))
  }
  let brief = a.switches.contains("--brief")
  if a.json && filter.isAll {
    printJSON(brief ? briefJSON(result) : result)
  } else {
    let shown = decode(result, as: [SessionSummary].self).filter(filter.shows)
    if a.json {
      let ids = Set(shown.map(\.id))
      let list = JSON.array((result.array ?? []).filter { $0["id"]?.string.map(ids.contains) ?? false })
      printJSON(brief ? briefJSON(list) : list)
    } else {
      let listed = shown.filter(\.kind.listedBySbLs)
      if brief {
        if listed.isEmpty { print(noSessions) }
        for s in listed { print(s.briefLine) }
      } else {
        printSessionList(listed, filter: filter)
      }
      warnPollHealth()
    }
  }
case "new" where asksForLocalStart(a):
  // The box's folders name nothing on this Mac, so the argument is a repository.
  guard let repository = a.positional.first else { die("new needs the owner/name of a repository with --host local") }
  askLocalStart(a, repository: repository)
case "new":
  guard let path = a.positional.first else { die("new needs a folder") }
  // With --host, the folder is on the host, which resolves its ~. sb passes it as typed.
  let host = a.values["--host"]
  let folder =
    cliCwd.map { SessionHost.hostFolder(path, cwd: $0) }
    ?? (SessionHost.namesRemote(host) ? path : URL(fileURLWithPath: path.expandingTilde).path)
  let args = NewSession(
    path: folder, branch: a.values["--branch"], base: a.values["--base"], name: a.values["--name"],
    worktree: a.switches.contains("--worktree"),
    prompt: a.values["--prompt"], model: a.values["--model"],
    parent: author == .claude ? ProcessInfo.processInfo.environment["SB_SESSION_ID"] : nil,
    account: a.values["--account"], group: a.values["--project"],
    autoMode: a.switches.contains("--no-auto") ? false : nil, planMode: planMode(a), host: host)
  printSessionAnswer(a, startSession(args, repeating: a.values["--request-id"]))
case "spawn":
  spawn(a)
case "account", "accounts":
  account(a)
case "usage":
  usageCommand(a)
case "manager":
  manager(a)
case "ask":
  askCommand(a)
case "operator":
  operatorCommand(a)
case "get", "show":
  if a.switches.contains("--brief") {
    let result = call("get", ["session": .string(a.session("get"))])
    if a.json { printJSON(briefJSON(result)) } else { print(summary(result).briefLine) }
  } else {
    sessionCommand("get", a)
  }
case "brief":
  briefCommand(a)
case "focus":
  focus(a)
case "open":
  if a.switches.contains("--terminals") {
    printJSON(call("open", ["session": .string(a.session("open")), "terminals": true]))
  } else {
    sessionCommand("open", a)
  }
case "stop":
  sessionCommand("stop", a)
case "pause" where a.switches.contains("--keep-waiting"):
  pauseKeepWaitingCommand(a)
case "pause" where a.values["--remind-again"] != nil || a.switches.contains("--clear-reminder"):
  pauseReminderCommand(a)
case "pause":
  targetCommand(
    "pause", a,
    flags: ["--until": "until", "--reason": "reason", "--message": "message", "--remind-after": "remindAfter"])
case "resume":
  targetCommand("resume", a, flags: ["--message": "message", "--prompt": "prompt"])
case "done":
  sessionCommand("done", a, extra: ["done": .bool(true)])
case "undone":
  sessionCommand("done", a, extra: ["done": .bool(false)])
case "wait":
  waitCommand(a)
case "note":
  noteCommand(a)
case "link":
  linkCommand(a)
case "schedule", "schedules":
  scheduleCommand(a)
case "shell":
  let open = a.switches.contains("--open")
  guard open != a.switches.contains("--close") else { die("shell needs --open or --close") }
  sessionCommand("shell", a, extra: ["open": .bool(open)])
case "rename":
  guard a.positional.count >= 2 else { die("rename needs a session and a name") }
  sessionCommand("rename", a, extra: ["name": .string(a.positional.dropFirst().joined(separator: " "))])
case "issue":
  let clear = a.switches.contains("--clear")
  guard a.positional.count == (clear ? 1 : 2) else { die("issue needs a session and an issue, or --clear") }
  sessionCommand("issue", a, extra: clear ? ["clear": .bool(true)] : ["issue": .string(a.positional[1])])
case "parent":
  parentCommand(a)
case "send" where a.values["--pending"] != nil:
  awaitGroupMessage(a, id: a.values["--pending"]!)
case "send" where a.values["--project"] != nil:
  sendGroup(a, group: a.values["--project"]!)
case "send":
  sendCommand(a)
case "rm" where a.switches.contains("--keep"):
  let other =
    ["--done", "--worktree", "--delete-branch", "--delete-remote-branch"].filter(a.switches.contains)
    + (a.values["--resolve"] == nil ? [] : ["--resolve"])
  if let flag = other.first { die("--keep and \(flag) conflict") }
  sessionCommand("rm-keep", a, session: a.session("rm --keep"))
case "rm" where a.switches.contains("--done"):
  removeDone(a)
case "rm":
  var args: [String: JSON] = [
    "session": .string(a.session("rm")), "worktree": .bool(a.switches.contains("--worktree")),
    "branch": .bool(a.switches.contains("--delete-branch")),
    "remote_branch": .bool(a.switches.contains("--delete-remote-branch")),
  ]
  addResolveFlags(a, to: &args)
  // sbd answers the removal of a self-driving session after PostHog answers its attach and release, each up to 30 s.
  // For a session on a per-session box, sbd answers after `coder list` finishes.
  let t = HostTimeouts.self
  let result = call("rm", args, timeout: max(180, t.coderSeconds + t.slackSeconds))
  if a.json {
    printJSON(result)
  } else if result["removes_at_turn_end"] != nil {
    print((result["note"]?.string ?? "").printable)
  } else {
    print("removed \(result["removed"]?.string ?? "")")
    if let box = result["box"]?.string { print(box) }
    if let saved = result["saved_files"]?.string { print(saved.printable) }
  }
case "merge":
  merge(a)
case "review":
  review(a)
case "ack":
  acknowledge(a)
case "highlight":
  highlightCommand(a)
case "cleanup":
  let result = call("cleanup", ["session": .string(a.session("cleanup"))], timeout: 300)
  if a.json { printJSON(result) } else { print("cleaned up \(result["cleaned"]?.string ?? "")") }
case "reclaim":
  reclaimCommand(a)
case "restore":
  restoreCommand(a)
case "import":
  do {
    let repo = a.values["--repo"]
    if a.positional.isEmpty {
      let list = try client.importable(all: a.switches.contains("--all"), repo: repo)
      if let repo, !list.repos.contains(repo) {
        let known =
          list.repos.isEmpty ? "No repo has one." : "Repos with sessions: \(list.repos.joined(separator: ", "))."
        die("no Claude session to import in a repo named \(repo). \(known)".printable)
      }
      if a.json { printJSON(try JSON(encoding: list)) } else { printImportable(list, repo: repo) }
      exit(0)
    }
    if repo != nil { die("--repo narrows the listing, so it does not go with a session to import") }
    let stop = a.switches.contains("--stop") ? a.positional : []
    let r = try client.importSessions(a.positional, name: a.values["--name"], stop: stop)
    if a.json { printJSON(try JSON(encoding: r)) } else { r.imported.forEach(printSession) }
    r.refused.forEach { warn($0.reason.printable) }
    exit(r.refused.isEmpty ? 0 : 1)
  } catch {
    die("\(error)")
  }
case "attach":
  attach(a)
case "screen":
  let result = call(
    "screen",
    [
      "session": .string(a.session("screen")), "pane": .string(a.switches.contains("--shell") ? "shell" : "claude"),
      "colors": .bool(a.switches.contains("--colors")),
    ])
  print(result.string ?? "")
case "watch":
  watch(a)
case "events":
  events(a)
case "cards":
  cards(a)
case "triage":
  triage(a)
case "next":
  next(a)
case "audit":
  audit(a)
case "choose":
  choose(a)
case "decide":
  decide(a)
case "reply":
  replyCommand(a)
case "explain":
  explainCommand(a)
case "context":
  contextCommand(a)
case "slash":
  slashCommand(a)
case "summary":
  summaryCommand(a)
case "draft":
  draftCommand(a)
case "allow", "deny", "answer":
  answer(command, a)
case "mcp":
  mcp(a)
case "mcp-server":
  mcpServer(a)
case "host":
  host(a)
case "repo", "repos":
  repo(a)
case "autocontinue":
  autoContinue(a)
case "auto-mode":
  autoMode(a)
case "open-shell":
  openShell(a)
case "auto-remove":
  autoRemove(a)
case "done-worktree":
  doneWorktree(a)
case "activity":
  activity(a)
case "profile":
  profile(a)
case "stats":
  stats(a)
case "live":
  live(a)
case _ where projectCommands.contains(command):
  group(a)
case "chat":
  chat(a)
case "plan", "plans":
  plan(a)
case "docket":
  docket(a)
case "followup", "followups":
  followup(a)
case "issues":
  issues(a)
case "self-driving":
  selfDriving(a)
case "items":
  items(a)
case "ext":
  ext(a)
case "argocd":
  argoCD(a)
case "ref":
  refCommand(a)
case "sources":
  let result = call("sources", ["recheck": .bool(a.switches.contains("--recheck"))])
  if a.json {
    printJSON(result)
  } else {
    for line in decode(result, as: PRSources.self).lines(now: nowMs()) { print(line) }
  }
case "poll" where a.switches.contains("--stats"):
  let result = call("poll", ["stats": true])
  if a.json { printJSON(result) } else { printPollStats(result) }
case "poll":
  let result = call("poll", ["all": .bool(a.switches.contains("--all"))], timeout: 300)
  if a.json {
    printJSON(result)
  } else {
    let n = { (key: String) in result[key]?.int ?? 0 }
    print(
      "read \(n("polled")) PRs and looked up \(n("lookups")) in \(n("requests")) requests for \(n("points")) points")
    if n("depotRequests") > 0 { print("read \(n("depotRuns")) Depot runs in \(n("depotRequests")) requests") }
    if n("trunkRuns") > 0 { print("read \(n("trunkRuns")) PRs from trunk") }
  }
  if let error = result["depotError"]?.string { warn(error) }
  if let error = result["trunkError"]?.string { warn(error) }
  if let error = result["codeOwnersError"]?.string { warn(error) }
  if let error = result["issuesError"]?.string { warn(error) }
  if let error = result["error"]?.string { die(error) }
case "snapshots":
  let result = call("snapshots", ["write": .bool(a.switches.contains("--write"))], timeout: 60)
  if a.json {
    printJSON(result)
  } else {
    for row in result.array ?? [] {
      print("\(row["session"]?.string ?? "")  \(row["loaded"]?.string ?? "")")
    }
  }
case "ping":
  let result = call("ping", timeout: 5)
  if a.json {
    printJSON(result)
  } else {
    print(
      "sbd \(result["version"]?.string ?? "") runs with pid \(result["pid"]?.int ?? 0), state in \(result["home"]?.string ?? "")"
    )
    if let trunk = result["trunk"]?.string { print("trunk: \(trunk)") }
  }
case "service":
  service(a)
case "version", "--version":
  print("sb \(Version.text)")
case "help", "--help", "-h":
  print(usage)
default:
  die("unknown command \(command)\n\(usage)")
}
