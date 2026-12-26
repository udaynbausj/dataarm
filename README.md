<div align="center">

<img src="docs/images/icon.png" width="128" alt="DataArm icon">

# DataArm

**A calm, native MySQL client for the Mac.**<br>
Opens in a blink, stays out of your way, and is careful with production.

[![build](https://github.com/udaynbausj/dataarm/actions/workflows/build.yml/badge.svg)](https://github.com/udaynbausj/dataarm/actions/workflows/build.yml)
[![licence: MIT](https://img.shields.io/badge/licence-MIT-blue.svg)](LICENSE)
![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Swift 6.2+](https://img.shields.io/badge/Swift-6.2%2B-F05138?logo=swift&logoColor=white)

[Quick start](#quick-start) · [Tour](#tour) · [Safety on production](#safety-on-production) · [Shortcuts](#keyboard-shortcuts) · [How it is built](#how-it-is-built) · [Limits](#limits)

</div>

![A console with a query and its result](docs/images/console-dark.png)

## Why DataArm

**It is light.** A real Mac app in Swift and AppKit. No Electron, no web views, no Java.

| | |
|---|---|
| Launch to first window | about 0.25 seconds |
| Memory, just opened | 20 MB |
| Memory, showing a 50,000-row result | 99 MB |
| App size | 21 MB |

<sub>Measured on an Apple M4 Pro with macOS 26.5. Memory is the physical footprint that <code>footprint</code> reports.
The size is for a build for one kind of chip.</sub>

**It is careful with production.** A read-only connection cannot change data. A production connection that can write
is marked, and starts in manual commit. Nothing writes unless you asked for that exact action.

**It shows exactly what the server sent.** Values are never reformatted, rounded or converted to your time zone.

**It keeps to itself.** No account and no telemetry. DataArm talks to your databases and nothing else. Passwords live
in the macOS Keychain.

## Quick start

To build it you need Swift 6.2 or newer (`swift --version` tells you). It comes with Apple's Command Line Tools:
`xcode-select --install`. You do not need Xcode. The app itself runs on macOS 14 or newer.

```sh
git clone https://github.com/udaynbausj/dataarm.git
cd dataarm
make run
```

That builds `build/DataArm.app` and opens it. Drag the app to Applications to keep it.

Then connect in one of two ways:

- **New Connection**: fill in the host, user and password. Add an SSH tunnel if you need one.
- **Import…**: bring your connections over from DataGrip or MySQL Workbench. Passwords stay in the Keychain. The first
  time you open an imported connection, macOS asks once whether DataArm may read that one password.

<details>
<summary><b>No database at hand? Try it with sample data</b></summary>

<br>

With Docker running, this starts a small shop database on `127.0.0.1:33306`, with 300,000 orders in it:

```sh
make db-up
```

Connect with user `root`, password `dataarm` and database `dataarm_shop`. The screenshots on this page use it (the home window shows made-up connections).
`make db-down` stops it.

</details>

<details>
<summary><b>macOS asks for a saved password again after I rebuild</b></summary>

<br>

Without a fixed signature, every build looks like a new app to the Keychain. Run this once to make a signing
certificate that stays on your Mac, then build again:

```sh
bash dev/make-signing-cert.sh
```

</details>

## Tour

### Write and run SQL

Autocomplete, syntax colours, and red marks for mistakes while you type. Run one statement or all of them, stop a slow
one, and see timings and warnings. Consoles are plain `.sql` files that are always saved, with local history, query
history and favourites.

### Browse and edit data

![A table tab in light mode](docs/images/table-light.png)

Filter and sort with real `WHERE` and `ORDER BY` fields. Edit cells, paste blocks of rows or clone a row, then submit it
all in one transaction. Copy as CSV, TSV, JSON, SQL or Markdown. Export to those, or to Excel, HTML or XML. Exports
stream to disk and are not cut off.

### Understand a slow query

![Explain Plan as a diagram, with findings above it](docs/images/plan-dark.png)

Explain Plan as a diagram, a tree or the raw output, with findings in plain words: which table is scanned, why no index
was used, and what gets sorted.

### Change a table without surprises

<img src="docs/images/modify-light.png" width="720" alt="Modify Table with the DDL preview and its risks">

Modify Table shows the exact DDL as you edit, and warns about the risky parts before anything runs.

### See the whole schema

![An ER diagram of the sample database](docs/images/diagram-dark.png)

An ER diagram of any database. Links that were never declared as foreign keys are guessed from the column names and
drawn dashed, so you can confirm or drop them.

### And the rest

- One window for every connection, each with its own colour and folder
- A process list, small charts and metric boards
- DDL scripts for tables, views, routines or a whole database
- Light and dark mode, and a button or menu item for every feature

<img src="docs/images/home-dark.png" width="640" alt="The home window with connections grouped by folder">

## Safety on production

| When | DataArm |
|---|---|
| A connection is **read-only** | checks every statement before sending it, **and** tells the server to refuse writes. Two separate locks |
| A **production** connection can write | marks it with an orange `RW` and starts its consoles in manual commit: changes to rows are not saved until you press Commit. MySQL itself commits `CREATE`, `ALTER` and `DROP` at once |
| You **edit rows** on production | asks before the first change of a session, unless you told it not to for that connection |
| You **modify a table** | shows the exact DDL and its risks first |
| You press **Refresh** | never runs a write again |
| You run **Explain Analyze** | refuses anything that is not a plain read, because MySQL really runs the statement |

These are guard rails, not a replacement for database permissions. For production, use a database user that can only do
what you need.

## Keyboard shortcuts

| | | | |
|---|---|---|---|
| Run | `⌘↩` | Open a table by name | `⌘P` |
| Stop the query | `⌘.` | New console | `⌘T` |
| Explain Plan | `⌥⌘↩` | Close tab | `⌘W` |
| Reformat SQL | `⌥⌘L` | Next / previous tab | `⇧⌘]` / `⇧⌘[` |
| Submit edits | `⌘S` | Filter the Database Explorer | `⇧⌘F` |
| Export | `⇧⌘E` | Show or hide the Database Explorer | `⌃⌘S` |
| Refresh | `⌘R` | Query history | `⌃⌘H` |

## How it is built

```mermaid
flowchart LR
    subgraph app["DataArm (AppKit)"]
        T1["Console tab"]
        T2["Table tab"]
        E["Database Explorer"]
    end
    subgraph core["DataArmCore (no UI)"]
        S["Session<br/>one per connection"]
        Q1["Tab connection"]
        Q2["Tab connection"]
        C["Control connection"]
    end
    T1 --> Q1
    T2 --> Q2
    E --> C
    S -. opens .-> Q1
    S -. opens .-> Q2
    S -. opens .-> C
    Q1 --> DB[("MySQL")]
    Q2 --> DB
    C -- "schema reads, KILL QUERY" --> DB
```

- **Every tab has its own server connection**, so a slow query in one tab never blocks another.
- **Stop** sends `KILL QUERY` on the control connection. Your tab's connection stays usable.
- **An SSH tunnel** is the system's own `ssh`, so `~/.ssh/config`, your agent and jump hosts work as they do in Terminal.
  The connections above then go through it.
- **One direct dependency:** the MySQL driver, [vapor/mysql-nio](https://github.com/vapor/mysql-nio).

`DataArmCore` has over 700 tests, about 150 of them against a real MySQL in Docker. The app also tests its own windows: see
[CONTRIBUTING.md](CONTRIBUTING.md).

## Limits

- **MySQL only.** It is tested against MySQL 8.0. The driver needs 5.7 or newer. MariaDB has not been tried.
- **No download yet.** You build it yourself, and there is no automatic update.
- **Both "Required" TLS modes are checked after the login**, "Required and verified" too. If a server says it has no TLS, the driver still sends the login
  before DataArm drops the connection. Someone who controls the network could abuse that to learn your password, so use
  an SSH tunnel on a network you do not trust.
- **No `mysql_clear_password` logins**, which some LDAP and PAM setups need.
- **Stored procedures that return rows** are refused, because the driver does not support them.
- **Import Data from File…** is in the menu but does nothing yet.

## Contributing

Bug reports, ideas and pull requests are welcome. [CONTRIBUTING.md](CONTRIBUTING.md) has the build and test commands, a
map of the code and the house rules. The thinking behind the app is in [docs/decisions.md](docs/decisions.md) and
[docs/design-language.md](docs/design-language.md).

For a bug, **Help → Report a Problem…** writes a short report you can paste into an issue. It holds versions, counts and
error numbers, never your SQL or data, and it is not sent anywhere.

## Licence

[MIT](LICENSE). The driver, Swift packages and fonts keep their own licences: see
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

<sub>DataArm is an independent project. It is not affiliated with or endorsed by Oracle (MySQL, MySQL Workbench) or
JetBrains (DataGrip). Those names belong to their owners and are used here only to say what DataArm works with.</sub>
