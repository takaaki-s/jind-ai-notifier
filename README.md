**English** | [日本語](README.ja.md)

# jind-ai-notifier

A notification plugin for [jind-ai](https://github.com/takaaki-s/jind-ai)
(`jin`). It also doubles as the official example for jind-ai's plugin
mechanism — one manifest, one shell script, no build step.

## What it does

- Keeps at most **one pending notification per session**. A newer notification
  for the same session replaces the old one; history never piles up.
- Only two kinds are stocked: **task completion** (done) and **permission
  requests**. Errors are ignored.
- When a session transitions back to **thinking** (someone is attending it),
  its entry is dropped automatically — the list always means "sessions still
  waiting for a human".
- A key binding opens a tmux **popup listing the pending sessions**. Selecting
  one focuses that session and consumes its entry; merely viewing the list
  consumes nothing.
- Each event also fires a **desktop notification**; clicking it focuses that
  session directly.
- Each event also plays a **notification sound** — on by default using your
  system's standard sound, switchable off or pointed at your own file (see
  [Notification sound](#notification-sound)).

## Requirements

- **jin (jind-ai)** — the manifest is `schema_version: 2` and uses
  `actions[].listener` to hide the internal event listener from the
  palette; the plugin also relies on `jin pane popup --here`,
  `jin session focus`, and the `JIN_NOTIFY_KIND` / caller-tmux
  environment.
- **bash 4+**
- **Linux**: `notify-send` plus an **action-capable** notification daemon
  (dunst / mako / GNOME Shell, ...) for click-to-focus.

Writes to the stock file are serialized on every platform — nothing to install
(see [State / files](#state--files)).

Optional:

- **fzf** — a nicer, fuzzy-searchable list UI. Without it the popup falls back
  to a numbered prompt.
- **macOS**: `terminal-notifier` — enables click-to-focus (best-effort).
  Without it you still get a plain notification.
- **An audio player** for the notification sound — the first of `afplay`,
  `paplay`, `pw-play`, `ffplay`, `play` (sox), `aplay` (WAV only) found on
  `PATH` is used. Without any of them the plugin logs a line and stays silent.
  On a headless host with no audio device at all, `sound_command` reaches the
  machine that does have one — see [Notification sound](#notification-sound).

## Install

From the jin plugin registry (SHA-pinned via the registry entry):

```bash
jin plugin install jind-ai-notifier
```

Or from the git URL directly:

```bash
jin plugin install github.com/takaaki-s/jind-ai-notifier
```

Either path installs the plugin under the directory named by the manifest's
`name:` field — `jind-ai-notifier` — and that same name is the verb you pass
to `jin plugin run`. So every command below uses `jind-ai-notifier`, e.g.
`jin plugin run jind-ai-notifier`.

For development, symlink a local checkout in place instead:

```bash
jin plugin install --link .
```

## Usage

The plugin declares two actions in its manifest:

| Action | Fires | What it does |
|--------|-------|--------------|
| `list` (default) | manual (`jin plugin run jind-ai-notifier` / palette / keybinding) | opens the pending-sessions popup |
| `listen` | `status_changed` events (automatic; `listener: true`, hidden from the palette) | maintains the stock file and fires the desktop notification |

The script carries a third verb, `sound-test`, that is deliberately **not** an
action — no manifest entry, so no palette entry and no popup. You run it by
hand from a shell; see [Is the sound working?](#is-the-sound-working).

You get the desktop notifications automatically once the plugin is
installed and enabled — the `listen` action wires itself to every session
status change. To open the popup, declare a shortcut in your `jin` config
so `jin ui` wires it up:

```yaml
# ~/.config/jind-ai/config.yaml
keybindings:
  plugins:
    jind-ai-notifier:
      actions:
        list:
          keys: ["M-n"]
```

Restart `jin ui` and press **Alt+N** (`M-n`) to open the popup. Because
`jin` registers this as an outer tmux **root** binding, it fires
regardless of which pane currently has focus — the TUI, an agent pane,
or anywhere else inside the `jin ui` session.

Popup controls:

- **enter** — focus the selected session (and consume its entry).
- **esc / q** — close without changing anything (`esc` with fzf, `q` at the
  numbered prompt).

With fzf the list is fuzzy-searchable; without it, type the row number and
press enter.

Reading the list — one line per session, newest first:

- `✓ done` (green) — task complete. The row also shows a fragment of the last
  assistant message.
- `⏸ wait` (yellow) — waiting for permission.

Dead sessions (killed or deleted) are pruned from the list when it opens.
Clicking a desktop notification focuses that session directly, without opening
the popup.

## Customization

### Notification sound

Both notification kinds play a sound. Settings live in the plugin's own config
file — plugin processes run with an allowlisted environment that passes nothing
of your shell, so an environment variable would never reach it:

```
~/.config/jind-ai-notifier/config
```

```ini
# on | off — default: on. The master switch for everything below.
sound = on

# Sound to play. Default: the first readable entry of
#   /usr/share/sounds/freedesktop/stereo/{complete,message,bell}.oga
#   /System/Library/Sounds/Glass.aiff
# A leading ~/ is expanded.
sound_file = ~/sounds/ding.oga

# Escape hatch: run this instead of the built-in player (see below).
# sound_command = ...
```

The file is optional — without it you get the standard system sound. `key =
value` lines, `#` starts a whole-line comment (so a `#` inside a path or a
command is safe), and values may be quoted to keep surrounding spaces. An
unknown key or a bad value is reported on the plugin log and skipped; it never
breaks a dispatch.

Nothing to play (no `sound_file`, no system sound found) or nothing to play it
with (no audio player on `PATH`) is not an error either — the run logs one line
and continues to the desktop notification.

#### Is the sound working?

Every failure above is a deliberate, silent no-op: the player is detached, so
even its exit status is discarded, and the one line that does get logged goes
to the plugin log rather than to you. A typo'd `sound_file`, a muted mixer and
a perfectly good setup are therefore indistinguishable — you hear nothing
either way. So ask directly, from a shell:

```bash
~/.local/share/jind-ai/plugins/jind-ai-notifier/notifier.sh sound-test
```

It reports what your config resolved to and then plays it **in the
foreground**, so a player that exits non-zero says so:

```
notifier: sound self-test

  config         ~/.config/jind-ai-notifier/config
  sound          on
  sound_file     ~/sounds/ding.oga (from config)
  player         paplay ~/sounds/ding.oga

playing in the foreground (a real dispatch detaches it)...

The player exited 0.
If you heard nothing, the config is fine and the fault is downstream —
mixer, output device, or volume.
```

It takes exactly the path a real notification takes, so `sound_command` is run
too — synchronously, with its output shown. The verb exits non-zero when the
sound path is provably broken, so it works from a script as well as by eye.

There is no `jin plugin run` form and no palette entry: `sound-test` is not in
the manifest's `actions[]` at all. A diagnostic is something you reach for
once, on purpose, with a shell already in front of you — a popup would close
over its report, and a palette entry would cost everyone a permanent line for
it.

That does mean a `sound_command` reading `JIN_TMUX_PANE_ID` — the [terminal
bell](#custom-command-sound_command) recipe does — finds it empty here, since
your shell is not a plugin dispatch. Supply it yourself to test that one:

```bash
JIN_TMUX_PANE_ID=$(tmux -L jin display -p '#{pane_id}') \
  ~/.local/share/jind-ai/plugins/jind-ai-notifier/notifier.sh sound-test
```

And the plugin log still holds what past dispatches said:

```bash
tail ~/.local/state/jind-ai/plugin-logs/jind-ai-notifier.log
```

#### Custom command (`sound_command`)

Playing a file locally only works when the machine running `jin` is the machine
you are sitting at. Over ssh it usually is not: the speakers are at the other
end of the connection, and how you reach them is yours to decide — an ncat
listener, an ssh callback, a webhook, the terminal bell. So instead of guessing,
`sound_command` hands the notification to a shell snippet of your own. When it
is set, the built-in file/player path is skipped entirely.

The snippet runs through `bash -c` with the notification in its environment, on
top of the `JIN_*` variables every plugin run carries (`JIN_SESSION_ID`,
`JIN_TMUX_PANE_ID`, `JIN_BIN`, ...):

| Variable | Value |
|----------|-------|
| `NOTIFIER_KIND` | `task-complete` or `permission` |
| `NOTIFIER_NAME` | session description |
| `NOTIFIER_SUMMARY` | last assistant message fragment (empty for `permission`) |
| `NOTIFIER_SOUND_FILE` | resolved `sound_file` / default sound, empty when none |

**Terminal bell** — write BEL into the session's pane, and the terminal at your
end of the ssh connection rings it. No audio stack needed on the jin host:

```ini
sound_command = t=$(tmux -L jin display -p -t "$JIN_TMUX_PANE_ID" '#{pane_tty}') && [ -n "$t" ] && printf '\a' > "$t"
```

(Requires `visual-bell off` in tmux and an audible bell in your terminal
emulator — many disable it by default.)

The `-n "$t"` guard is not decoration: when the pane is already gone — a session
killed right after it finished — `tmux display -p` prints nothing and still
exits 0, and the unguarded form would redirect into an empty filename and leave
`bash: line 1: : No such file or directory` in the plugin log.

**A listener on the machine with the speakers** — start one there:

```bash
ncat -lk 7777 --sh-exec 'paplay ~/sounds/ding.oga'   # afplay on macOS
```

and poke it from the jin host:

```ini
sound_command = printf '%s\n' "$NOTIFIER_KIND" | ncat -w1 --send-only 192.168.1.10 7777
```

If the listening machine is not reachable inbound (laptop, NAT), forward the
port when you connect — `ssh -R 7777:localhost:7777 jin-host` — and send to
`localhost 7777` instead.

**ssh callback** — no listener, but needs a key that can log back in:

```ini
sound_command = ssh -o BatchMode=yes desktop 'paplay ~/sounds/ding.oga'
```

Notes:

- `sound = off` silences the custom command too — it is the master switch.
- The command is detached: it never delays the desktop notification, and a
  snippet that hangs is torn down with the run at the manifest timeout (90s).
- Its stdout is discarded, its stderr lands in the plugin log — that is where to
  look when a snippet misbehaves.
- It runs with your privileges, from a file only you should be able to write.

### Popup size

The plugin ships with `popup: { width: 70, height: 60 }` declared in
`jind-ai-plugin.yaml` — the popup fills 70% × 60% of the terminal by default.
To use a different size, override it in your `jin` config under
`popups.plugins.jind-ai-notifier` (percentages of the terminal, 1–100 each):

```yaml
# ~/.config/jind-ai/config.yaml
popups:
  plugins:
    jind-ai-notifier:
      width: 80
      height: 50
```

User config wins over the manifest default. See jin's [Popup Sizes
guide](https://github.com/takaaki-s/jind-ai/blob/main/docs/tui-guide.md#popup-sizes)
for the full resolution chain.

## State / files

The stock lives at:

```
~/.local/state/jind-ai-notifier/stock.tsv
```

(The path is fixed: plugin processes run with an allowlisted environment that
strips `XDG_STATE_HOME`.) It is a plain TSV, one line per session. To clear
everything, just remove it — the plugin recreates it on the next event:

```bash
rm ~/.local/state/jind-ai-notifier/stock.tsv
```

### Locking

Sessions finish independently, so two runs can update the stock at the same
moment. `stock_upsert` is a read-modify-write, so unserialized that would
silently drop one of the two notifications. Writers therefore take an exclusive
lock next to the stock, through whichever of two tiers this machine supports:

| Tier | Lock | Used when |
|------|------|-----------|
| `flock(1)` | `stock.lock` | the command exists — every Linux, and macOS with Homebrew's `flock` or `util-linux` (the keg-only path is probed, so it need not be on `PATH`) |
| `mkdir(2)` | `stock.lock.d` | no `flock` — a stock macOS. `mkdir` is atomic on every POSIX filesystem, which is all an exclusive lock needs |

Both give up after 5s and skip the mutation rather than eat into the plugin
timeout. Nothing to install, and nothing is logged on the normal path — a
notifier that chattered about locks into its own popup would be worse than one
that stayed quiet.

A run killed while holding the `mkdir` lock leaves the directory behind. The
next run notices that no live process claims it and reclaims it, once, after
waiting the full 5s first — a holder that is merely slow is never torn down.
Should you ever want to clear it by hand:

```bash
rm -rf ~/.local/state/jind-ai-notifier/stock.lock.d
```

## As a plugin example

This repository is the reference example for jind-ai's plugin mechanism.
Everything lives in [`notifier.sh`](notifier.sh); a few conventions worth
copying into your own plugin:

- **Two actions, one script — dispatch on argv.** The user-facing
  action and the event listener sit side-by-side in `actions[]`, each
  invoking the same script with a different verb. `main()` is a flat
  `case` over `$1`, which keeps the shared helpers (locking, stock I/O,
  sanitising) in one file without splitting into `notify.sh` /
  `list.sh`. See the Usage table for what each verb does.
- **Popups don't inherit `JIN_*`.** tmux spawns the popup process fresh, so
  `mode_action` passes everything it needs on the command line: an
  env-assignment prefix (`env JIN_BIN=... JIN_SOCKET=...`) plus `printf '%q '`
  to collapse the whole inner command into a **single token** — `jin pane popup
  -- ...` re-joins trailing arguments with spaces, which would corrupt paths.
- **Always call back through `"${JIN_BIN:-jin}"`.** The `jin` on `PATH` may be
  older than the daemon that dispatched us (`JIN` is resolved once at the top
  of the script).
- **Fail open everywhere.** A lock not acquired within 5s (`with_lock`), a
  missing `notify-send` (`desktop_notify`), a dead session — each logs to
  stderr and returns 0. No notification is worth blocking a session's status
  pipeline.
- **Carry user settings in your own config file.** A run inherits an
  allowlisted environment (`PATH`/`HOME`/`USER`/`SHELL`/`LANG`/`TERM`/`LC_*`)
  and nothing of the user's shell, so an env var is not a settings channel:
  read `~/.config/<plugin>/config` yourself (`load_config`) and fail open on
  every parse error — a typo in a config file must not take a session's status
  pipeline down with it. The same allowlist is why `play_sound` rebuilds
  `XDG_RUNTIME_DIR`: without it a PulseAudio/PipeWire client cannot find its
  socket, and the plugin would be silently mute.
- **State lives outside the plugin directory.** `~/.local/state/...`, not the
  plugin dir: `jin plugin update` replaces the directory wholesale, and the
  plugin's allowlisted environment strips `XDG_STATE_HOME` anyway (see the
  comment above `STATE_DIR`).
- **Ship a way to see the silence — but not everything is an action.**
  Everything in the sound path fails open and detached, which is right for a
  dispatch and useless for a user: a typo'd path and a muted mixer both present
  as nothing happening. So the plugin also ships `sound-test`, which walks the
  same config precedence but reports each resolution and runs the player in the
  foreground. Note where it lives: `main()` handles the verb, `actions[]` does
  not declare it. `actions[]` is a **palette contract**, not an index of what
  your script can do — a diagnostic you reach for once a year does not earn a
  permanent entry in everyone's action list, and a popup would close over the
  report you opened it for. Leaving a verb out of the manifest is a design
  choice available to you, not an omission.
- **Lock portably, or your Linux-only helper is a macOS data race.** `flock(1)`
  is util-linux, so it is simply absent from a stock macOS. Running unlocked
  there is not fail-open: `stock_upsert` is a read-modify-write, so two
  sessions finishing at once drop one of the two notifications. `with_lock`
  falls back to a `mkdir` lock instead — `mkdir(2)` is atomic on every POSIX
  filesystem (see [Locking](#locking)). The rule generalises: before writing
  "not found, continuing anyway" to stderr, work out whether *anyone* is
  reading that stderr, and what it actually costs to continue.

## Development

Tests use bats-core plus shellcheck; the test framework is vendored on demand
(cloned by CI and developers, not committed).

```bash
# lint
shellcheck notifier.sh test/stubs/jin

# tests: clone bats-core once, then run
git clone --depth 1 https://github.com/bats-core/bats-core.git test/lib/bats-core
test/lib/bats-core/bin/bats test
```

The tests point `JIN_BIN` at a stub (`test/stubs/jin`), so the whole
listener / consume flow runs without a live daemon — itself a demonstration of
the `"${JIN_BIN:-jin}"` contract. CI
([`.github/workflows/ci.yml`](.github/workflows/ci.yml)) runs exactly these two
steps on ubuntu-latest.

## License

MIT. See [LICENSE](LICENSE).
