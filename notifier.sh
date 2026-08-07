#!/usr/bin/env bash
# jind-ai-notifier — per-session "latest notification" stock for jind-ai (jin).
#
# This plugin doubles as the official example for jind-ai's plugin mechanism.
# One file, a handful of verbs — each dispatched via the manifest's actions[]:
#
#   1. `notifier.sh listen` — event listener (schema-v2 `listener: true`
#      action, subscribes to status_changed via manifest `on:`). Keeps at
#      most one pending notification per session (task-complete /
#      permission), drops the entry when the session transitions to
#      "thinking" (someone is attending it), and fires a desktop
#      notification whose click focuses the session. Hidden from the
#      palette / help / completion — never surfaced as a manual action.
#   2. `notifier.sh list` — user-invoked action (default). Opens a tmux
#      popup over the caller's own pane listing sessions with pending
#      notifications; picking one focuses it and consumes the entry.
#   3. `notifier.sh sound-test` — user-invoked action. Same popup, but it
#      reports what the sound config resolved to and plays it in the
#      foreground. Everything in the dispatch-time sound path is a silent
#      fail-open no-op, so without this a typo'd sound_file and a muted
#      mixer are indistinguishable: you hear nothing either way.
#   4. `notifier.sh --list <stock-file>` / `--sound-test` — the inner UIs
#      that run inside the popup. tmux spawns them fresh, so they inherit
#      NO JIN_* env vars; everything they need travels on the command line
#      (see popup_self). `--sound-test` is also the shell-friendly entry
#      point: it needs no jin, no tmux, and no popup.
#
# Conventions worth copying into your own plugin:
#   - Call back into jin via "${JIN_BIN:-jin}": the `jin` on PATH may be older
#     than the daemon that dispatched us.
#   - Fail open everywhere: a lost lock, a missing notify-send, a dead session
#     — log to stderr and exit 0. No notification is worth blocking a
#     session's status pipeline.
#   - Split event listeners from user-facing actions in the manifest
#     (`listener: true`) and dispatch on argv. One script can still handle
#     both roles cheaply — main() is a flat case over the verb.
#   - Carry user settings in your own config file. A plugin run inherits an
#     allowlisted environment (PATH/HOME/USER/SHELL/LANG/TERM/LC_*) and nothing
#     of the user's shell, so an env var is not a usable settings channel — read
#     ~/.config/<plugin>/config yourself and fail open on every parse error.

set -u

JIN="${JIN_BIN:-jin}"

# Plugin processes run with an allowlisted environment that strips
# XDG_STATE_HOME, so this always resolves to ~/.local/state for them. The
# popup inner process *does* inherit the user's real environment, which may
# disagree — that is why mode_action passes the resolved stock path explicitly
# and mode_list overrides STOCK with it.
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/jind-ai-notifier"
STOCK="$STATE_DIR/stock.tsv"
LOCK_WAIT=5

# Same story for the user's settings: XDG_CONFIG_HOME is stripped too, so a
# plugin run always resolves this to ~/.config/jind-ai-notifier/config. The file
# is optional — every key has a default (see load_config).
CONFIG_FILE="${XDG_CONFIG_HOME:-$HOME/.config}/jind-ai-notifier/config"

ESC=$'\033'

# ---------------------------------------------------------------------------
# locking
#
# Two tiers, one contract: serialize every stock mutation, and give up fail-open
# after LOCK_WAIT seconds rather than eat into the plugin timeout (one lost
# notification beats blocking a session's status pipeline).
#
# flock(1) is preferred, but it ships with util-linux and so is absent from a
# stock macOS. The fallback is a mkdir lock: mkdir(2) is atomic on every POSIX
# filesystem, which is the whole of what an exclusive lock needs. Skipping the
# lock entirely there would not be harmless — stock_upsert is a
# read-modify-write, so two sessions finishing at once would silently drop one
# of the two notifications.

lock_path() { printf '%s/stock.lock' "$(dirname "$STOCK")"; }

# Homebrew's util-linux is keg-only: its flock is never linked onto PATH, so a
# user who installed it would otherwise be told this machine has none. Both
# prefixes are probed — /opt/homebrew on Apple Silicon, /usr/local on Intel.
FLOCK_CANDIDATES=(
  /opt/homebrew/opt/util-linux/bin/flock
  /usr/local/opt/util-linux/bin/flock
)

# resolve_flock — set FLOCK_BIN to the flock(1) to use, or "" when there is
# none. Memoised the same way load_config is: with_lock runs on every event and
# up to N+1 times inside a single popup, while PATH does not move under a
# running process.
FLOCK_BIN=""
FLOCK_RESOLVED=0

resolve_flock() {
  local candidate
  [ "$FLOCK_RESOLVED" -eq 1 ] && return 0
  FLOCK_RESOLVED=1
  FLOCK_BIN=$(command -v flock 2>/dev/null) && return 0
  for candidate in "${FLOCK_CANDIDATES[@]}"; do
    if [ -x "$candidate" ]; then FLOCK_BIN="$candidate"; return 0; fi
  done
}

# with_lock <cmd...> — run <cmd...> under an exclusive lock on the stock.
with_lock() {
  mkdir -p "$(dirname "$STOCK")"
  resolve_flock
  if [ -n "$FLOCK_BIN" ]; then
    with_flock "$@"
  else
    with_mkdir_lock "$@"
  fi
}

with_flock() {
  local lock
  lock=$(lock_path)
  {
    if ! "$FLOCK_BIN" -w "$LOCK_WAIT" 9; then
      echo "notifier: could not lock $lock within ${LOCK_WAIT}s; skipping (fail-open)" >&2
      return 0
    fi
    "$@"
  } 9>>"$lock"
}

# The directory currently held, so the signal traps can release it without
# arguments. Locks are never nested, so one slot is enough.
LOCK_HELD_DIR=""

lock_release() {
  [ -n "$LOCK_HELD_DIR" ] || return 0
  rm -rf "$LOCK_HELD_DIR" 2>/dev/null || true
  LOCK_HELD_DIR=""
}

# lock_owner_gone <dir> — true when the directory is a corpse rather than a live
# critical section.
#
# The holder records its PID inside, so a dead owner would seem provable from
# the PID alone. It is not: an owner's PID dies the instant it exits, and by the
# time we look its successor may already hold the directory — tearing it down
# then would put two writers inside the lock at once. So the claim must also be
# unchanged across the check. Two empty reads mean an owner killed in the gap
# between its mkdir and the write; nobody will ever remove that one.
lock_owner_gone() {
  local dir="$1" first second
  first=$(cat "$dir/pid" 2>/dev/null) || first=""
  if [ -n "$first" ] && kill -0 "$first" 2>/dev/null; then return 1; fi
  sleep 0.05
  second=$(cat "$dir/pid" 2>/dev/null) || second=""
  [ "$first" = "$second" ]
}

with_mkdir_lock() {
  local dir waited=0 reclaimed=0 max rc
  dir="$(lock_path).d"
  max=$((LOCK_WAIT * 20)) # 20 polls per second — mkdir has no blocking mode

  while ! mkdir "$dir" 2>/dev/null; do
    if [ "$waited" -lt "$max" ]; then
      sleep 0.05
      waited=$((waited + 1))
      continue
    fi
    # Budget spent. Ordinary contention never gets here — a dozen writers hand
    # the lock around in well under a second — so this is either a holder that
    # is genuinely stuck or a directory whose owner never lived to remove it.
    # Reclaim that second case once, then queue up again like everyone else.
    if [ "$reclaimed" -eq 0 ] && lock_owner_gone "$dir"; then
      reclaimed=1
      waited=0
      rm -rf "$dir" 2>/dev/null || true
      continue
    fi
    echo "notifier: could not lock $dir within ${LOCK_WAIT}s; skipping (fail-open)" >&2
    return 0
  done

  LOCK_HELD_DIR="$dir"
  printf '%s\n' "$$" >"$dir/pid" 2>/dev/null || true
  # The dispatcher SIGTERMs a run at the manifest timeout; releasing on the way
  # out spares the next run the full LOCK_WAIT it would otherwise wait before
  # reclaiming. A SIGKILL cannot be caught — that is what lock_owner_gone is
  # for. Re-raise after cleaning up so the signal still kills us.
  trap 'lock_release; trap - TERM; kill -TERM $$' TERM
  trap 'lock_release; trap - INT; kill -INT $$' INT
  trap lock_release EXIT

  "$@"
  rc=$?

  trap - TERM INT EXIT
  lock_release
  return "$rc"
}

# ---------------------------------------------------------------------------
# stock file: one line per session, 5 TSV fields
#   session_id <TAB> kind <TAB> epoch_ts <TAB> name <TAB> summary
# All writers run under with_lock and replace the file atomically (tmp + mv).

stock_upsert() {
  local line="$1" id tmp
  id="${line%%$'\t'*}"
  tmp="$STOCK.tmp.$$"
  {
    if [ -f "$STOCK" ]; then awk -F'\t' -v id="$id" '$1 != id' "$STOCK"; fi
    printf '%s\n' "$line"
  } >"$tmp"
  mv -f "$tmp" "$STOCK"
}

stock_delete_by_id() {
  local id="$1" tmp
  [ -f "$STOCK" ] || return 0
  tmp="$STOCK.tmp.$$"
  awk -F'\t' -v id="$id" '$1 != id' "$STOCK" >"$tmp"
  mv -f "$tmp" "$STOCK"
}

# Delete only the exact line we previously wrote. If a newer notification for
# the same session replaced it in the meantime, this is a no-op — a click on a
# stale desktop notification must not consume the newer entry.
stock_delete_exact() {
  local line="$1" tmp
  [ -f "$STOCK" ] || return 0
  tmp="$STOCK.tmp.$$"
  grep -vxF -- "$line" "$STOCK" >"$tmp" || true
  mv -f "$tmp" "$STOCK"
}

stock_snapshot() {
  if [ -f "$STOCK" ]; then cp -f "$STOCK" "$1"; else : >"$1"; fi
}

# ---------------------------------------------------------------------------
# helpers

# trim <text> — strip leading and trailing whitespace (spaces and tabs alike).
trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# sanitize <text> — make an arbitrary string safe as a single TSV field:
# strip ANSI sequences, collapse tabs/newlines into single spaces, drop the
# remaining control characters, trim, and truncate to 120 characters
# (character-based, so multibyte text survives under a UTF-8 locale).
sanitize() {
  local s
  s=$(printf '%s' "$1" \
    | sed -e "s/${ESC}\[[0-9;]*[[:alpha:]]//g" \
    | tr -s '\t\n\r' '   ' \
    | tr -d '[:cntrl:]')
  s="${s#"${s%%[! ]*}"}"
  s="${s%"${s##*[! ]}"}"
  printf '%s' "${s:0:120}"
}

# session_name <id> — the session's Description via `jin session info` plain
# output (Key: Value lines). Falls back to the ID prefix; never fails.
session_name() {
  local id="$1" name
  name=$("$JIN" session info "$id" 2>/dev/null \
    | sed -n 's/^Description:[[:space:]]*//p' | head -n1) || name=""
  [ -n "$name" ] || name="${id:0:8}"
  sanitize "$name"
}

kind_label() {
  case "$1" in
    task-complete) printf 'done' ;;
    permission)    printf 'waiting for permission' ;;
    *)             printf '%s' "$1" ;;
  esac
}

# ---------------------------------------------------------------------------
# user config
#
# $CONFIG_FILE is an optional `key = value` file. Only whole-line `#` comments
# are recognised — a trailing one would become part of the value, which is what
# lets a path (or a command) contain a `#`:
#
#   # ~/.config/jind-ai-notifier/config
#   sound         = on                 <- on | off (default: on), the master switch
#   sound_file    = ~/sounds/ding.oga  <- default: the first SOUND_CANDIDATES hit
#   sound_command = ncat -w1 host 7777 <- escape hatch, replaces the built-in player
#
# Parsing is fail-open like everything else: an unknown key or a bad value is
# reported on stderr and skipped, never fatal. A typo must not take a session's
# status pipeline down with it.

CFG_SOUND=on
CFG_SOUND_FILE=""
CFG_SOUND_COMMAND=""
CFG_LOADED=0

load_config() {
  [ "$CFG_LOADED" -eq 1 ] && return 0
  CFG_LOADED=1
  [ -f "$CONFIG_FILE" ] || return 0

  local line key value
  # `|| [ -n "$line" ]`: honour a final line with no trailing newline.
  while IFS= read -r line || [ -n "$line" ]; do
    line=$(trim "$line")
    case "$line" in
      ''|'#'*) continue ;;
      *=*) ;;
      *) echo "notifier: ignoring malformed config line: $line" >&2; continue ;;
    esac
    key=$(trim "${line%%=*}")
    value=$(trim "${line#*=}")
    # Strip one layer of matching quotes so a value with trailing spaces can be
    # written explicitly.
    case "$value" in
      \"*\") value="${value#\"}"; value="${value%\"}" ;;
      \'*\') value="${value#\'}"; value="${value%\'}" ;;
    esac

    case "$key" in
      sound)
        case "$value" in
          on|true|yes|1)  CFG_SOUND=on ;;
          off|false|no|0) CFG_SOUND=off ;;
          *) echo "notifier: ignoring invalid sound=$value (expected on/off)" >&2 ;;
        esac
        ;;
      sound_file)
        # No shell expansion happens on a value we read ourselves; a leading
        # ~/ is common enough in a hand-written config to be worth honouring.
        # SC2088 warns about tildes that will not expand — expanding it by hand
        # is exactly the point here.
        # shellcheck disable=SC2088
        case "$value" in "~/"*) value="$HOME/${value#"~/"}" ;; esac
        CFG_SOUND_FILE="$value"
        ;;
      sound_command)
        # Kept verbatim — it is a shell snippet, not a path (see run_sound_command).
        CFG_SOUND_COMMAND="$value"
        ;;
      *) echo "notifier: ignoring unknown config key: $key" >&2 ;;
    esac
  done <"$CONFIG_FILE"
}

# ---------------------------------------------------------------------------
# notification sound (best-effort)

# Played when the user set no sound_file, first readable one wins. The
# freedesktop sound theme ships with every mainstream Linux desktop; the last
# entry keeps the default working on macOS.
SOUND_CANDIDATES=(
  /usr/share/sounds/freedesktop/stereo/complete.oga
  /usr/share/sounds/freedesktop/stereo/message.oga
  /usr/share/sounds/freedesktop/stereo/bell.oga
  /System/Library/Sounds/Glass.aiff
)

# resolve_player <file> — fill PLAYER_CMD with the argv that plays <file>, or
# return 1 when this machine has no player we know. afplay exists on macOS only,
# so it never shadows the Linux tier; there the PulseAudio / PipeWire clients
# lead because they take any container the user may point us at, and aplay comes
# last since it only speaks WAV.
PLAYER_CMD=()
resolve_player() {
  local file="$1"
  if command -v afplay >/dev/null 2>&1; then
    PLAYER_CMD=(afplay "$file")
  elif command -v paplay >/dev/null 2>&1; then
    PLAYER_CMD=(paplay "$file")
  elif command -v pw-play >/dev/null 2>&1; then
    PLAYER_CMD=(pw-play "$file")
  elif command -v ffplay >/dev/null 2>&1; then
    PLAYER_CMD=(ffplay -nodisp -autoexit -loglevel quiet "$file")
  elif command -v play >/dev/null 2>&1; then
    PLAYER_CMD=(play -q "$file")
  elif [ "${file##*.}" = "wav" ] && command -v aplay >/dev/null 2>&1; then
    PLAYER_CMD=(aplay -q "$file")
  else
    return 1
  fi
}

# resolve_sound_file — echo the sound to play: the configured sound_file, else
# the first readable default candidate, else nothing. Silent by design; the
# caller knows which of the two "nothing to play" cases it is looking at.
resolve_sound_file() {
  local candidate
  if [ -n "$CFG_SOUND_FILE" ]; then
    [ -r "$CFG_SOUND_FILE" ] && printf '%s' "$CFG_SOUND_FILE"
    return 0
  fi
  for candidate in "${SOUND_CANDIDATES[@]}"; do
    if [ -r "$candidate" ]; then printf '%s' "$candidate"; return 0; fi
  done
}

# sound_command_exec <kind> <name> <summary> <file> — hand the notification to
# the user's own command instead of playing a file locally. Machines differ too
# much to enumerate: the host that can make a sound may be at the other end of
# an ssh connection, reachable only through whatever that user already has
# (ncat, ssh, a webhook, a tmux bell). So we run their snippet through `bash -c`
# and put everything it might need in the environment, on top of the JIN_* vars
# the plugin run already carries (JIN_SESSION_ID, JIN_TMUX_PANE_ID, JIN_BIN...).
#
# Synchronous and unredirected — the two callers differ on exactly that, so
# neither is baked in here (see run_sound_command and mode_sound_test).
sound_command_exec() {
  NOTIFIER_KIND="$1" \
  NOTIFIER_NAME="$2" \
  NOTIFIER_SUMMARY="$3" \
  NOTIFIER_SOUND_FILE="$4" \
    bash -c "$CFG_SOUND_COMMAND"
}

# run_sound_command <kind> <name> <summary> <file> — dispatch-time wrapper.
# Detached like the built-in player, and for the same reason. It lives in our
# process group, so a snippet that hangs is torn down with the run at the
# manifest timeout rather than lingering forever.
run_sound_command() {
  ( sound_command_exec "$@" >/dev/null & )
}

# ensure_runtime_dir — PulseAudio / PipeWire clients find their socket through
# XDG_RUNTIME_DIR, which the plugin environment's allowlist strips. Rebuild the
# conventional path when it exists, or the player connects to nothing and we
# are silently mute.
ensure_runtime_dir() {
  local runtime="/run/user/${UID:-$(id -u)}"
  if [ -z "${XDG_RUNTIME_DIR:-}" ] && [ -d "$runtime" ]; then
    export XDG_RUNTIME_DIR="$runtime"
  fi
}

# play_sound <kind> <name> <summary>
play_sound() {
  local kind="$1" name="$2" summary="$3"
  load_config
  [ "$CFG_SOUND" = "on" ] || return 0

  local file
  file=$(resolve_sound_file)

  # The escape hatch wins over the built-in tiers: a user who wrote one knows
  # better than our player detection what this machine can do. It runs even
  # when no file was resolved — a command like an ssh callback may not need one.
  if [ -n "$CFG_SOUND_COMMAND" ]; then
    run_sound_command "$kind" "$name" "$summary" "$file"
    return 0
  fi

  if [ -z "$file" ]; then
    if [ -n "$CFG_SOUND_FILE" ]; then
      echo "notifier: sound_file is not readable: $CFG_SOUND_FILE; playing nothing" >&2
    else
      echo "notifier: no system sound found; set sound_file or sound_command in $CONFIG_FILE" >&2
    fi
    return 0
  fi

  if ! resolve_player "$file"; then
    echo "notifier: no audio player found (afplay/paplay/pw-play/ffplay/play/aplay); playing nothing" >&2
    return 0
  fi

  ensure_runtime_dir

  # Detached and never waited on: a hung audio server must not delay the
  # desktop notification behind it. The player is in our process group, so the
  # dispatcher's teardown still reaps it.
  ( "${PLAYER_CMD[@]}" >/dev/null 2>&1 & )
}

# ---------------------------------------------------------------------------
# sound self-test
#
# "Is my sound config actually doing anything?" cannot be answered from the
# outside. Every failure in play_sound is a silent, fail-open no-op by design,
# the player is detached so its exit status is discarded, and the one line that
# does get logged lands in the plugin log rather than in front of the user. So
# a typo'd sound_file, a muted mixer and a working setup on a quiet machine are
# indistinguishable — you only ever hear nothing.
#
# This verb inverts every one of those choices: it prints what the config
# resolved to, runs the player (or the command) in the foreground, and reports
# the exit status. Nothing else calls it, so being loud and slow here costs the
# dispatch path nothing.

sound_test_row() { printf '  %-14s %s\n' "$1" "$2"; }

# report_exec <subject> <ok-hint> <cmd...> — run <cmd...> in the foreground and
# say what came of it. The exit status is the answer the user came for, so it
# decides ours: non-zero means the sound path is provably broken.
report_exec() {
  local subject="$1" hint="$2" rc=0
  shift 2
  # `|| rc=$?`, not an if/else: past `fi` the status on hand is the compound's
  # own, not the condition's, and the real code is the whole point here.
  "$@" || rc=$?
  if [ "$rc" -eq 0 ]; then
    # Hint on its own line: the two subjects differ in width, so wrapping it
    # against the verdict would break at a different column for each.
    printf '\n%s exited 0.\n%s\n' "$subject" "$hint"
    return 0
  fi
  printf '\n%s exited %d. That is why you hear nothing.\n' "$subject" "$rc"
  return 1
}

# mode_sound_test — the report. Returns non-zero when the sound path is
# provably broken, so it is usable from a script and not only by eye.
mode_sound_test() {
  load_config

  printf 'notifier: sound self-test\n\n'
  if [ -f "$CONFIG_FILE" ]; then
    sound_test_row 'config' "$CONFIG_FILE"
  else
    sound_test_row 'config' "$CONFIG_FILE (absent — everything is at its default)"
  fi
  sound_test_row 'sound' "$CFG_SOUND"

  if [ "$CFG_SOUND" != "on" ]; then
    printf '\nsound is off, so nothing would ever play.\nSet "sound = on" in the config above to enable it.\n'
    return 1
  fi

  local file
  file=$(resolve_sound_file)

  # Mirrors play_sound's precedence exactly — a self-test that took a different
  # path through the config would be worse than no self-test at all. That
  # includes what is *not* done on each branch: play_sound reaches
  # ensure_runtime_dir only on the built-in player tier, so a sound_command
  # must see XDG_RUNTIME_DIR exactly as unset here as it would in a dispatch.
  if [ -n "$CFG_SOUND_COMMAND" ]; then
    sound_test_row 'sound_command' "$CFG_SOUND_COMMAND"
    sound_test_row 'sound_file' "${file:-(none — your command may not need one)}"
    printf '\nrunning sound_command in the foreground (a real dispatch detaches it\nand discards its output)...\n'
    report_exec 'sound_command' \
      'If you heard nothing, the fault is inside the command — run it by hand
with the same NOTIFIER_* variables.' \
      sound_command_exec task-complete 'sound self-test' \
        'This is where the last assistant message would go.' "$file"
    return
  fi

  if [ -z "$file" ]; then
    if [ -n "$CFG_SOUND_FILE" ]; then
      sound_test_row 'sound_file' "$CFG_SOUND_FILE (NOT readable)"
      printf '\nsound_file cannot be read. Fix the path, or drop the key to fall back\nto the system sound.\n'
    else
      sound_test_row 'sound_file' '(no system sound on this machine)'
      printf '\nNothing to play. Set sound_file or sound_command in\n%s.\n' "$CONFIG_FILE"
    fi
    return 1
  fi

  if [ -n "$CFG_SOUND_FILE" ]; then
    sound_test_row 'sound_file' "$file (from config)"
  else
    sound_test_row 'sound_file' "$file (system default)"
  fi

  if ! resolve_player "$file"; then
    sound_test_row 'player' '(none found)'
    printf '\nNo audio player on PATH (afplay/paplay/pw-play/ffplay/play/aplay).\nInstall one, or route the sound elsewhere with sound_command.\n'
    return 1
  fi
  sound_test_row 'player' "${PLAYER_CMD[*]}"

  ensure_runtime_dir
  printf '\nplaying in the foreground (a real dispatch detaches it)...\n'
  report_exec 'The player' \
    'If you heard nothing, the config is fine and the fault is downstream —
mixer, output device, or volume.' \
    "${PLAYER_CMD[@]}"
}

# mode_sound_test_inner — what the popup runs. tmux closes a popup the instant
# its command exits, so hold it open for a human; piping the verb into a script
# must not block, hence the tty test.
mode_sound_test_inner() {
  local rc=0
  mode_sound_test || rc=$?
  if [ -t 0 ]; then wait_key; fi
  return "$rc"
}

# ---------------------------------------------------------------------------
# desktop notification (best-effort, three tiers)

desktop_notify() {
  local id="$1" kind="$2" name="$3" summary="$4" line="$5"
  local title action
  title="$name — $(kind_label "$kind")"

  if command -v notify-send >/dev/null 2>&1; then
    # With an action-capable daemon (dunst/mako/GNOME...) this blocks until
    # the notification is clicked or dismissed and prints the chosen action.
    if action=$(notify-send -A default=Open -- "$title" "$summary" 2>/dev/null); then
      if [ -n "$action" ]; then
        "$JIN" session focus "$id" >/dev/null 2>&1 || true
        with_lock stock_delete_exact "$line"
      fi
    else
      # Older notify-send without -A: plain notification, no click-to-focus.
      notify-send -- "$title" "$summary" >/dev/null 2>&1 || true
    fi
  elif [ "$(uname -s)" = "Darwin" ] && command -v terminal-notifier >/dev/null 2>&1; then
    # macOS: notify-send has no native equivalent; terminal-notifier gives us
    # click-to-focus. The -execute click runs in a separate process later, so
    # no entry is consumed here — the thinking transition takes care of it.
    terminal-notifier -title "$title" -message "${summary:-$(kind_label "$kind")}" \
      -execute "$(printf '%q ' "$JIN" session focus "$id")" >/dev/null 2>&1 || true
  else
    echo "notifier: no desktop notification command found; skipped" >&2
  fi
}

# ---------------------------------------------------------------------------
# mode 1: event listener

mode_listener() {
  local id="${JIN_SESSION_ID:-}"
  [ -n "$id" ] || return 0

  if [ "${JIN_STATUS:-}" = "thinking" ]; then
    # Someone typed into this session — it is attended. Drop its entry so the
    # list always means "sessions still waiting for a human".
    with_lock stock_delete_by_id "$id"
    return 0
  fi

  local kind="${JIN_NOTIFY_KIND:-}"
  case "$kind" in
    task-complete|permission) ;;
    *) return 0 ;;
  esac

  local summary=""
  if [ "$kind" = "task-complete" ]; then
    # Capture the last assistant message now: an unattended session's
    # transcript will not change afterwards. Not-yet-started sessions and
    # non-Claude agents fail here — fall back to a name-only row.
    summary=$("$JIN" session output "$id" 2>/dev/null) || summary=""
    summary=$(sanitize "$summary")
  fi

  local name ts line
  name=$(session_name "$id")
  ts=$(date +%s)
  line="$id"$'\t'"$kind"$'\t'"$ts"$'\t'"$name"$'\t'"$summary"

  # Stock first, notify second: if we are SIGTERM'd while waiting on the
  # notification click, the list is already correct. The sound sits between the
  # two: it is independent of the notification daemon (it still plays where
  # notify-send is missing) and must not wait on the blocking click.
  with_lock stock_upsert "$line"
  play_sound "$kind" "$name" "$summary"
  desktop_notify "$id" "$kind" "$name" "$summary" "$line"
}

# ---------------------------------------------------------------------------
# mode 2: actions — re-exec ourselves inside a popup over the caller's own pane

# popup_self <title> <argv...> — the shared half of every user-facing action.
# Pre-quotes the whole inner command into ONE token: `jin pane popup -- ...`
# joins trailing args with spaces, which would mangle paths with whitespace.
# The env-assignment prefix carries the JIN_* the inner process needs — tmux
# spawns it fresh, so it inherits none of ours. JIN_TMUX_PANE_ID travels too:
# the documented tmux-bell sound_command needs it, and a self-test that could
# not exercise the recipe it ships with would be a poor self-test.
popup_self() {
  local title="$1" dir self inner
  shift
  dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  self="$dir/$(basename "${BASH_SOURCE[0]}")"
  inner=$(printf '%q ' env "JIN_BIN=$JIN" "JIN_SOCKET=${JIN_SOCKET:-}" \
    "JIN_TMUX_PANE_ID=${JIN_TMUX_PANE_ID:-}" "$self" "$@")
  exec "$JIN" pane popup --here --title "$title" -- "$inner"
}

mode_action() { popup_self " notifier " --list "$STOCK"; }

mode_sound_test_action() { popup_self " sound test " --sound-test; }

# ---------------------------------------------------------------------------
# mode 3: inner list UI (runs inside the tmux popup)

render_row() {
  local kind="$1" name="$2" summary="$3" line mark
  if [ "$kind" = "task-complete" ]; then
    mark="${ESC}[32m✓ done${ESC}[0m"
  else
    mark="${ESC}[33m⏸ wait${ESC}[0m"
  fi
  line="$mark  $name"
  [ -n "$summary" ] && line="$line  ${ESC}[2m$summary${ESC}[0m"
  printf '%s' "$line"
}

wait_key() {
  printf 'press any key to close'
  read -n1 -s -r || true
  printf '\n'
}

mode_list() {
  if [ -n "${1:-}" ]; then STOCK="$1"; fi

  # Snapshot under the lock, then talk to the daemon outside it: session info
  # round-trips must not extend the critical section. Entries arriving after
  # the snapshot are simply not shown this time — never deleted by mistake.
  local snap
  snap=$(mktemp "${TMPDIR:-/tmp}/notifier-list.XXXXXX")
  with_lock stock_snapshot "$snap"

  local rows=() dead=()
  local id kind ts name summary info fresh
  while IFS=$'\t' read -r id kind ts name summary; do
    [ -n "$id" ] || continue
    # </dev/null: a command inside a read loop must not eat the loop's stdin.
    if info=$("$JIN" session info "$id" </dev/null 2>/dev/null); then
      # Alive: refresh the display name from the same call (free freshness).
      fresh=$(printf '%s\n' "$info" \
        | sed -n 's/^Description:[[:space:]]*//p' | head -n1)
      [ -n "$fresh" ] && name=$(sanitize "$fresh")
      rows+=("$id"$'\t'"$kind"$'\t'"$ts"$'\t'"$name"$'\t'"$summary")
    else
      # Killed/deleted sessions vanish from the list automatically. Remember
      # the exact snapshot line: if a fresh notification replaced it while we
      # were querying (or the info failure was transient), deleting by exact
      # line is a no-op and the newer entry survives.
      dead+=("$id"$'\t'"$kind"$'\t'"$ts"$'\t'"$name"$'\t'"$summary")
    fi
  done <"$snap"
  rm -f "$snap"

  if [ "${#dead[@]}" -gt 0 ]; then
    local d
    for d in "${dead[@]}"; do with_lock stock_delete_exact "$d"; done
  fi

  if [ "${#rows[@]}" -eq 0 ]; then
    printf 'No pending notifications.\n'
    wait_key
    return 0
  fi

  # Newest first.
  local sorted
  sorted=$(printf '%s\n' "${rows[@]}" | sort -t$'\t' -k3,3nr)

  local ids=() displays=()
  while IFS=$'\t' read -r id kind ts name summary; do
    ids+=("$id")
    displays+=("$(render_row "$kind" "$name" "$summary")")
  done <<<"$sorted"

  local idx=-1 i
  if command -v fzf >/dev/null 2>&1; then
    local menu="" choice
    for i in "${!ids[@]}"; do menu+="$i"$'\t'"${displays[$i]}"$'\n'; done
    choice=$(printf '%s' "$menu" | fzf --ansi --delimiter=$'\t' --with-nth=2 \
      --no-multi --prompt='notifier> ' \
      --header='enter: focus session / esc: close') || return 0
    idx="${choice%%$'\t'*}"
  else
    # No fzf: plain numbered menu.
    local n
    for i in "${!ids[@]}"; do
      printf ' %2d) %s\n' "$((i + 1))" "${displays[$i]}"
    done
    printf 'select # (q to close): '
    read -r n || return 0
    case "$n" in ''|q|Q) return 0 ;; esac
    case "$n" in
      *[!0-9]*) echo "invalid selection: $n" >&2; wait_key; return 0 ;;
    esac
    n=$((10#$n)) # base-10 always: a leading zero ("08") must not mean octal
    if [ "$n" -lt 1 ] || [ "$n" -gt "${#ids[@]}" ]; then
      echo "out of range: $n" >&2
      wait_key
      return 0
    fi
    idx=$((n - 1))
  fi

  local sel="${ids[$idx]}"
  if "$JIN" session focus "$sel"; then
    # Switching is what consumes an entry (merely viewing the list is not).
    with_lock stock_delete_by_id "$sel"
  else
    # Could not switch (TUI not running, ...): still unattended — keep it.
    echo "notifier: focus failed (is the TUI running? try: jin ui) — entry kept" >&2
    wait_key
  fi
}

# ---------------------------------------------------------------------------

main() {
  # Inner verbs (`--`-prefixed): what popup_self re-execs. Never in the
  # manifest — but `--sound-test` is also the way to run the self-test straight
  # from a shell, where it needs no jin, no tmux and no popup at all.
  case "${1:-}" in
    --list)       shift; mode_list "$@"; return ;;
    --sound-test) mode_sound_test_inner; return ;;
  esac
  # Manifest v2 actions[] pass one of the action verbs as argv[1]. The manifest
  # pins `jin: ">=0.8.0"`, so every real dispatch path lands here with a verb.
  case "${1:-}" in
    list)       mode_action ;;
    sound-test) mode_sound_test_action ;;
    listen)     mode_listener ;;
    *)          return 0 ;; # unknown verbs: ignore (compat contract)
  esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
