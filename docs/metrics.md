# Usage metrics

`sb activity metrics [--weeks 8]` prints how you use Switchboard, one column per week that starts on Monday. A share, a median, or a rate per 100 has its sample size beside it, and reads "too few" with that size when it has fewer than 20 samples, even when it has none. A daily rate has the number of days that you used the app beside it. A count stands alone. A `*` marks a week that isn't over or that started before the first recorded use of the app. sbd has recorded Inbox items only since the version that added these metrics. The metrics about Inbox items, from `inbox.resolved-in-inbox` to `inbox.unknown` in the table, are missing or incomplete for earlier weeks, and no `*` marks that. `--json` also splits each week by the kind of Inbox item and by build.

sbd records metrics only while the activity log is on (`sb activity on`). Nothing in them holds message text, titles, search queries, paths, or error messages.

## What sbd keeps

- **The activity log:** each event, for 30 days.
- **Daily counts:** how many events of each sort a day had under each build. sbd writes a day's counts when it deletes that day's events from the log, and keeps the counts. `sb activity metrics` counts the days that the log still holds from the log, so an event that the app sends late still counts.
- **Inbox items:** one row per item, with its kind, when sbd first saw it, when the Inbox showed it, and how it ended. sbd keeps the rows after it removes the session.

`sb activity clear` deletes all three.

The build is the commit that the app or sbd was built from. An event from the app has the app's build. An Inbox item has the build of the sbd that last changed it, so an item that ends after an update counts under the new build. Events from before sbd recorded the build show as `unknown` in the `--json` split.

## The metrics

| Name | Meaning | Read it with |
|---|---|---|
| `inbox.resolved-in-inbox` | The share of the items you resolved that you resolved from the Inbox, without opening the session after the item arrived | `inbox.open-over-24h` and `inbox.acknowledged`, because the share also rises when you ignore or dismiss items |
| `inbox.acknowledged` | The share of the items you resolved that you only acknowledged | |
| `inbox.time-to-resolve` | The median time from an item's arrival to your action | `inbox.cleared` |
| `inbox.time-from-shown` | The median time from when the Inbox first showed the item for a second to your action | |
| `inbox.open-over-24h` | Items that stayed open longer than 24 hours | |
| `inbox.cleared` | Items that left with no action by you, as when CI passed | |
| `inbox.already-there` | Items that arrived while Switchboard was in front with their session on screen, and that you resolved, in the Inbox or anywhere else. The shares and times leave them out | |
| `inbox.by-claude` | Items that Claude, such as the Manager, resolved. sbd can't tell an `sb` command in your own terminal from one that Claude ran, so those count here | |
| `inbox.removed`, `inbox.unknown` | Items whose session was removed, and items that ended while sbd was off or that were open when the log turned off. `inbox.unknown` also counts an item that left the Inbox while a request of yours on it still runs, until the request ends. The item stays there when the request never ends for sbd: sbd restarted, the session was removed, or the log turned off. Turning the log off ends the open items at the time it turned off, or when sbd next starts if sbd stopped before it saved that. An item that still waits when the log turns on again counts as a new item | |
| `inbox.exits-to-session` | The share of moves out of the Inbox that went to a work session, not to the Manager, a project chat, or an operator. It counts a click on an unrelated session too | |
| `nav.bounces` | Moves from the Inbox to a work session that went back to the Inbox within 10 seconds, per 100 moves from the Inbox to a work session | `inbox.resolved-in-inbox` |
| `nav.back` | Uses of Back per day that you used the app | `nav.moves` |
| `nav.moves` | Moves between places per day that you used the app | |
| `open.failed` | Failed opens per 100 visits to a work session, the Manager, a project chat, or an operator. Failures of one session within 60 seconds of each other count once | `open.failed-raw` |
| `open.failed-raw` | Every failed open, retries included | |

An item counts in the week it ended. An item that is still open counts in the week it arrived, so `inbox.open-over-24h` for a past week can go down when you resolve an old item.

An item that you answer in claude's terminal counts as resolved in the Inbox when the Inbox showed its session's terminal pane when you answered. sbd sees an answer up to 3 seconds after you give it, so leaving the pane in that time does not change the place. `inbox_items.place` in `~/.sb/sb.db` tells the two apart: `inbox` and `inbox-terminal`. When sbd can't tell where you answered, the place is `other`, and the item doesn't count as resolved in the Inbox. An item counts as answered in the terminal when you sent a prompt there or when its own permission or question dialog closed there.

An item ends as resolved by you when it leaves the Inbox within two minutes of your request, or after you typed in its terminal. A request counts for the item that the session had when the request started, also when another item of the session has replaced it by the time the request ends. An item that a request of yours resolves ends when the request started, so the time to resolve runs to your action. An item that leaves while a request on it still runs waits for the request, and counts as `inbox.unknown` at the time it left in the meantime. When the request succeeds, it resolved the item. When it fails, the item ends as if you had not made it. An item that leaves and comes back within two minutes is the same item, unless a request of yours or an answer in its terminal resolved it, the session had another item in between, or sbd restarted while a request of yours on it ran. An item from a rule, such as a pull request's failed checks, whose title changes is the same item too, even when the new title names another problem of the same kind. The new title is a new item when it appears while a request of yours on the item runs, within two minutes after one succeeded, or after you typed a prompt in the session's terminal.

An item arrives when sbd first sees it, which is up to a second after the session started to wait. An item counts whether or not the Inbox's filter hides it. A visit to a session that lasts under a second is not a move, so it does not count as opening the session. A click inside a place does not start that second again.
