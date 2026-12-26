# Contributing to DataArm

Thank you for helping. Small, focused pull requests are the easiest to review. For anything large, or a new dependency,
open an issue first so we can agree on the shape.

## Build and test

You need Swift 6.2 or newer. Apple's Command Line Tools are enough (`xcode-select --install`); Xcode works too. Docker is only for the tests.

| Command | What it does |
|---|---|
| `make run` | Build `build/DataArm.app` and open it |
| `make app` | Build it without opening it |
| `make db-up` | Start the test MySQL in Docker on `127.0.0.1:33306` (user `root`, password `dataarm`) |
| `make test` | All tests |
| `make test-unit` | Only the tests that need no database, one at a time. The GitHub build runs these |
| `make test-serial` | All tests one at a time. Use it when a busy Mac causes timeouts |
| `make db-reset` | Wipe the test database and fill it again |
| `make dmg` | Pack a disk image for Apple Silicon and Intel. Needs the certificate from `dev/make-signing-cert.sh` |

Plain `swift test` fails with "no such module Testing" when only the Command Line Tools are installed. The Makefile
passes the flags it needs. Tests use Swift Testing (`@Test`, `#expect`), not XCTest.

**Tests may only touch the Docker database on port 33306**, never one on the usual port 3306.

### The app tests itself

There is no Xcode UI testing here. The app has flags that drive its real windows and print a pass or fail line for each
check:

```sh
build/DataArm.app/Contents/MacOS/DataArm --store-dir "$(mktemp -d)" --selftest-shell
```

The others are `--selftest-query`, `-table`, `-tools`, `-diagram`, `-modify`, `-services`, `-release`, `-tooltips`, and
`--grid-demo --selftest`. Always pass `--store-dir`, so a test never touches your own connections. The typing-speed checks
(query) and header-drag checks (grid) can fail on a busy Mac. Run them again before blaming a change.

### Looking at a screen

`--screenshot-dir <folder>` makes the app write PNGs of its own windows and quit. Add `--dark` or `--light`:

```sh
build/DataArm.app/Contents/MacOS/DataArm --store-dir "$(mktemp -d)" --screenshot-dir shots --dark \
  --open-test-connection --open-query "SELECT * FROM orders" --query-run
```

The other flags are in `LaunchOptions` (`Sources/DataArm/App/AppServices.swift`). Please attach a light and a dark picture
to a pull request that changes a screen.

## Map of the code

```
Sources/DataArmCore/      No AppKit or SwiftUI. Everything here has tests.
  Model/                  Shared types
  Driver/                 MySQL connections, sessions, cancel, SSH tunnel, transaction tracking
  Schema/                 Reads information_schema; table design, ALTER and DDL scripts
  SQL/                    Splitter, tokenizer, quoting, read-only checks, formatter
  Export/                 CSV, TSV, JSON, SQL, HTML, XML, Excel and Markdown writers; clipboard parser
  Store/                  Saved connections, Keychain, consoles as files, history, favourites, imports
  Edit/                   Turns pending grid edits into UPDATE, INSERT and DELETE
  Plan/                   Reads EXPLAIN output and explains it in plain words
  Diagram/                ER diagram: loading, layout, routing, guessed links
  Metrics/                Process list and metric boards
  Report/, Update/        Report a Problem; the optional update check
Sources/DataArm/          The app
  App/                    Entry point, menus, launch flags
  Connections/            Home window and connection form
  Workspace/              Main window: header, tree, tabs, status bar, Services panel
  Grid/                   The data grid. Knows nothing about MySQL
  Editor/                 SQL text view, highlighting, completion
  Tabs/                   Table (data and edits), Query (consoles and results), Structure
  Tools/                  Diagram, Modify Table, process list, metrics
  ExportUI/               Export sheet
  Release/                Build info, update notice, Report a Problem window
  Theme/                  Every colour, font and size
Tests/DataArmCoreTests/   One folder per DataArmCore folder
dev/                      Test database, Info.plist, fonts, icon and certificate scripts
docs/                     Decisions, design language, traps
```

| To change | Start in |
|---|---|
| The console bar (Run, Stop, Tx, Commit) | `Tabs/Query/QueryBar.swift`, which calls `QueryTab.swift` |
| Running a statement, manual commit | `Tabs/Query/QueryRun.swift`, `DataArmCore/Driver/TransactionTracker.swift` |
| Table data, edits, paste | `Tabs/Table/TableTab.swift`, `TableEngine.swift` |
| The tree and its menu | `Workspace/SidebarViewController.swift`, `TreeMenu.swift` |
| Menus and shortcuts | `App/MainMenu.swift` |
| Opening and closing connections | `DataArmCore/Driver/Session.swift`, `ServerConnection.swift` |

## House rules

**Code**

- Swift 5 language mode, `async`/`await` and actors. No Combine. No new dependency without asking.
- Nothing blocks the main thread. All database and file work runs off it.
- AppKit for anything that scrolls a lot or takes typing. SwiftUI is fine for forms and small panels.
- No storyboards, xibs, asset catalogs or `#Preview`: they need Xcode. Icons are SF Symbols.
- Colours come from the system or `Theme/`, never a hex value in a view.
- Errors shown to a person are `DataArmError`. No driver type leaves `Driver/`.
- Quote names and values with the helpers in `SQL/`. Never join user input into SQL by hand.
- Every behaviour in `DataArmCore` has a test. A bug fix comes with a check that fails without it.
- Comments say why, not what.

**Safety**

- A write on a tab connection must pass `askedBy: .person`. The default refuses.
- Never write a password to disk or to a log.
- Never put real hosts, table names or data in code, tests, screenshots or issues.

**Screens**

- Every feature has a visible button or menu item, and every icon-only control has a tooltip.
- Use plain, short words. [docs/design-language.md](docs/design-language.md) has the rest.

Read [docs/decisions.md](docs/decisions.md) before a larger change, and [docs/traps.md](docs/traps.md) before a long debugging
session. If a change makes one of them untrue, update it in the same pull request.
