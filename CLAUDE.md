# DataArm

Read [CONTRIBUTING.md](CONTRIBUTING.md) before writing code: it has the commands, the map of the code and the rules.
Then read the file in `docs/` that matches the task.

For coding agents in particular:

- Never start the app without `--store-dir <temporary folder>`, so a person's real connections, consoles and Keychain
  are never touched. Add `--screenshot-dir <folder>` to look at a screen. Like a self-test, that run
  keeps its windows behind the wallpaper (`App/QuietRun.swift`). Show a window with `window.present()`.
- Only connect to the Docker MySQL on port 33306.
- Tests passing is not enough for a screen change. Look at the PNG in light and dark, and say what a capture cannot
  show (hover, a real full-screen switch, an open system menu).
