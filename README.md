# Slack To-dos

A small macOS window that shows only your Slack **To-dos**, so you can keep them open beside the Slack desktop app.

It loads Slack's own web client in a native window and trims it down to the To-dos view. Because it is Slack's real
To-dos screen, everything works as it does in Slack: your actual to-dos, live updates, and every control (Add To-do,
reminders, Mark complete, Clear, Move to Saved, clean-up, filter, sort). Your theme comes from your Slack account.

Slack has no public API for To-dos, so this approach gives full parity without using your Slack credentials or private
APIs. It's a side project, maintained when I can.

## Install

Requires macOS 14 or later. Paste this into Terminal:

```bash
curl -fsSL https://raw.githubusercontent.com/austindick/slack-todos-companion/main/install.sh | bash
```

It installs `Slack To-dos.app` in `/Applications` (or `~/Applications` if you can't write there) and opens it. The first
time, sign in to Slack in the window, using your workspace's own address (the one Slack desktop shows when you sign
in); Okta and other company sign-ins work inside it. The app keeps your session in its own WebKit storage, the way
Safari would, and never reads the Slack desktop app's data.

Slack To-dos isn't notarized by Apple. Installing with the command above avoids the warning macOS shows for apps
downloaded in a browser.

## Updating

Slack To-dos checks GitHub for a new release once a day. When there is one, an **Update to …** button appears at the
right of its top bar (and *Slack To-dos → Update to …* in the menu); click it and the app downloads the update,
replaces itself and reopens, still signed in. It never installs without your click. *Slack To-dos → Check for
Updates…* checks right away.

It only installs this repository's own release zip, holding this app at the version offered, with an intact
signature. It can update itself in `/Applications` or `~/Applications`; anywhere else, or on versions before 1.1.0,
run the install command again instead.

## Uninstall

```bash
curl -fsSL https://raw.githubusercontent.com/austindick/slack-todos-companion/main/install.sh | bash -s -- --uninstall
```

This removes the app, its Slack sign-in, settings and logs.

## Using it

| Menu | Shortcut | What it does |
|---|---|---|
| View → Keep on Top | ⌘⇧T | Float above other windows, including beside full-screen Slack |
| View → Show Full Slack | ⌘⇧F | Turn trimming off and on, for Slack settings or if something looks wrong |
| View → Reload, or the ↻ button at the top right | ⌘R | Reload Slack (on any other page, go back to To-dos) |
| View → Zoom In / Out / Actual Size | ⌘= / ⌘- / ⌘0 | Text size |
| Window → Open Slack | ⌘O | Bring the Slack desktop app forward |
| Slack To-dos → Check for Updates… | | Look for a newer release now (becomes *Update to …* once one is found) |
| Debug → Capture Snapshot | ⌥⌘D | Write debug files (below) |

- **Clicking a to-do** that came from a message (or pressing Return on it) opens that message in the Slack desktop app, and the companion stays on To-dos. Custom to-dos you added yourself have no message, so they open in the companion as they do in Slack. Links in a to-do's text to a Slack conversation or message (a permalink to a thread, a #channel) open in Slack desktop too. The row's own buttons (Mark complete, reminder, Clear, More actions), its web links and @mentions work as they do in Slack. On Enterprise Grid, the app reads which workspace belongs to the org from Slack's own config in the page, so deep links target the right workspace.
- **Both windows stay active.** Clicking or hovering in the companion doesn't take focus from Slack desktop: buttons respond on the first click, hover effects and the hand pointer show in both windows, and Slack keeps looking active. Because of that, the companion's keyboard shortcuts only reach it while you're typing in it; use the refresh button at the top right to reload. When you click a text box in the companion it takes the keyboard while you type, then hands it back to the app you came from (usually Slack): right away when you leave the field, 0.3 s after Return once the mouse is outside the companion, or after 2 s without typing with the mouse outside. A box that still holds unsent text (a half-written to-do, a password) keeps the keyboard until you click another window. A text box Slack focuses on its own never takes the keyboard. The menu bar may briefly show "Slack To-dos" during the handback. This relies on a private macOS setting so a background app can change the cursor, which a future macOS update could stop.
- **Adding a to-do** returns to the list once it's created, so you can see it. (A Return that only picks a mention or emoji keeps you on the add screen.)
- **To-dos changed elsewhere:** Slack's web client is told when a to-do changes in another app (e.g. Slack desktop) but doesn't reliably apply it: a cleared to-do stays in its list, and other edits can leave one to-do missing and another shown twice. So the companion reloads the list about a second after any such change, behind a picture of the current one so it doesn't blank. It skips this when the change came from the companion itself (you clicked or typed in it moments before), waits while you're writing something or a menu is open, and while the window is hidden it waits until you can see it. The log records each change's type (no content) as `to-do event saved_…`.
- **Narrow window:** Slack's submenus (e.g. Clean up → Move / Complete / Clear) open beside their menu on whichever side has room, narrowed to fit if needed, instead of covering it.
- **Signing in:** use your workspace's real address. On Enterprise Grid, that's the workspace address, which redirects to your org's sign-in.
- **Links** to other sites open in your default browser.
- **No duplicate notifications:** the companion never shows Slack notifications. Slack desktop stays your notifier.
- **Look:** like Slack desktop, the window has a 40pt top bar and a 4px border in your theme's color around the To-dos card, with Slack desktop's corner radius (12pt on macOS 26 and later, 6pt before).
- **Light/dark:** follows your Mac's appearance, the same way Slack desktop does when its color mode is "Sync with OS". If the companion's Slack is set to a fixed mode instead, change it once with View → Show Full Slack → Preferences → Themes.

## How the trimming works

`Sources/SlackTodos/Resources/companion.js` runs inside the page. It:

1. Clicks the **To-dos** tab in Slack's left rail. It finds the tab by its name, not by Slack's CSS classes.
2. Finds the view by its "To-dos" heading and climbs to the column that contains it.
3. Pins that column to the full window and hides every sibling up to the app root (rail, sidebar, search bar, message pane).
4. Leaves Slack's body-level popover layers alone, so menus, date pickers and dialogs still appear.
5. Re-applies all of this when Slack re-renders. If it can't find To-dos within about 12 seconds, it shows full Slack with a small banner instead of a blank window.

It also remembers the To-dos route, so later launches open straight to it.

Slack opens a clicked message inside the To-dos view without changing the URL, so the script catches clicks on message rows before Slack does. It reads the conversation ID and message timestamp from the row's React props (`item.itemId`, `item.ts`) and hands Slack desktop a `slack://channel?team=…&id=…&message=…` link. If Slack changes those internals, clicks simply fall back to opening in the companion.

## Troubleshooting

- **The window shows more than To-dos:** press ⌥⌘D and look in `~/Library/Logs/SlackTodosCompanion/`:
  - `snapshot.png`: what the window shows.
  - `dom-outline.txt`: the page structure (tags, `data-qa`, roles, sizes; no message text).
  - `state.json`: what the script found.
  - `companion.log`: status changes.
- **Web Inspector:** the web view is inspectable. Enable Safari → Settings → Advanced → "Show features for web developers", then use Safari → Develop → *your Mac* → Slack To-dos.
- **Tuning without rebuilding:** launch with `open "/Applications/Slack To-dos.app" --args --dev`. In dev mode, files dropped into `~/Library/Logs/SlackTodosCompanion/` act as triggers:
  - `request-snapshot`: write the debug files.
  - `request-reload`: reload the page.
  - `eval.js`: run it in the page as an async function body. The result goes to `eval-result.txt`.

  Dev mode is off in normal launches.
- **Sign-in loops or a blank window:** View → Show Full Slack, then ⌘R.

## Development

You need Xcode (or the Swift 5.9+ toolchain).

```bash
swift test                     # routing, deep links, release checks and update steps (XCTest)
bash scripts/test-install.sh   # install.sh, in a temp folder
scripts/build-app.sh           # build build/Slack To-dos.app (universal, ad-hoc signed)
scripts/release.sh --dry-run   # test, build and zip build/Slack-To-dos.zip without publishing
bash install.sh build/Slack-To-dos.zip   # install that zip, as the curl command would
```

`Tests/mock/slack-mock.html` is a Slack-like page for exercising `companion.js` in a browser without signing in.

### Releasing

1. Bump the version in `VERSION` and commit it to `main`, then push.
2. Run `scripts/release.sh`. It runs the tests, builds, zips `build/Slack-To-dos.zip` and publishes it as GitHub
   release `v<version>`, which is what the install command downloads. `--dry-run` builds and zips without publishing.

### Layout

```
Sources/SlackTodosCore/      Pure logic (URL routing, slack:// deep links, CSS colors, release checks and update
                             install steps) — unit tested
Sources/SlackTodos/          AppKit app: window, top-bar buttons, WKWebView, menus, updater, debug snapshot
Sources/SlackTodos/Resources companion.js (trimming) and companion.css
Tests/SlackTodosTests/       XCTest suite for SlackTodosCore
Tests/mock/slack-mock.html   A Slack-like page for exercising companion.js in a browser
install.sh                   Install, update and uninstall (what the curl command runs)
scripts/build-app.sh         Release build → signed .app (version from VERSION)
scripts/release.sh           Build, zip and publish a GitHub release
scripts/test-install.sh      Tests install.sh in a temp folder
scripts/make-icon.swift      Builds the app icon from assets/AppIcon-source.png (on a macOS rounded tile)
assets/AppIcon-source.png    Icon artwork; replace it and rebuild to change the icon
```

---

Not affiliated with or endorsed by Slack Technologies. Slack is a trademark of Slack Technologies, LLC.

Licensed under the [MIT License](LICENSE).
