# Traps

Problems that were hit and fixed. Each entry: what a person saw, the real cause, the fix, and the rule it
leaves. Read the group that matches your task before you start.

## Keychain and signing

**The Keychain asked "Allow / Always Allow" again and again after an import, and again after every new build.**
- Cause 1: reading another program's Keychain item always asks, once per item. The import read every password
  up front.
- Cause 2: a build without a fixed certificate gets a new throwaway signature. To the Keychain that is a new
  app, so it asks again for every item DataArm itself saved.
- Fix: import reads no password (`Store/ImportedPasswords.swift`); the first connect reads one item and saves
  DataArm's own copy. Builds are signed with the fixed "DataArm Dev" certificate.
- Rule: looking whether an item exists (`kSecReturnAttributes`) never asks; reading the secret does. Never ship
  a DMG with the throwaway signature. `make dmg` refuses unless `ADHOC=1`.

**`codesign` fails with `errSecInternalComponent`.**
- Cause: signing with a keychain certificate does not work from a sandboxed shell, such as a coding agent's.
- Rule: run `make app` and `make dmg` from a normal shell.

## Connections and transactions

**A query returned 0 rows in DataArm while another client showed thousands.**
- Cause: a production console starts in Manual commit (`autocommit = 0`). The first SELECT opened a
  REPEATABLE READ transaction, so every later SELECT read the data as it was at that moment.
- Fix: in Manual mode a plain read with nothing pending is followed by a quiet COMMIT
  (`StatementCheck.isPlainRead`, `Driver/TransactionTracker.swift`, `Tabs/Query/QueryRun.swift`). When reads are
  frozen on purpose (a write is pending), a note above the result says so.
- Rule: an empty result must say which connection and database it came from, and when.

**Manual commit was silently lost.**
- Cause: an idle tab connection was reopened quietly, and the new connection was back on autocommit.
- Fix: `QueryConnection.ensureLive()` restores the settings, and the console says the connection was reopened.
- Rule: after any reopen, put back every session setting (read-only, autocommit, database) and tell the person.

**⌘W on a console froze the app for seconds.**
- Causes: the TLS goodbye waited 5 seconds per connection; a session
  closed its connections one after another; the tab waited for all of it.
- Fix: the tab closes at once; `ServerConnection.close()` is capped at 1 second and then drops the socket;
  `Session.close()` closes all connections at the same time.
- Rule: no close path may wait on the network.

**Big results and idle tabs.** Packets over 16 MB must be joined; idle tab connections are pinged. Both are in
`Driver/` with wire tests.

## AppKit

**Lines were drawn through the text of the Explain Plan header, and cards over the buttons below.**
- Cause: since macOS 14 a view does not clip to its bounds, so the diagram painted its grid over its neighbours.
- Fix: `clipsToBounds = true` on the diagram.
- Rule: a view with its own `draw(_:)` that fills more than its bounds must clip.

**Quitting with the connection form open crashed the app.**
- Cause: quit first sends "cancel" to an open sheet. A SwiftUI sheet has no handler for it, and sending it one anyway
  raises an exception.
- Fix: ask `responds(to:)` first (`DataArmApplication.cancel`).

**A maximised home window sat in the middle of a black screen.**
- Cause: an Auto Layout constraint with priority above 510 (the window-resize priority) limits how large the
  window can grow. Full screen then centres the too-small window on black.
- Rule: a "pull this view wide" constraint gets priority below 510 (480 is used), plus a required `<=` for the
  gap you must keep.

**Crash: header cells freed twice.**
- Cause: `NSCell` copies raw bytes, so a copied cell shared Swift strings without retaining them.
- Rule: an `NSCell` subclass keeps its state behind one reference and retains it in `copy(with:)`.

**Sideways scrolling was slow (13 ms a frame).**
- Cause: row views as wide as all columns were re-rendered on every scroll.
- Fix: one window-sized canvas draws all visible cells; `NSTableView` keeps columns, header and scrolling.
  Colours are opaque and pre-mixed.

**Cells lagged behind the header while a column was resized or dragged.**
- Cause: `NSTableView` posts `columnDidResize` only when the drag ends.
- Fix: each grid column reports its own width change, and column edges come from the table's own layout.

**The header row vanished in full screen.** The empty compact toolbar that centres the traffic lights must be
dropped in full screen (`--fake-fullscreen` reproduces it).

**A tab's content painted over the tab strip.** Tab content is always clipped to its area.

**Ligatures.** JetBrains Mono joins `!=`, `->`, `>=`. In data that hides what the server sent. They are off.

**The SQL Generator sheet crashed.** Keep a strong reference to a sheet's controller for as long as it is open,
and handle a sheet with no tabs.

## Tests

**Test runs disturbed whoever was using the Mac.** `QuietRun` handles all three causes; show a window with
`window.present()`, never with `showWindow` or `makeKeyAndOrderFront`.
- The app was announced to macOS as a normal app before `setActivationPolicy` ran. `LSUIElement` is now set first.
- `NSWindowController.showWindow` also makes the window key and brings it forward.
- A sheet pulls its window onto the screen, even one that was never shown. Windows of a quiet run stay behind the wallpaper.
- Not fixable: macOS draws an open menu on top of everything, so a menu shows until it is captured.

**`swift test` says "no such module Testing".** Swift Testing is not on the default path without Xcode. Use the
`make` targets; they pass the flags.

**Core tests fail with "Too many connections" or connect timeouts.**
- Cause: the parallel run opens about 150 connections at once; the old limit was lower.
- Fix: the Docker MySQL allows 600 (`dev/docker-compose.yml`). On a busy Mac use `make test-serial`.

**Timing checks fail now and then.** The typing-speed checks (`--selftest-query`) and header-drag checks
(`--grid-demo --selftest`) fail in roughly one run in three when the Mac is busy or the mouse moves. Run again,
and run five times before calling a suite green. This is a known open flake, not a reason to loosen a check.

**Tests left scratch databases behind.** Tests that create a database drop it on a session of their own.

## Looking at the app

**A test run took the user's keystrokes or clicks.** Screenshot runs are accessory apps, never come to the
front, and ignore the mouse. Never launch the app without `--store-dir` and `--screenshot-dir`.

**`--open-query` showed no result.** It only opens the console. Add `--query-run` (and `--query-manual` for
Manual mode).

**`--env-filter production` showed all environments on a fresh store.** The demo seeds its profiles after the
filter is first applied, and a filter with no matches resets. Seed first or use an existing store folder.

## Build

- The signing certificate is made once by `bash dev/make-signing-cert.sh`, in your own login keychain.
- `VERSION` is fixed in the `Makefile` (`0.1.0`). The build number is what tells builds apart.
- `build/` keeps every old DMG. Share only the newest one.
- `make dmg` builds the disk image without mounting it, and builds the two-chip app through a second `make`.
- The build number is the commit count, so commit before building a DMG you will share. A build from a tree
  with changes is marked `-dirty`.
- Old DMGs with the throwaway signature must not be shared. Check with
  `codesign -dv --verbose=2 build/DataArm.app` and look for `Authority=DataArm Dev`.
