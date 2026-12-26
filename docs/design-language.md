# Design language

How DataArm looks, reads and behaves. The values live in `Sources/DataArm/Theme/`; this file says what they are for
and the rules behind them. Where this file and the Theme code disagree, the code is right: fix this file.

## The bar

**Someone who knows a database IDE should feel at home in the first minute.** The layout, density, words and shortcuts
follow what those tools have in common, DataGrip most of all.

- Use SF Symbols. Never another product's icons, logos or artwork.
- What DataArm adds, such as the production marks, follows the rules below so it sits quietly in the same look.

## Rules

Each came from feedback on a real screen. Treat each as app-wide.

1. **Mark the exception, not the rule.** Red `PROD` on every row was tiring. An idle row shows only its small
   environment dot. The one thing that gets a mark is the risky case: production with write access shows an
   orange pencil with `RW`. A connected row shows a small outlined tag.
2. **One sign per fact.** Never two marks that say the same thing (a production pill plus a red dot plus a lock).
3. **Hover is not selection.** List rows on the home window get no hover shade. Only the selected row is filled.
4. **A control sits with the thing it acts on.** A refresh button in the wrong place is read as refreshing something else.
5. **Never stack two rows of tabs.** The home window has one: the environment filter.
6. **A group is centred as one unit.** The branding, New Connection and Import are one centred column.
7. **A label stays a label.** `WHERE` and `ORDER BY` are fixed grey words in front of their fields. Typing starts
   after them and never replaces them.
8. **A mark means one thing everywhere.** A lock means read-only, and nothing else.
9. **Say plainly what happened.** An empty result reads `0 rows · connection · database · time`. If reads are
   frozen in a transaction, or the connection was reopened, a notes strip above the result says so.
10. **No surprise prompts.** No Keychain popups on import; confirmations only where data can change.
11. **Elegant over loud.** Prefer a quiet glyph, a tooltip in words, or a drop-down over big coloured controls.

## Words

- Plain, short words in every label, message and tooltip. Sentence case. No jargon.
- "Console", "Database Explorer", "Services", "Submit", "Modify Table": the words people already know.
- Every icon-only control has a tooltip in words (`--selftest-tooltips` checks this).
- Errors shown to a person are `DataArmError` text. A server error reads `<message> (error <code>)`.

## Layout: islands

- Rounded panels ("islands", radius 10) on a backdrop, 6 pt apart and 6 pt from the window edge.
- Header row 44 pt in the title bar: traffic lights, connection switcher, panel buttons, all centred on the
  traffic lights (21 pt down). In full screen the empty toolbar is dropped so this row stays visible.
- Tab bar 40 pt; the selected tab is a 28 pt pill with a blue outline. Status bar (breadcrumb, connection
  state) 32 pt on the backdrop.
- Sidebar 200 to 420 pt wide, rows 24 pt, one tree level = 17 pt. Narrow windows fold the sidebars.
- Connection colour: a 3 pt strip under the header, and a short colour mark on each tab.

## Type

- **Inter 13** for chrome (tree, tabs, toolbars); 12 for counts and dim notes. Bundled in `dev/fonts`, with the
  system face as the fallback.
- **JetBrains Mono 13** for grid cells, the editor and the WHERE / ORDER BY fields; 12 for small code and line
  numbers. **Ligatures are off**: data must read exactly as sent (and shaping is twice as fast).
- Editor and logs use a 22 pt line pitch (5 pt extra under each line).

## Colour

- All colours come from `Theme` pairs (light, dark) or system semantic colours. Never a hex in a view.
- Accent is blue `#3574F0` in both modes.
- Dark surfaces: backdrop `#25282C`, island `#191A1D`, grid and editor `#1E1F22`.
- Environment: local grey, development teal, staging orange, production red. Connected green, reconnecting
  orange, lost red.
- A production console's bar has a faint red wash. Stop is red. Uncommitted work and warnings are orange.
- Check every screen in light and dark (`--dark`, `--light`).

## Grid

- Rows 26 pt, header 30 pt, 9 pt between a cell's edge and its text. Text is centred on its capital letters.
- Header: kind icon, column name, then filter and sort buttons. The type is in the tooltip and the column
  popover, not in the header. A sorted column shows one accent chevron.
- `NULL` shows as dim `<null>`. No zebra stripes by default. Numbers right-aligned. Row-number gutter on the
  grid's own ground.
- Edited cell: soft yellow with a mark on its left edge. New row green, deleted row red. All opaque colours.
- Long values: only the first 300 characters are laid out; the value viewer shows the rest.
- A floating pager pill sits over the bottom of a table grid.

## Motion and waiting

- Show a spinner only after 150 ms. Show running time while a query runs.
- Loading a table: a thin top bar, dimmed old rows, skeleton rows for a first load, a spinner on the tab.
- Motion is off when the system asks for reduced motion (`ShellTheme.Motion`, `--reduce-motion`).
- Nothing blocks the main thread. Closing a tab or a window is instant even when the network is slow.

## Keys

⌘↩ run, ⌥⌘↩ explain plan, ⌘. cancel, ⌘T new console, ⌘W close tab, ⇧⌘W close window, ⌘P open table by name,
⌘R refresh, ⌘S apply edits (the table toolbar calls it Submit), ⇧⌘E export, ⌥⌘L reformat, ⌥⌘O Output,
⇧⌘F filter the Database Explorer, ⌃⌘S Database Explorer, ⌘8 Services, ⌥⌘0 Consoles, ⌃⌘H history,
⇧⌘0 home window (the menu says Welcome Window), ⇧⌘D disconnect,
⌘C copy in the chosen format, ⌥⌘C copy column names, ⌘D clone row in a table (add to Favourites in a
console). `App/MainMenu.swift` holds the menu shortcuts.

## How to check a screen

Tests passing is not enough. Render the screen and look at it, in both modes, at the default size, a narrow
size and maximised (`--window-size`, `--welcome-size`, `--fake-fullscreen`). See "Looking at a screen" in
`CONTRIBUTING.md`. Things a capture cannot show (hover, a real full-screen switch, an open system menu) must be
said out loud as not checked, so someone can try them by hand.
