# Extensions

An extension adds a tab to Switchboard that lists the work items of another tool, such as its tickets or bugs. You can start a Claude Code session from an item. An extension is one JSON file, called its manifest. The manifest names an MCP server on the web and says which of its tools `sbd`, Switchboard's background service, calls to list the items, to show one, and to change one. An extension holds no code.

- [Install an extension](#install-an-extension)
- [Start an item on your devbox](#start-an-item-on-your-devbox)
- [What you approve](#what-you-approve)
- [Settings and sign-in](#settings-and-sign-in)
- [Update an extension](#update-an-extension)
- [Reorder, turn off, or remove an extension](#reorder-turn-off-or-remove-an-extension)
- [A worked example](#a-worked-example), from a manifest to an installed extension
- [The manifest](#the-manifest), with what each key does
- [The marketplace file](#the-marketplace-file), and how to publish an extension

## Install an extension

An extension comes from a marketplace or from a file on your Mac. A marketplace is a list of extensions in a GitHub repository, which `sbd` reads with your `gh` login. Run `gh auth login` first if you aren't signed in.

**In the app:**

1. Click the **+** button after the tabs of the main window. In a narrow window it is hidden while a session shows, so choose a tab first.
2. Click **Browse Extensions…** and then **Install** next to an extension. For a manifest on your Mac, click **Add from File…** and choose the file.
3. Read the sheet that opens. It lists [what the extension can do](#what-you-approve) and where it comes from. **Approve and Install** works once you have scrolled to the end of the list, and no sooner than a second after the sheet opens. Until you click it, nothing is installed.
4. Open the extension's tab. When the extension needs a value or a sign-in from you, the tab shows **Open Settings…** or **Sign In**.

**In a terminal:**

```
sb ext browse               # lists what the marketplaces offer
sb ext add acme.bugs        # installs an extension of a marketplace, by its id
sb ext add ./tickets.json   # installs a manifest on your Mac
sb ext                      # lists the installed extensions and what each one still needs
sb items acme.bugs          # lists the extension's items
```

`sb ext add <id>` asks for your approval first and installs nothing when you say no. `sb ext add <file>` installs the manifest and then asks. When you say no there, the extension stays installed, but `sbd` calls none of its tools until you approve it with `sb ext approve <id>`. [The sb command](cli.md) lists every `sb ext` command, and says [how sb picks between a file and an id](cli.md#extensions-from-a-marketplace).

A session can list your extensions with `sb ext`. `sbd` refuses every other `sb ext` command that it can trace to a session. It can't tell a process that left its session from your own terminal, so this doesn't stop a session that sets out to get around it. `sb ext` and Settings ▸ Extensions show every installed extension and whether you approved it.

## Start an item on your devbox

A click on Start starts the session on this Mac. With a shared `hogli` devbox in [`hosts`](remote-hosts.md), the arrow beside Start also offers **Start on Devbox**, or a `Start on <host name>` item for each of several devboxes. The session there gets the same link to the item, first message, branch, project, and manual mode, and the tracker hears the same about it. **Start on Devbox** uses the same first message or preset as the Start button, and picking another preset from the menu starts on this Mac. It starts in the checkout that the devbox's `repos` name for the item's repository.

- **When it is disabled:** the item names no repository, the devbox's `repos` lack it, or the extension gives its sessions its MCP server. The menu says which.
- **When the devbox is stopped:** `sbd` starts it and tells the tracker nothing. Start the item again once it runs. With `"autoStart": false` on the host, start the devbox yourself with `sb host connect <host>`.
- **What `sbd` checks first:** that the devbox runs, that the checkout is there, that the item's branch and its worktree folder aren't, and that git can make the branch. git can't make `main/ticket-1` in a checkout with a branch `main`. Then `sbd` reads the item again, in case someone took it meanwhile, or its repository changed, and checks once more that the devbox answers and the branch is free. It tells the tracker about the session only after that. If you change the extension, or sign in to it or out of it, while `sbd` waits for the devbox, `sbd` starts nothing, and you start the item again.
- **When the first message is too long:** `sbd` refuses a first message of 128 KiB or more on a devbox. This Mac takes up to 512 KiB.
- **Take Over…** starts the session on this Mac. If you last tried to start the item on a devbox since the app opened, it asks whether to use that devbox or this Mac.
- **When the devbox stops answering while claude starts:** `sbd` keeps the session, and the item if the extension took it in the tracker. The error names the session. Open it to check that claude has its first message.

## What you approve

`sbd` makes no call to an extension's server until you approve the extension's permissions. The approval covers this set, and the app and `sb` show all of it before they ask:

- the server's URL
- the kind of sign-in: the header that carries the API key, or the `clientId` and `callbackPort` of a sign-in in the browser
- the name that `sbd` gives the server as its own, the headers that it adds to its requests, and the tool that runs all the other tools, when the manifest sets one of these
- each tool that `sbd` calls, with its arguments and when it calls it: for which view, for an item's details, for which action and whether the action asks first, or for which event of a session
- the state that an item needs before it starts or before an action runs, where the page that an action opens comes from, and an item's link and its repository, when the manifest writes a part of them
- whether your sessions get the server too, with every tool that it has
- the first message of a session that starts from an item, and the note that every such message holds
- the default value of each setting that has one
- that sessions on your hosts can't read the items, when the manifest says so
- for an extension that [tells its tracker about your sessions](#what-the-tracker-hears-about-a-session): where the values in those calls come from, what `sbd` compares before it takes an item or gives it back, how it tells a claim of its own and a claim of yours, and which of the server's errors mean that it refused the start

For an extension of a marketplace, you also see the publisher, the marketplace, the repository, the path, and the commit. The marketplace's owner writes the publisher's name, and Switchboard doesn't check it. `sbd` does check that the commit is on the repository's default branch. `sbd` installs exactly the file that you saw. It refuses when the marketplace's entry or the file changed before you approved.

An update asks again when any part of the set changes, and when the publisher or the repository changes. An update that changes only something else installs without a question. Examples are the version, the description, the title of a view, and, in an extension that tells its tracker nothing, the part of the answer that an item's title comes from.

`sbd` refuses a manifest whose tools, arguments, or first message hold an invisible character, because you couldn't see it when you approve.

## Settings and sign-in

In the app, the gear in the extension's row of the **+** popover opens [Settings ▸ Extensions](settings.md#extensions), where you fill in its settings, enter its API key, and sign in or out.

In a terminal:

```
sb ext set acme.tickets team=infra   # sets a setting; team= clears it, so its default counts again
sb ext set acme.bugs token           # asks for the API key, or reads it from stdin
sb ext signin <id>                   # opens the sign-in page in your browser, and waits
sb ext signout <id>                  # deletes the sign-in and the saved items
```

`sbd` keeps an API key or a sign-in in your login Keychain, and never in `config.json`. An extension has one or the other, or neither.

## Update an extension

`sbd` never updates an extension by itself. It looks for updates when you open the **+** popover or Settings ▸ Extensions, and when you run `sb ext browse` or `sb ext update`.

- **In the app:** an extension with an update shows **Update**. The approval sheet opens only when the update has to [ask again](#what-you-approve), and it marks each change as Added or Removed.
- **In a terminal:** `sb ext update` updates every extension that has an update, and `sb ext update <id>` updates one. [The sb command](cli.md#extensions-from-a-marketplace) says how to read the question that it asks.

Until you approve an update that asks, the old version stays and keeps working.

An extension from a file gets no updates. Add the new file to replace it. In the app, **Add from File…** changes nothing until you approve. `sb ext add <file>` replaces the manifest at once, and when the new one asks for other permissions, `sbd` makes no call until you approve them. A file can also replace an extension that came from a marketplace, which then gets no more updates.

When `sb ext` says that a manifest isn't the one that you installed, `sb ext update <id>` shows you the permissions again and then installs it again.

## Reorder, turn off, or remove an extension

- **Reorder:** drag a row in the **+** popover, or right-click it and choose **Move Up** or **Move Down**. `sb ext` has no command for the order. Without the app, set [`extensions.order`](settings.md) in `config.json` and restart `sbd`.
- **Turn off:** use the switch in the row, or `sb ext off <id>`. The tab goes away, and `sbd` stops reading the items. The approval, the settings, and the sign-in stay for `sb ext on <id>`.
- **Remove:** click the gear in the row and then **Remove…**, or run `sb ext rm <id>`, which asks nothing. Both delete the manifest, the settings, the API key or sign-in, and the saved items. Sessions that you started from its items stay. When the tracker [guards its claims](#when-the-server-guards-a-claim), `sbd` first ends each claim that it holds there. After 60 seconds it starts no further one. While it can't end one, the extension and its sessions stay, and sbd says how many are left. It keeps trying, so the sessions lose their claims all the same. `sb ext rm <id> --force` removes the extension anyway, and the app has no such choice. The claims that are left then stay in the tracker until you release them there.

## A worked example

This example makes an extension for a made-up bug tracker at `bugs.example.com`, publishes it in a marketplace, and installs it. The names, the repository, and the server don't exist, so replace them with your own.

### 1. Look at the server's tools

The server has a tool `list_bugs` that takes a `state` and answers this JSON:

```json
{
  "bugs": [
    {
      "key": "BUG-12", "summary": "The search page is slow", "severity": "high",
      "link": "https://bugs.example.com/BUG-12", "repository": "acme/ledger"
    }
  ]
}
```

It also has a tool `get_bug` that takes a `key` and answers one such bug, with its text in `report`. Both need an API key in the `Authorization` header.

`sbd` reads the `structuredContent` of a tool's answer, or else its text, which then has to be JSON. With [`server.command`](#requests-to-the-server) it reads only the text.

### 2. Write the manifest

Create the GitHub repository `acme/switchboard-extensions` and clone it. Run the commands below in the clone's top folder. Save this there as `bugs/switchboard-extension.json`:

```json
{
  "schema": 1,
  "id": "acme.bugs",
  "name": "Bugs",
  "version": "1.0.0",
  "description": "The open bugs of Acme's tracker.",
  "icon": "ladybug",
  "server": {
    "transport": "http", "url": "https://bugs.example.com/mcp", "auth": "apiKey",
    "apiKey": {"header": "Authorization", "prefix": "Bearer ", "setting": "token"}
  },
  "settings": [
    {"key": "token", "label": "API key", "type": "secret"}
  ],
  "list": {
    "tool": "list_bugs", "rows": "$.bugs",
    "views": [{"id": "open", "title": "Open", "args": {"state": "open"}}]
  },
  "item": {
    "id": "$.key", "title": "$.summary", "url": "$.link", "repo": "$.repository",
    "badges": [{"value": "$.severity", "tones": {"high": "critical"}}]
  },
  "detail": {"tool": "get_bug", "args": {"key": "{item.id}"}, "body": "$.report"},
  "start": {"branch": "{item.id}-{item.slug}", "prompt": "Fix bug {item.id}.\n\n{title}\n\n{body}"}
}
```

`list.rows` says where the rows are in the answer. The paths of `item` start at one row, so `$.summary` is the title of the bug. `sbd` replaces `{item.id}` with the id of the item that you open or start. [The manifest](#the-manifest) describes every key.

### 3. Try it from the file

```
$ sb ext add bugs/switchboard-extension.json
server: https://bugs.example.com/mcp
sign-in: an API key in the header Authorization
tools that read:
  list_bugs {"state":"open"}, when sbd lists open
  get_bug {"key":"{item.id}"}, when sbd shows an item
tools that write: none
first message of a session:
  Fix bug {item.id}.
  {title}
  {body}
Approve these permissions of Bugs (acme.bugs)? [y/N] y
acme.bugs  Bugs  1.0.0  needs settings
  token (API key): not set
```

An error names the place in the file that is wrong, such as `list.views`. Now enter the API key, and read the items:

```
$ sb ext set acme.bugs token
token: 
acme.bugs  Bugs  1.0.0  ready
  token (API key): set
$ sb items acme.bugs --refresh
BUG-12  The search page is slow  acme/ledger
```

After each change of the file, run `sb ext add` again. When the extension works, remove it with `sb ext rm acme.bugs`, because `sbd` doesn't install an extension from a marketplace over one from a file.

### 4. Get the commit and the SHA-256

A marketplace names one exact version of the manifest: a commit, and the SHA-256 of the file. So commit and push the manifest first:

```
$ git add bugs/switchboard-extension.json
$ git commit -m "Add the Bugs extension"
$ git push
$ git rev-parse HEAD
80da3898e64f711df773d29a0b2f13edcb2d5fa8
$ git show HEAD:bugs/switchboard-extension.json | shasum -a 256
b5ca114a77128fad2a7fdbbcf8be25add6724fe1359cdfc1ccbc5465ca36257e  -
```

`git show` prints the file as the commit has it, which is what `sbd` downloads. A hash of the file in your folder can differ, for example when git changes line endings. On Linux, use `sha256sum` in place of `shasum -a 256`.

The commit has to be on the default branch of the repository, and `sbd` refuses any other one. A squash or a rebase merge makes new commits, so take the commit after the merge.

### 5. Write the marketplace entry

Save this as `marketplace.json` at the top of the repository, then commit and push it to the default branch:

```json
{
  "schema": 1,
  "name": "Acme Extensions",
  "extensions": [
    {
      "id": "acme.bugs",
      "name": "Bugs",
      "description": "The open bugs of Acme's tracker.",
      "publisher": "Acme",
      "source": {
        "repo": "acme/switchboard-extensions",
        "path": "bugs/switchboard-extension.json",
        "commit": "80da3898e64f711df773d29a0b2f13edcb2d5fa8",
        "sha256": "b5ca114a77128fad2a7fdbbcf8be25add6724fe1359cdfc1ccbc5465ca36257e"
      }
    }
  ]
}
```

### 6. Install it from the marketplace

Each person who wants the extension names the marketplace in `~/.sb/config.json`, and restarts `sbd` with `sb service install`. If the file already has an `extensions` object, add `marketplaces` inside it:

```json
{
  "extensions": {
    "marketplaces": ["acme/switchboard-extensions:marketplace.json"]
  }
}
```

The extension then shows in the app under **Browse Extensions…**, and in `sb`:

```
$ sb ext browse
haacked/switchboard:extensions/marketplace.json  Switchboard
  no extensions
acme/switchboard-extensions:marketplace.json  Acme Extensions
  acme.bugs  Bugs  by Acme
    The open bugs of Acme's tracker.
$ sb ext add acme.bugs
description: The open bugs of Acme's tracker.
publisher: Acme
marketplace: acme/switchboard-extensions:marketplace.json
repository: acme/switchboard-extensions
path: bugs/switchboard-extension.json
commit: 80da3898e64f711df773d29a0b2f13edcb2d5fa8
server: https://bugs.example.com/mcp
sign-in: an API key in the header Authorization
tools that read:
  list_bugs {"state":"open"}, when sbd lists open
  get_bug {"key":"{item.id}"}, when sbd shows an item
tools that write: none
first message of a session:
  Fix bug {item.id}.
  {title}
  {body}
Install Bugs (acme.bugs) 1.0.0? [y/N] y
acme.bugs  Bugs  1.0.0  needs settings
  token (API key): not set
```

To publish a new version, change the manifest and push it, then put the new commit and SHA-256 into the entry and push that.

## The manifest

This manifest uses the keys that most extensions need. Its server, `tickets.example.com`, and its tools are made up. The text after it describes the other keys, and [`extensions/posthog.selfdriving.json`](../extensions/posthog.selfdriving.json) in this repository uses them. No marketplace offers that file yet. A manifest can have at most 64 KB.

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

- **Keys:** `schema` is `1`. `icon` is the name of an SF Symbol. Switchboard shows `version` and never compares it. `description`, `icon`, `settings`, `detail`, `start`, `actions`, `sessionMcp`, `hostsMayRead`, and `link` are optional. sbd refuses a manifest with a key that it doesn't know. `list` needs only `tool`, `rows`, and `views`, `item` needs only `id` and `title`, and `detail` needs only `tool`. `list.args` holds arguments for every view, and a view's own `args` win over them. `item` also takes `createdAt`, `updatedAt`, `idPattern`, `idIgnoresCase`, `plainTitle`, and `newestFirst`. `holder` also takes `since`, `claim`, `you`, and `ours`. `start` also takes `when` and `note`, and an action also takes `when` and `result`. A tone is `neutral`, `info`, `warning`, `critical`, or `good`, and a value without one is `neutral`. stdio servers aren't supported yet.
- **`id`:** lowercase letters, digits, dots, and hyphens. It starts with a letter and has at least one dot. Each part between the dots starts and ends with a letter or a digit.
- **`settings`:** the values that you enter after the install. `type` is `string` or `secret`, and `label` is the name that the app shows. A value is one line of 1 to 2,000 characters, without a space at either end. A setting is required unless `optional` is `true`. A `default` of at most 2,000 characters counts while you enter no value, so such a setting always has a value. A secret can't have a default. [Settings and sign-in](#settings-and-sign-in) says how to enter them. The API key is in the login Keychain as `switchboard-ext-<id>`, for the server's origin only, so a manifest that moves to another server needs the key again.
- **`list.views`:** the lists that the tab offers. The first one is the default. A view with `needs` shows once those settings have a value.
- **`list.rows`:** the path of the list of rows in the answer. For a server that answers in more than one form, give 1 to 10 paths, such as `["$.results", "$"]`. The first one that holds a list counts, also when that list is empty. `$` is the whole answer.
- **`item`:** where one row has the item's values.
  - A row shows the item's id, its `caption` texts, and how long ago `createdAt` was. It leaves out an id that is a UUID. `status`, `createdAt`, and `updatedAt` show in the item's details. `badges` show as labels, and `tones` gives a value its color.
  - `rank` sorts the items. `order` names the values from first to last, and an item with another value comes after them. With `"newestFirst": true`, items of the same rank sort by `createdAt`, newest first, and then by id. It needs `createdAt`.
  - `"idPattern": "hex"` takes only ids of 1 to 64 ASCII hex digits and hyphens, such as a UUID. sbd leaves out a row with another id, and refuses a request for one before it reads the API key. With `"idIgnoresCase": true`, sbd writes every id in lowercase, so an id names the same item in any case.
  - `"plainTitle": true` is for titles such as `fix(api): Slow search`. The details, `{item.slug}`, the session's name, and the branch that sbd makes without `start.branch` then leave out the part before the title's own text. The list and the first message keep the whole title. A session on an item without a title that has letters or digits gets its branch as its name.
  - `section` groups the items. `titles` gives a value its heading, and a value that isn't there is its own heading. [Work item sources](develop.md#work-item-sources) says how the groups sort.
- **`detail`:** the call that reads one item. `body` is the item's text, and `fields` are values with a label. `holder` says who works on the item now. With `when`, `name` counts only while the value at `path` is the text in `equals`. Without `when`, any name counts. An item with a holder doesn't start, unless the extension has a `link` that lets you take it over. [Who holds an item](#who-holds-an-item) describes `claim`, `you`, and `ours`.
- **`actions`:** buttons on an item, each of which calls one tool. `confirm` is the question that the app asks first. Without it, the click runs the action. [Conditions and results](#conditions-and-results) describes `when` and `result`.
- **Limits:** 10 views, 20 settings, 20 actions, 10 `caption` texts, 10 `badges`, 10 alternatives for one value, 10 paths in a `join`, 10 conditions in `ours`, 10 headers in each of `headers` and `readHeaders`, 10 texts in `refusals`, 50 `fields` of `detail`, and 100 values in the `order` of `rank`. An extension's id has at most 64 characters, a name, a title, or a label 60, a version 40, and a `description` or a `confirm` 500. A setting's `key` is a letter, then letters, digits, or `_`, with at most 40 characters. sbd refuses a manifest that is over a limit.
- **`server`:** the URL is `https`. `http://127.0.0.1` passes only while config.json sets `extensions.allowLoopback`. `auth` is `none`, `apiKey`, or `oauth`. `apiKey` needs a secret setting for the key, as above. `oauth` is a [sign-in in the browser](#sign-in-in-the-browser) and takes no secret setting. [Requests to the server](#requests-to-the-server) describes `clientName`, `headers`, `readHeaders`, and `command`.
- **Paths:** `$`, then `.name` or `[index]` steps. A path in `item` starts at one row, and a path in `detail` starts at the tool's answer. A path in `item` has to end at text, a number, or a boolean. Where a path gives a text, a manifest can also say how to [work the text out](#texts-from-more-than-one-place). sbd leaves out a row without an `id`. It keeps a row whose `url` isn't `https` or whose `repo` isn't `owner/name`, and ignores that value. A row without a title shows its id. The paths of `item` also read the detail's answer, and the row fills what they don't find there. An answer with the id of another item is an error.
- **Placeholders:** `{setting.<key>}` works in every tool's `args` and in the prompt when the setting is required or has a default. An optional setting without a default works only in the `args` of a view that lists it in `needs`, in a header, and in a `text`. The API key works in no placeholder. `{item.id}`, `{item.slug}`, `{item.url}`, and `{item.repo}` work in the `args` of `detail` and `actions`, and in `start`. `{item.shortId}` works in the same places. It is the last 12 ASCII letters and digits of the id in lowercase, for a tracker whose ids are long. The prompt also takes `{title}`, `{url}`, and `{body}`. sbd puts each item value in the prompt inside tags that mark it as data, except `{item.slug}` and `{item.repo}`, which hold only characters that sbd allows. When an item lacks a value that the `args` of `detail` or an action name, the call fails and sends nothing. If the call is `detail`, the item can't start either. In `start`, a missing URL or repo becomes empty text. The table under [What the tracker hears about a session](#what-the-tracker-hears-about-a-session) lists the placeholders of `link`.
- **`start`:** sbd writes the `branch` text as lowercase letters, digits, and dashes, at most 80 characters, after `branchPrefix`. It puts the extension's id in front of text that starts with a digit. Without `branch`, the text is the extension's id, the item's id, and the item's title. `prompt` replaces the default preset, and a preset that you pick in the app replaces `prompt`. `note` is text that every first message holds, whatever the preset is. It comes after sbd's own opening. It takes `{item.id}`, `{item.url}`, `{item.repo}`, and the settings that the prompt takes, and it can't be blank. It has no limit of its own, but it counts toward the length of the first message.
- **`sessionMcp`:** `true` gives the MCP server to each session on this Mac that starts from an item of the source. It works with the auth `none` and `oauth`. sbd refuses it with `apiKey`, because it never gives a session its API key. An item of such a source can't start on a host. See [The server in a session](#the-server-in-a-session).
- **`hostsMayRead`:** `false` hides the source from the sessions on your [hosts](remote-hosts.md), such as a devbox. To them, the extension doesn't exist. It is `true` by default. A session on a host still gets the first message of the item that it starts from, and sessions on this Mac can still read the items.
- **Reading:** sbd reads every view at once, with 30 seconds for each, up to 1,000 items a view. With `paging`, it sends the number of rows that it has read as the `offset` argument and the page's size as the `limit` argument, so a server that takes page numbers or cursors doesn't work. It stops at `total` rows, at an empty page, or, without `total`, at a short page. Without `paging`, it makes one call for each view. A list that ends before `total` says that it shows only the first items. sbd answers from a cache in `~/.sb/extensions/<id>/items.json`, and reads again in the background when a tab or a command asks for items older than `pollSeconds`, which is 60 to 86,400 and 600 by default. After a failed read it waits twice as long each time, up to 30 minutes, or `pollSeconds` when that is longer.

Only the app can run an action, a start, or a release of an item. A start makes a worktree and a session in manual mode, where claude asks before it acts. [Work item sources](develop.md#work-item-sources) says how a start works, for an extension and for every other source of items.

### Texts from more than one place

These values take more than a path: `title`, `url`, `repo`, `status`, `createdAt`, `updatedAt`, each `caption`, and the `value` of a badge, of `rank`, and of `section` in `item`, and `body`, the `value` of a field, and `name`, `since`, and `you.value` of `holder` in `detail`. Each one is in one of these forms:

- **A path**, such as `"$.name"`.
- **A join:** `{"join": ["$.owner.first", "$.owner.last"], "with": " "}` puts the texts at 1 to 10 paths together and leaves out the empty ones. When a path ends at a list, every text, number, and boolean in the list counts. `with` is the text between them, with at most 20 characters. It is one space by default and can be empty.
- **A text:** `{"text": "https://tickets.example.com/{setting.team}/{item.id}"}` is a text of at most 2,000 characters with the placeholders `{setting.<key>}` and `{item.id}`. When one of them has no value, the text gives nothing. The detail's answer says nothing in such a text, so a value in the item's row wins over it.
- **Alternatives:** a list of 1 to 10 of the forms above, such as `["$.summary", "$.lead"]`. The first one that gives a text that isn't empty counts. For `url`, an alternative that isn't a plain `https` URL is passed over too. A list can't hold another list.

### Who holds an item

`detail.holder` can say more than a name:

```json
{
  "holder": {
    "name": ["$.claim.user.name", "$.claim.user.email"],
    "since": "$.claim.at",
    "claim": "$.claim.id",
    "you": {"value": "$.claim.user.id", "equals": "{setting.me}"},
    "ours": [{"path": "$.claim.agent", "equals": "Switchboard"}]
  }
}
```

- **`claim`:** the path of the tracker's id for the claim. An item with something at that path has a holder, also without a name, and the app then calls the holder Someone. With `holder.when`, the claim counts there only while that condition holds, as the name does. When sbd looks for its own [guarded claim](#when-the-server-guards-a-claim), it counts a claim whatever `when` says. A takeover names the claim that you saw. When the item has another claim by then, sbd takes nothing over and shows the new holder. It can't take over a claim whose id it can't use, such as one with a line break.
- **`you`:** whether the holder is you. sbd compares `value` with the one setting that `equals` names, in any case. The setting can be optional but not secret. An item that you hold shows no Take Over…. When the setting or the value is missing, sbd can't tell, so it refuses a takeover and names the setting.
- **`ours`:** how to tell a claim that sbd made, for a [server that guards its claims](#when-the-server-guards-a-claim). It holds 1 to 10 conditions, which all have to hold, and it needs `claim`.

The tracker has to clear the value at the path of `claim` when a claim ends. Otherwise the item looks held for good, and no session can start on it.

### Conditions and results

`start.when` and the `when` of an action name the state that an item needs, such as `{"path": "$.phase", "equals": "OPEN"}`. Both need `detail`, because sbd reads the item again just before the start or the action, and compares the text at `path` exactly. In any other state, or without one, sbd calls no other tool and says which state the item has. The app shows that in place of Start. A takeover that sbd accepts doesn't need the state of `start.when`. While sbd starts an item or runs an action with a `when` on it, it refuses another start or such an action on the same item.

`result` is for an action that starts something with a page of its own: `{"url": "$.task_url", "problem": "$.error"}`. The app then shows **Open** with that page in place of the action's button, and it shows the text at `problem`, when there is one. `url` has to be a plain `https` URL. When the answer has none, the action fails with a message that it may have run. sbd never sends an action a second time by itself, whatever its answer was.

### Requests to the server

- **`server.clientName`:** the name that sbd gives in the MCP handshake, with at most 60 characters. Without it, the name is `sbd`. Some trackers write it on a claim.
- **`server.headers`:** headers that go with every request, such as `{"x-acme-team": "{setting.team}"}`. A name has 1 to 100 letters, digits, `_`, or `-`. A value has 1 to 500 printable ASCII characters. It can name settings, but not a secret one. sbd leaves out a header whose optional setting has no value.
- **`server.readHeaders`:** headers that go only with the requests that read: the list and the detail. An action or a call of `link` never has them.
- **Headers that a manifest can't set:** `accept`, `connection`, `content-length`, `content-type`, `host`, `mcp-protocol-version`, `mcp-session-id`, `transfer-encoding`, the API key's own header, and `authorization` with the auth `oauth`. A name can be there only once, in any case, across both sets.
- **`server.command`:** for a server whose one tool runs all the others. With `{"tool": "exec", "argument": "command", "prefix": "call --json"}`, sbd calls `exec` with the one argument `command`, whose text is the prefix, the name of the tool, and the tool's arguments as JSON on one line. The manifest and the approval name the inner tools. Their names can hold only letters, digits, `_`, `-`, and `.`. You can leave out `prefix`. sbd reads the answer from its text only.

sbd saves the filled-in `headers` and `readHeaders` when a session starts, and every later call of `link` for that item sends the saved ones, its reads too. A later change of a setting, or an update that changes, adds, drops, or moves a header, therefore doesn't send a claim's calls to another place. The header of the API key or the sign-in is never saved, and it replaces a saved header of the same name. When an update adds a header with a required setting that the start didn't save, the link waits until another update drops the header. A header with an optional setting that had no value at the start stays out. A link that an earlier version of Switchboard started has no saved headers, so its calls get the manifest's headers of now, filled in with the settings from its start. The sign-in in the browser and a session with `sessionMcp` don't get the headers or the name.

### Sign-in in the browser

With `"auth": "oauth"`, you sign in to the server in your browser once, and sbd keeps the sign-in. The `server` then has no `apiKey`:

```json
{
  "server": {
    "transport": "http", "url": "https://tickets.example.com/mcp", "auth": "oauth",
    "oauth": {"clientId": "switchboard-desktop", "callbackPort": 8765}
  }
}
```

After you approve the extension, its tab shows Sign In. `sb ext signin acme.tickets` does the same from a terminal, prints the page's URL, and waits. While the browser is open, the tab shows Open Again and Cancel. A sign-in that takes longer than 5 minutes fails, and the tab shows the reason. `sb ext signout acme.tickets` deletes sbd's tokens and the cached items. It doesn't tell the server, which can still list the sign-in. After Sign Out in Settings, the tab loses its items, its count, and the error of a failed read at once, and the app drops each answer about the extension's list, an item, a start, or an action that it asked sbd for before the sign-out.

- **`server.oauth`:** leave it out for a server that registers apps by itself. sbd then registers a new client at each sign-in. For a server that doesn't, `clientId` names the client that the server's owner made for you. It isn't a secret, and a manifest has no place for a client secret. `callbackPort`, from 1024 to 65535, is for a server that accepts only one port in the redirect URI. It needs `clientId`. Without `callbackPort`, sbd takes any free port.
- **Redirect URIs:** a server with a fixed client must allow `http://127.0.0.1/callback` for sbd. With `sessionMcp`, it must also allow `http://localhost/callback` for Claude Code. It must allow both on any port, or on `callbackPort`.
- **What the server needs:** it has to publish OAuth protected resource metadata (RFC 9728) whose `resource` is exactly the server's URL. The document at `/.well-known/oauth-protected-resource` can name the server's origin instead, but only when the server's 401 names no `resource_metadata` URL. The sign-in server has to publish its own metadata (RFC 8414 or OpenID Connect Discovery) and list `S256` in `code_challenge_methods_supported`. Every URL has to be `https`.
- **When sbd asks first:** the sign-in server names a page where you sign in, a host that gets the code of your sign-in and gives the tokens, and, without a `clientId`, a host that registers Switchboard. When one of these is on another host than the sign-in server, sbd shows the URL of the extension's server and each host, also the sign-in server's, with what it is for, and waits for your yes before it registers anything or opens the browser. The tab and Settings show the question with Continue and Cancel, and `sb ext signin` asks on the terminal. Without a terminal, or with `--json`, `sb ext signin` prints the question as text to stderr and exits 1. When `sb` can't write the question to its output, it reads no answer and exits 1. Another port counts as another host. The MCP server's own host doesn't count. Your yes counts for the server URL and the hosts that the question showed. When an update changes the extension's server, or a host changes, between the question and your yes, sbd asks again. sbd remembers your yes for exactly these hosts and this server URL, also after a sign-out, and asks again when one of them changes. In the app, the question stays until you choose Continue or Cancel, also when `sb ext signin` signs in meanwhile, and it goes away when the extension no longer has a sign-in in the browser. It doesn't ask when the sign-in server promises to name itself in the callback (RFC 9207) and its page's URL has no query, because sbd then refuses the callback of any other sign-in page. A sign-in that an older Switchboard saved with a token endpoint on another host than the sign-in server's needs a new sign-in.
- **Where the tokens are:** in the login Keychain as `switchboard-ext-<id>`. A manifest that changes the server's URL, the `clientId`, or the `callbackPort` needs a new sign-in, and so does an extension that you removed and added again. sbd sends the access token only to the server's URL, and the refresh token only to the host that gave the tokens.
- **When the server answers 401:** sbd renews the token once. It then reads a list or an item again by itself. When an action's own call gets the 401, sbd doesn't send it again, and the action fails with a message that asks you to try again. A call of `link` that gets the 401 counts as a call whose answer got lost, except the call that claims an item for a [guarded link](#when-the-server-guards-a-claim), which counts as refused. sbd drops the record of that start first and renews the token after that, and it renews nothing when it can't drop the record. The start then fails with a message that asks you to try again, or that says why sbd couldn't renew the token. When the sign-in server refuses to renew, or the MCP server refuses the new token, the tab shows the reason and Sign In. When the sign-in server doesn't answer, sbd keeps the sign-in and the items, shows the error, and tries again later.
- **Settings in config.json:** `extensions.open` is the program that opens the page, with the URL as its one argument. The default is `/usr/bin/open`. `extensions.signInSeconds` is how long a sign-in waits for the browser, 300 by default. sbd reads both when it starts. `extensions.allowLoopback` also allows sign-in URLs at `http://127.0.0.1`.

### The server in a session

With `sessionMcp`, claude starts with the server under the name `ext_` and the extension's id with each dot as `_`, such as `ext_acme_tickets`. The session can call every tool that the server has, not only the ones that the manifest names, and the approval says so. The session starts in manual mode, where claude asks before a call.

sbd gives the session the server's URL, and the `clientId` and `callbackPort` when the manifest names them. It never gives it a token. For the auth `oauth`, run `/mcp` in the session and sign in there. Claude Code keeps that sign-in, which is separate from sbd's.

sbd checks the extension each time claude starts, so a resume leaves the server out once the extension is off, removed, not approved, or without `sessionMcp`. A session that already runs keeps the server until it stops. A child from `sb spawn` doesn't get the server. A session on a remote host can't get it, so `sbd` refuses to start an item of such an extension there. When `mcpServers` in config.json has a server of the same name, the session gets that one.

### What the tracker hears about a session

`link` says which tools sbd calls when a session starts on an item, gets a PR, and ends. Without `link`, the tracker hears nothing. `link` needs at least one event, and each event holds 1 to 5 calls, which sbd makes in order. `startToken` and `endWithoutPullRequest` need `start` or `takeover`.

| Event | When sbd makes the calls |
| --- | --- |
| `start` | Before it makes the session. When the first call fails, no session starts. When a later one fails, sbd gives the item back. |
| `takeover` | In place of `start`, when you choose Take Over… on an item that someone holds. Without it, a takeover makes the calls of `start`, except with a [guarded claim](#when-the-server-guards-a-claim), which then has no Take Over…. Take Over… needs `detail.holder`. |
| `pullRequest` | Once for each PR on github.com that sbd sees on the session. sbd never sends the URL of a PR anywhere else. |
| `endWithPullRequest` | At the end of a session with a PR, also one that was closed without a merge. |
| `endMerged` | At the end of a session whose PR has merged. Without it, sbd makes the calls of `endWithPullRequest`. |
| `endWithoutPullRequest` | At the end of a session without a PR that sbd saw, and when a start fails after it took the item. It gives the item back, so it needs `detail.holder`. With a guarded claim, also at the end of a session whose PR the other ends can't name. |

A session's work on the item ends when you remove the session, or when you choose Release the Item in its menu, which keeps the session. Done and Pause end nothing. sbd sends a PR that it hasn't sent yet before the calls of the end. The item can't start again until sbd has made those calls or found that it has none to make. When an update moves the extension to another server meanwhile, sbd can do neither, also when the update removes `link`. The item then can't start until you move the extension back to the old server or remove the extension, which takes `--force` with a guarded claim. A PR that merges after the end changes nothing in the tracker. When the PR isn't on github.com, such as a GitLab merge request, and a call of the end names `{pr.url}`, sbd makes no call and the item stays as it is. With a guarded claim, it makes the calls of `endWithoutPullRequest` instead, so the claim ends.

| Placeholder in `link` | Where it works |
| --- | --- |
| `{item.id}`, `{item.shortId}`, `{item.slug}`, `{item.url}`, `{item.repo}` | Every event |
| `{setting.<key>}` of a setting that is required or has a default | Every event |
| `{session.name}`, `{session.branch}` | Every event. They are the name and the branch that the session started with. |
| `{holder.claim}` | `takeover`, when `detail.holder` has `claim`. It is the id of the claim that you saw. |
| `{session.id}`, `{pr.url}` | `pullRequest`, `endWithPullRequest`, and `endMerged` |
| `{link.token}` | `pullRequest` and the three ends, when the manifest has `startToken`. It is the value at that path in the first answer of `start` or `takeover`. When that answer has no value there, the start fails after it took the item, and sbd makes the calls of `endWithoutPullRequest` to give it back. The item stays taken when the manifest has no such calls, or when one of them names `{link.token}`. With a [guarded claim](#when-the-server-guards-a-claim), sbd reads the item instead, and ends a claim of its own that it finds there. |

sbd keeps the values from the start, so a setting that you change later doesn't change an open link. An item that lacks a value that any event names, such as a URL, can't start.

- **Giving an item back:** this is for a claim that isn't [guarded](#when-the-server-guards-a-claim). When the manifest has `endWithoutPullRequest`, sbd reads the item with `detail` after each call of a start that worked, and remembers its holder and its status. Before the first call of `endWithoutPullRequest`, it reads the item again and goes on only when it reads the same, because the calls would otherwise undo what someone else did. When the item reads differently, or sbd can't tell, sbd leaves it as it is and writes why to its log. Release the Item then says so too. Without `endWithoutPullRequest`, sbd gives nothing back.
- **Retries:** a call of `pullRequest` or of an end that fails waits 30 seconds, then twice as long each time, up to 30 minutes. sbd tries an end until it works or you remove the extension, and goes on after the calls that worked. A call whose answer got lost, as after a timeout, can run twice, so use tools that can. If the server refuses the second try, sbd counts the first one as done, or reads the item when the claim is guarded. A PR that the server refuses at the end of a session doesn't stop the end. When the first call of a start times out, sbd can't know whether it ran, so it starts no session, sends no end, and asks you to check the item. With a guarded claim, it looks for its claim and ends it.
- **When a link waits:** sbd makes no call while the extension is off, unapproved, or unreadable, except that it still ends a [guarded claim](#when-the-server-guards-a-claim) while the extension is off. It also makes none while the extension lacks its key, a setting, or a sign-in, and while its URL isn't the one that the item was started at. It tries again after each change of the extension and each sign-in, and every 5 minutes. While the extension is on, its tab and `sb items` count the items that wait for their end calls. A session that still runs isn't counted, also while a call of `pullRequest` waits for its next try. An item that waits for its end calls can't start again until its link has ended. A link whose extension has new calls ends with the new ones, once you approve them. An end that was partly done begins again when its calls changed, except that sbd leaves an item as it is when it was partly given back and now reads differently.
- **Removing the extension:** `sb ext rm` forgets its links, says how many, and leaves their items as they are in the tracker. Guarded claims are different, as the next section says.

### When the server guards a claim

Some trackers give each claim an id and refuse a call that names a claim that is over. Nobody can then release another person's claim by accident, so sbd doesn't have to compare the item before it gives it back. Such a claim can also stay until somebody releases it, so sbd has to be sure to do that. `"guarded": true` in `link` says that the server works like this:

```json
{
  "link": {
    "guarded": true,
    "startToken": "$.claim.id",
    "refusals": ["already claimed"],
    "start": [{"tool": "claim_ticket", "args": {"key": "{item.id}"}}],
    "takeover": [{"tool": "claim_ticket", "args": {"key": "{item.id}", "replaces": "{holder.claim}"}}],
    "endWithPullRequest": [{"tool": "release_ticket", "args": {"key": "{item.id}", "claim": "{link.token}"}}],
    "endWithoutPullRequest": [{"tool": "release_ticket", "args": {"key": "{item.id}", "claim": "{link.token}"}}]
  }
}
```

- **What it needs:** `start`, `startToken`, both `endWithPullRequest` and `endWithoutPullRequest`, and `claim`, `you`, and `ours` in `detail.holder`. Every call after the start names `{link.token}`. The first call of `takeover` names `{holder.claim}`. Without `takeover`, nobody can take an item over with this extension.
- **The start's answer:** it has to hold the item as `detail` answers it, at least with the values that `claim`, `you`, and `ours` read. `startToken` and `claim` have to give the same id there, or the start fails and sbd releases the claim. sbd checks there that it got a claim of its own. When the answer shows a claim that isn't sbd's, such as one that you made by hand in the tracker and that the server resumed, no session starts and sbd never ends that claim.
- **A start that fails:** sbd saves a record before it calls `start`. HTTP 401 or 403, or an error that contains one of the texts in `refusals`, means that the server refused the claim, so sbd drops the record. sbd looks for the texts in a tool error, a JSON-RPC error, and the body of another HTTP 4xx, and upper and lower case have to match. An HTTP 5xx never counts as a refusal. After one of the texts, sbd drops the record first, then reads the item and shows who holds it, so a stop of sbd during that read leaves no record. When an update of the extension lands during the start, sbd doesn't read the item, and the start fails with the server's error. `refusals` holds up to 10 texts of at most 200 characters, and can't hold a blank one. After another tool error, JSON-RPC error, or HTTP 4xx, sbd reads the item once. When someone else holds it, sbd shows the holder and drops the record. Otherwise, and after any other failure, sbd can't know whether it has a claim. It reads the item again for up to 10 minutes, and ends a claim that is its own. When an update adds or drops `guarded` between your click and the first call, sbd sends nothing and the start fails.
- **After a crash or a restart:** sbd reads the item in the same way, and ends only its own claim, and only when no session works on the item. With an empty setting in `you`, it can't tell its own claim from one that Switchboard made for another person, and counts such a claim as its own.
- **A call that the server refuses:** an HTTP 4xx other than 401, 408, and 429, or a tool error, makes sbd read the item. When the item no longer has sbd's claim, sbd drops its record and sends nothing more about it. Otherwise it tries again later. A refused `pullRequest` doesn't stop the end.
- **While the extension is off:** sbd still ends the claims, with the approval and the key that the extension has.
- **`sb rm`:** `sb rm` and `sb rm --done` answer once sbd has tried to end the claims of the removed sessions.
- **Removing the extension:** sbd first ends every claim, and starts no further end after 60 seconds. While one is left, it removes nothing and says how many are left. `sb ext rm <id> --force` removes the extension and leaves those claims in the tracker.

## The marketplace file

A marketplace is a JSON file in a GitHub repository. `sbd` reads it at the repository's default branch, with the `gh` login of the person who browses it. So a marketplace or a manifest in a private repository works for the people who can read that repository. [The worked example](#5-write-the-marketplace-entry) shows a whole file.

- **`schema`:** `1`.
- **`name`:** the marketplace's name, with at most 60 characters.
- **`extensions`:** at most 500 entries, in a file of at most 256 KB.

Each entry has these keys:

- **`id`:** the same id as in the manifest. `sbd` refuses to install a manifest with another id.
- **`name`** and **`publisher`:** what **Browse Extensions…** and `sb ext browse` show, with at most 60 characters each.
- **`description`:** at most 500 characters. You can leave it out.
- **`source.repo`** and **`source.path`:** the GitHub repository that holds the manifest, as `owner/name`, and the file's path in it. The path can hold letters, digits, and `_.-/`. It has no slash at the start, and no part of it is `.` or `..`. The repository can be another one than the marketplace's.
- **`source.commit`:** the 40 lowercase hex digits of a commit. A branch or a tag doesn't work, because it can move. The commit has to be on the default branch of `source.repo`. GitHub also serves the commits of a repository's forks under the repository's name, so `sbd` refuses any other commit.
- **`source.sha256`:** the 64 lowercase hex digits of the SHA-256 of the manifest at that commit. `sbd` refuses a file with another hash.
- **`runsCode`:** leave it out, or set it to `false`. `sbd` skips an entry with `true`, because extensions that run code aren't supported yet.

`sbd` skips an entry with an error or a key that it doesn't know, and `sb ext browse` says why. It also skips every entry of an id that the file has twice. An error outside the entries, such as a missing `name`, makes the whole file fail.

Any change of `source` is an update for the people who have the extension, also when the manifest's `version` stays the same. A higher `version` without a new `source` changes nothing for them. Neither does a new `publisher`: they see it, and approve it, with the next change of `source`, or when they run `sb ext update <id>`.

### Which marketplaces sbd reads

`sbd` always reads Switchboard's own marketplace, [`extensions/marketplace.json`](../extensions/marketplace.json) in this repository, and then the ones that `extensions.marketplaces` in `config.json` names. [Settings](settings.md) describes that key.

When two marketplaces offer the same id, the app lists both, and `sb ext add <id>` needs `--from <owner/name:path>`. An installed extension gets updates only from the marketplace that you installed it from.
