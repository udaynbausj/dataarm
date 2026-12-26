# Decisions

What was decided and why. To change one, open an issue first, and update this file with the change.

## What DataArm is

- A small, fast, native macOS MySQL client for people who spend their day in a database.
- Someone who knows a database IDE should feel at home at once: the usual layout, wording and shortcuts. See
  `design-language.md`.
- MySQL only. Another engine is a second kind of connection, not a small add-on.
- Every feature has a visible button or menu item. A shortcut alone does not count: a feature nobody can find does
  not exist.

## Shape of the app

- **One main window for every connection.** The left tree holds all saved connections. Tabs carry
  their connection's colour. The header, pills and status bar follow the active tab.
- **Consoles** is the word (never "scratchpad" or "query tab" in the UI). A console is a `.sql` file in
  `consoles/<connection>/` with a `.index.json`, named `console.sql`, `console_1.sql`.
  Closing a console tab keeps the file.
- **Home (welcome) window** opens first. It holds the branding, New Connection, Import, and the connection list.
- **Services panel** at the bottom lists sessions and an output log.

## Safety on production

- **A read-only connection has two locks.** Each statement is checked before it is sent (`SQL/StatementCheck`),
  and every connection runs `SET SESSION TRANSACTION READ ONLY`. Either lock alone is not enough.
- **DataArm never changes data unless a person asked for that exact action.** A write on a tab connection needs
  `askedBy: .person` at the call site. The default refuses before anything is sent. The control connection only
  reads and sends `KILL QUERY <id>`.
- Reload never runs a write again. Explain Analyze is refused for anything that is not a plain read. Export
  refuses statements that are not read-only.
- **A production console with write access starts in Manual commit** (`QueryTab.defaultManual`). Commit and
  Rollback are buttons on the console bar.
- **In Manual mode a plain read with nothing pending ends its transaction quietly.** Without this the first
  SELECT froze the view of the data and later reads returned old rows (see `traps.md`).
- Table edits: Submit applies at once in one transaction. Production asks once per session. Preview Pending
  Changes is on demand.
- Modify Table shows the exact DDL and its risks before anything runs, and asks on production.
- An open connection follows its saved settings: switching read-only on applies at once; other changes ask to
  reconnect.

## Data access

- **Each tab owns its own database connection**, opened on first use. A slow query in one tab never blocks
  another. Each tab has its own database and its own transaction.
- **Cancel** is `KILL QUERY <tab connection id>` on the session's control connection. The tab's connection stays
  usable.
- **Results are text.** MySQL's text protocol, values kept as `CellValue.text` or `.bytes`. Nothing is parsed
  into numbers or dates, so the grid shows exactly what the server sent.
- **Row limits.** Table tabs read a page at a time (500 by default; 100 / 500 / 1,000 / 5,000). Consoles stop
  at 50,000 rows by default and say so. Exports are not limited and stream to the file.
- **Closing never waits on the network.** The tab goes away at once; connections close in the background, each
  capped at 1 second and then dropped.
- **SSH** is `/usr/bin/ssh -N -L` as a child process. It dies with the session and with the app.
- Procedures that return rows are refused: the driver has no `CLIENT_MULTI_RESULTS`.

## Passwords

- Passwords live in the Keychain, keyed by the profile's `id`. Never on disk, never in a log.
- **No surprise Keychain popups.** An import reads no password. The profile remembers where the
  other program keeps it (`importedPassword`); the first connect reads that one item and saves DataArm's own copy.
  One popup per imported connection, once, is the least macOS allows.

## Build and release

- **Swift Package Manager only**, so Xcode is not needed. So: no storyboards, xibs, asset catalogs or
  `#Preview`; views are built in code; the app icon is drawn by `dev/make-icon.swift`.
- **AppKit first.** Grid is `NSTableView` drawing on one canvas, editor is `NSTextView`, tree is `NSOutlineView`.
  SwiftUI only for forms and small panels. No web views.
- **One direct dependency:** the MySQL driver, vapor/mysql-nio, pinned to an exact version.
- **Signing is a self-signed "DataArm Dev" certificate** in your own login keychain (`dev/make-signing-cert.sh`). It keeps every build the
  same app to the Keychain. `make dmg` stops without it. There is no Apple Developer ID, so the app is not
  notarised: macOS blocks the first open. On macOS 15 or newer the person clicks Open Anyway in System Settings
  under Privacy & Security; on macOS 14 they right-click the app and choose Open.
- **Build number = commit count.** The commit is marked `-dirty` when the tree has changes, so a report always
  points at what the person ran. `make dmg` builds for Apple Silicon and Intel.
- **Update check is off** unless the build is made with `UPDATE_URL`. Report a Problem keeps the last 20 problems
  on the Mac, shows the exact text its Copy button copies (versions, counts and error numbers; no SQL), and
  sends nothing anywhere.

## Testing

- `DataArmCore` has no UI imports and a test for every behaviour.
- **The app tests itself**, because there is no Xcode UI testing: `--selftest-*` flags drive real windows and
  print pass or fail. Screens are checked by eye from PNGs the app writes (`--screenshot-dir`).
- Tests touch only the Docker MySQL on port 33306. A MySQL on the usual port 3306 may hold real data.
