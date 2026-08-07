#!/usr/bin/env bats
#
# Tests for notifier.sh. Two techniques are used:
#
#   * Listen / list-popup / --list flows run the script as a fresh subprocess
#     (run_notifier) with JIN_BIN pointed at test/stubs/jin and XDG_STATE_HOME
#     inside BATS_TEST_TMPDIR — the same contract real plugin processes get.
#     Each invocation passes the manifest action verb (`listen` for event
#     dispatch, `--list` for the inner popup UI) as the first argument, exactly
#     as jin 0.8+ hands off through `actions[].entrypoint`.
#   * Pure helpers (stock_delete_exact, resolve_player) are exercised by
#     sourcing the script in an isolated `bash -c` so `set -u` never leaks into
#     the bats shell. Player selection is tested this way on purpose: a real
#     paplay in /usr/bin would otherwise decide the outcome of the "no player"
#     cases, making them pass or fail per machine.
#
# PATH is narrowed to the stub dir plus system bins so fzf and notify-send are
# absent (forcing the numbered-menu path and the no-notifier fallback), while a
# UTF-8 locale keeps sanitize's character-based truncation honest.
#
# Sound is on by default, and $HOME is the test tmpdir — so setup() writes a
# `sound = off` config for every test. The suite must never reach the machine's
# audio device; the sound tests opt back in and point PATH at stub players.

bats_require_minimum_version 1.5.0

# bin_farm <dir> <omit>... — mirror the system bins into <dir> with the named
# commands left out.
#
# `command -v` cannot be fooled by a stub, so a fallback that only engages when
# a command is missing can only be tested against a PATH where it really is.
# Emptying PATH instead would take the shebang's interpreter with it, so mirror
# everything and subtract. Built once per file: a symlink per entry of /usr/bin.
bin_farm() {
  local dir="$1" omit d f
  shift
  omit=" $* "
  mkdir -p "$dir"
  for d in /usr/bin /bin; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      # `! -e`: on a merged-usr Linux /bin *is* /usr/bin, so the second pass
      # would re-fork ln for all ~850 entries to no effect. Skipping what is
      # already linked also gives the earlier directory precedence, matching
      # the PATH order these farms stand in for.
      if [ -x "$f" ] && [ ! -e "$dir/${f##*/}" ] && [[ "$omit" != *" ${f##*/} "* ]]; then
        ln -sf "$f" "$dir/${f##*/}" 2>/dev/null || true
      fi
    done
  done
}

# dead_pid — echo a PID that is provably not running: spawn a trivial child and
# reap it before handing its number over.
dead_pid() {
  local p
  ( : ) &
  p=$!
  wait "$p" 2>/dev/null || true
  printf '%s' "$p"
}

setup_file() {
  NO_FLOCK_BIN="$BATS_FILE_TMPDIR/no-flock-bin"
  NO_PLAYER_BIN="$BATS_FILE_TMPDIR/no-player-bin"
  bin_farm "$NO_FLOCK_BIN" flock
  bin_farm "$NO_PLAYER_BIN" afplay paplay pw-play ffplay play aplay
  export NO_FLOCK_BIN NO_PLAYER_BIN
}

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/../notifier.sh"
  STUB_DIR="$BATS_TEST_DIRNAME/stubs"
  STUB="$STUB_DIR/jin"
  STATE_HOME="$BATS_TEST_TMPDIR/state"
  STOCK="$STATE_HOME/jind-ai-notifier/stock.tsv"
  STUB_LOG="$BATS_TEST_TMPDIR/stub.log"
  SAFE_PATH="$STUB_DIR:/usr/bin:/bin"
  # Same PATH minus flock(1) — see setup_file. Drives the mkdir lock tier.
  NO_FLOCK_PATH="$STUB_DIR:$NO_FLOCK_BIN"
  LOCK_DIR="$STATE_HOME/jind-ai-notifier/stock.lock.d"
  # $HOME is $BATS_TEST_TMPDIR for the script under test, so this is the config
  # it reads. See the header note on why the suite starts muted.
  CONFIG="$BATS_TEST_TMPDIR/.config/jind-ai-notifier/config"
  PLAYER_DIR="$BATS_TEST_TMPDIR/players"
  SOUND_LOG="$BATS_TEST_TMPDIR/sound.log"
  CMD_LOG="$BATS_TEST_TMPDIR/cmd.log"
  write_config 'sound = off'
}

# run_notifier [VAR=value ...] <script> [args...]
# Runs the target in a clean environment; extra assignments precede the script.
run_notifier() {
  run --separate-stderr env -i \
    PATH="$SAFE_PATH" \
    HOME="$BATS_TEST_TMPDIR" \
    TMPDIR="$BATS_TEST_TMPDIR" \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    JIN_BIN="$STUB" \
    XDG_STATE_HOME="$STATE_HOME" \
    STUB_LOG="$STUB_LOG" \
    SOUND_LOG="$SOUND_LOG" \
    CMD_LOG="$CMD_LOG" \
    "$@"
}

write_config() {
  mkdir -p "$(dirname "$CONFIG")"
  printf '%s\n' "$@" >"$CONFIG"
}

# stub_players [name...] — install fake audio players (all known ones by
# default) that log their argv to $SOUND_LOG instead of opening the audio
# device. Prepend $PLAYER_DIR to PATH so whichever tier resolve_player picks is
# a stub.
stub_players() {
  local names=("$@") p
  [ "${#names[@]}" -gt 0 ] || names=(afplay paplay pw-play ffplay play aplay)
  mkdir -p "$PLAYER_DIR"
  for p in "${names[@]}"; do
    cat >"$PLAYER_DIR/$p" <<'EOF'
#!/usr/bin/env bash
printf '%s %s\n' "${0##*/}" "$*" >>"$SOUND_LOG"
EOF
    chmod +x "$PLAYER_DIR/$p"
  done
}

# Players and custom commands are launched detached, so their logs land shortly
# after the script exits — poll the way V-015 polls for its lock holder.
wait_for_file() {
  local _
  for _ in $(seq 1 100); do
    [ -s "$1" ] && return 0
    sleep 0.05
  done
  return 1
}

# Absence needs a settle window for the same reason: a detached process would
# have written by now.
assert_no_file() {
  sleep 0.5
  [ ! -f "$1" ]
}

seed_stock() {
  mkdir -p "$(dirname "$STOCK")"
  printf '%s\n' "$@" >"$STOCK"
}

field() { awk -F'\t' -v n="$1" 'NR==1{print $n}' "$STOCK"; }

# --- 正常系 --------------------------------------------------------------

@test "V-001: task-complete stocks one 5-field row (id/kind/epoch/name/summary)" {
  run_notifier \
    JIN_SESSION_ID=sess-1 \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="the last reply" \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  [ "$(awk -F'\t' 'NR==1{print NF}' "$STOCK")" -eq 5 ]
  [ "$(field 1)" = "sess-1" ]
  [ "$(field 2)" = "task-complete" ]
  [[ "$(field 3)" =~ ^[0-9]+$ ]]
  [ -n "$(field 4)" ]
  [ "$(field 5)" = "the last reply" ]
}

@test "V-002: permission stocks a row with an empty summary" {
  run_notifier \
    JIN_SESSION_ID=sess-2 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [ "$(awk -F'\t' 'NR==1{print NF}' "$STOCK")" -eq 5 ]
  [ "$(field 2)" = "permission" ]
  [ -z "$(field 5)" ]
}

@test "V-003: thinking transition consumes only the matching session" {
  run_notifier JIN_SESSION_ID=sess-A \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="A done" "$SCRIPT" listen
  run_notifier JIN_SESSION_ID=sess-B \
    JIN_NOTIFY_KIND=permission "$SCRIPT" listen
  [ "$(wc -l <"$STOCK")" -eq 2 ]

  run_notifier JIN_SESSION_ID=sess-A \
    JIN_STATUS=thinking "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  ! grep -q $'^sess-A\t' "$STOCK"
  grep -q $'^sess-B\t' "$STOCK"
}

@test "V-004: repeated events on one session keep only the latest row" {
  run_notifier JIN_SESSION_ID=sess-4 \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="first" "$SCRIPT" listen
  run_notifier JIN_SESSION_ID=sess-4 \
    JIN_NOTIFY_KIND=permission "$SCRIPT" listen
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  [ "$(field 2)" = "permission" ]
}

@test "V-005: --list renders newest first and marks done vs permission" {
  seed_stock \
    $'sess-old\ttask-complete\t100\tOld\tGAMMA-OLD' \
    $'sess-mid\tpermission\t200\tMid\t' \
    $'sess-new\ttask-complete\t300\tNew\tALPHA-NEW'
  run_notifier "$SCRIPT" --list "$STOCK" <<<""
  [ "$status" -eq 0 ]
  new_ln=$(printf '%s\n' "$output" | grep -n 'ALPHA-NEW' | head -n1 | cut -d: -f1)
  old_ln=$(printf '%s\n' "$output" | grep -n 'GAMMA-OLD' | head -n1 | cut -d: -f1)
  [ -n "$new_ln" ]
  [ -n "$old_ln" ]
  [ "$new_ln" -lt "$old_ln" ]
  printf '%s\n' "$output" | grep -q 'done'
  printf '%s\n' "$output" | grep -q 'wait'
}

@test "V-019: a configured sound_file is played through a detected player" {
  touch "$BATS_TEST_TMPDIR/ding.oga"
  write_config 'sound = on' "sound_file = $BATS_TEST_TMPDIR/ding.oga"
  stub_players
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" \
    JIN_SESSION_ID=sess-19 \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="done" \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  wait_for_file "$SOUND_LOG"
  grep -qF "$BATS_TEST_TMPDIR/ding.oga" "$SOUND_LOG"
  [ "$(wc -l <"$STOCK")" -eq 1 ]
}

@test "V-020: with no config file the default system sound is used when present" {
  rm -f "$CONFIG"
  stub_players
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" \
    JIN_SESSION_ID=sess-20 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  # Machines without the freedesktop sound theme take the fail-open path
  # instead; both outcomes are correct, so assert whichever applies here.
  if [ -r /usr/share/sounds/freedesktop/stereo/complete.oga ]; then
    wait_for_file "$SOUND_LOG"
    grep -q 'complete.oga' "$SOUND_LOG"
  else
    [[ "$stderr" == *"no system sound found"* ]]
  fi
}

@test "V-027: sound_command runs with the notification in its environment" {
  write_config 'sound = on' \
    'sound_command = printf "%s|%s|%s\n" "$NOTIFIER_KIND" "$NOTIFIER_NAME" "$NOTIFIER_SUMMARY" >>"$CMD_LOG"'
  run_notifier \
    JIN_SESSION_ID=sess-27 STUB_DESC="My session" \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="all done" \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  wait_for_file "$CMD_LOG"
  grep -qF 'task-complete|My session|all done' "$CMD_LOG"
  [ "$(wc -l <"$STOCK")" -eq 1 ]
}

@test "V-031: with no flock the stock still updates and the UI stays quiet" {
  run_notifier PATH="$NO_FLOCK_PATH" \
    JIN_SESSION_ID=sess-31 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  grep -q $'^sess-31\t' "$STOCK"
  # The popup renders stderr as UI text, so the fallback must say nothing at
  # all about locking — that chatter was the whole bug on stock macOS.
  [[ "$stderr" != *lock* ]]
  [ ! -d "$LOCK_DIR" ]

  run_notifier PATH="$NO_FLOCK_PATH" "$SCRIPT" --list "$STOCK" <<<"q"
  [ "$status" -eq 0 ]
  [[ "$stderr" != *lock* ]]
}

@test "V-032: with no flock concurrent writers do not lose a row" {
  mkdir -p "$(dirname "$STOCK")"
  gate="$BATS_TEST_TMPDIR/gate"
  local i
  for i in $(seq 1 12); do
    env -i PATH="$NO_FLOCK_PATH" HOME="$BATS_TEST_TMPDIR" \
      LANG=C.UTF-8 LC_ALL=C.UTF-8 \
      "$BASH" -c '
        source "$1"
        STOCK="$2"
        # Spin on a gate so the writers enter together. Process startup alone
        # staggers them enough to hide an unserialized read-modify-write —
        # which would make this test pass against the very bug it exists for.
        while [ ! -f "$4" ]; do :; done
        with_lock stock_upsert "$3"
      ' _ "$SCRIPT" "$STOCK" "$(printf 'id-%02d\tpermission\t100\tN\t' "$i")" "$gate" &
  done
  sleep 0.3
  : >"$gate"
  wait

  # stock_upsert reads the file, filters it, and moves a rebuilt copy over it.
  # Unserialized, the last mv wins and every row written in between is gone.
  [ "$(wc -l <"$STOCK")" -eq 12 ]
  [ "$(sort -u "$STOCK" | wc -l)" -eq 12 ]
  [ ! -d "$LOCK_DIR" ]
}

@test "V-038: the self-test names the file and player, and plays in-process" {
  : >"$BATS_TEST_TMPDIR/ding.oga"
  write_config 'sound = on' "sound_file = $BATS_TEST_TMPDIR/ding.oga"
  stub_players paplay
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" "$SCRIPT" sound-test </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"sound          on"* ]]
  [[ "$output" == *"$BATS_TEST_TMPDIR/ding.oga (from config)"* ]]
  [[ "$output" == *"paplay $BATS_TEST_TMPDIR/ding.oga"* ]]
  # No wait_for_file: a detached player is exactly what this verb must not do,
  # so the log has to be there the moment the script has exited.
  [ -s "$SOUND_LOG" ]
}

@test "V-039: the self-test runs sound_command with the notification in its env" {
  write_config 'sound = on' \
    'sound_command = printf "%s|%s\n" "$NOTIFIER_KIND" "$NOTIFIER_NAME"'
  run_notifier "$SCRIPT" sound-test </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"task-complete|sound self-test"* ]]
  [[ "$output" == *"exited 0"* ]]
}

@test "V-040: sound-test reports in-process and never opens a popup" {
  : >"$BATS_TEST_TMPDIR/ding.oga"
  write_config 'sound = on' "sound_file = $BATS_TEST_TMPDIR/ding.oga"
  stub_players paplay
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" "$SCRIPT" sound-test </dev/null
  [ "$status" -eq 0 ]
  [[ "$output" == *"notifier: sound self-test"* ]]
  # The report belongs to the terminal that asked for it. A popup would close
  # over it, and the verb is deliberately absent from the manifest, so nothing
  # should reach jin at all.
  assert_no_file "$STUB_LOG"
}

@test "V-045: the list action opens a popup whose inner command is one token" {
  seed_stock $'sess-45\tpermission\t100\tTarget\t'
  run_notifier "$SCRIPT" list </dev/null
  [ "$status" -eq 0 ]
  # `jin pane popup -- ...` re-joins trailing arguments with spaces, so the
  # whole inner command has to arrive pre-quoted as a single argv entry.
  grep -q "pane popup --here --title  notifier  -- env JIN_BIN=" "$STUB_LOG"
  grep -qF -- "--list $STOCK" "$STUB_LOG"
}

# --- 準正常系 ------------------------------------------------------------

@test "V-028: sound_command replaces the built-in player and receives the file" {
  touch "$BATS_TEST_TMPDIR/ding.oga"
  write_config 'sound = on' "sound_file = $BATS_TEST_TMPDIR/ding.oga" \
    'sound_command = printf "%s\n" "$NOTIFIER_SOUND_FILE" >>"$CMD_LOG"'
  stub_players
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" \
    JIN_SESSION_ID=sess-28 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  wait_for_file "$CMD_LOG"
  grep -qF "$BATS_TEST_TMPDIR/ding.oga" "$CMD_LOG"
  assert_no_file "$SOUND_LOG"
}

@test "V-029: sound = off silences the custom command too" {
  write_config 'sound = off' \
    'sound_command = printf "ran\n" >>"$CMD_LOG"'
  run_notifier \
    JIN_SESSION_ID=sess-29 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  assert_no_file "$CMD_LOG"
  [ "$(wc -l <"$STOCK")" -eq 1 ]
}

@test "V-009: number input focuses and consumes the chosen entry" {
  seed_stock \
    $'s-keep\tpermission\t100\tKeep\t' \
    $'s-pick\ttask-complete\t200\tPick\tPICKME'
  run_notifier "$SCRIPT" --list "$STOCK" <<<"1"
  [ "$status" -eq 0 ]
  grep -q 'session focus s-pick' "$STUB_LOG"
  ! grep -q $'^s-pick\t' "$STOCK"
  grep -q $'^s-keep\t' "$STOCK"
}

@test "V-009: a zero-padded number (08) selects in base 10, not octal" {
  local i lines=()
  for i in $(seq 1 9); do
    lines+=("$(printf 's-%d\tpermission\t%d\tName%d\t' "$i" "$((i * 100))" "$i")")
  done
  seed_stock "${lines[@]}"
  # Newest first: row 8 is ts=200 → s-2.
  run_notifier "$SCRIPT" --list "$STOCK" <<<"08"
  [ "$status" -eq 0 ]
  grep -q 'session focus s-2' "$STUB_LOG"
  ! grep -q $'^s-2\t' "$STOCK"
}

@test "V-009: q closes the list without consuming anything" {
  seed_stock \
    $'s-keep\tpermission\t100\tKeep\t' \
    $'s-pick\ttask-complete\t200\tPick\tPICKME'
  run_notifier "$SCRIPT" --list "$STOCK" <<<"q"
  [ "$status" -eq 0 ]
  ! grep -q 'session focus' "$STUB_LOG"
  [ "$(wc -l <"$STOCK")" -eq 2 ]
}

@test "V-010: session output failure falls back to an empty summary, exit 0" {
  run_notifier JIN_SESSION_ID=sess-10 \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT_FAIL=1 "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  [ "$(field 2)" = "task-complete" ]
  [ -z "$(field 5)" ]
}

@test "V-011 (CLI): focus failure keeps the entry and reports an error" {
  seed_stock $'s-fail\ttask-complete\t100\tFail\tKEEPME'
  run_notifier STUB_FOCUS_FAIL=1 "$SCRIPT" --list "$STOCK" <<<"1"
  [ "$status" -eq 0 ]
  grep -q 'session focus s-fail' "$STUB_LOG"
  grep -q $'^s-fail\t' "$STOCK"
  [[ "$stderr" == *"focus failed"* ]]
}

@test "V-012: a missing notification command still stocks and exits 0" {
  run_notifier JIN_SESSION_ID=sess-12 \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="hi" "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  [[ "$stderr" == *"no desktop notification"* ]]
}

@test "V-021: sound = off plays nothing and still stocks the row" {
  touch "$BATS_TEST_TMPDIR/ding.oga"
  write_config 'sound = off' "sound_file = $BATS_TEST_TMPDIR/ding.oga"
  stub_players
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" \
    JIN_SESSION_ID=sess-21 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  assert_no_file "$SOUND_LOG"
  [ "$(wc -l <"$STOCK")" -eq 1 ]
}

@test "V-022: an unreadable sound_file is reported, the row is stocked anyway" {
  write_config 'sound = on' "sound_file = $BATS_TEST_TMPDIR/absent.oga"
  stub_players
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" \
    JIN_SESSION_ID=sess-22 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"sound_file is not readable"* ]]
  assert_no_file "$SOUND_LOG"
  [ "$(wc -l <"$STOCK")" -eq 1 ]
}

@test "V-023: unknown keys, bad values and malformed lines are reported and skipped" {
  write_config '# a comment' 'sound = maybe' 'colour = red' 'just-a-word'
  stub_players
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" \
    JIN_SESSION_ID=sess-23 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [[ "$stderr" == *"invalid sound=maybe"* ]]
  [[ "$stderr" == *"unknown config key: colour"* ]]
  [[ "$stderr" == *"malformed config line: just-a-word"* ]]
  [ "$(wc -l <"$STOCK")" -eq 1 ]
}

# --- 異常系 --------------------------------------------------------------

@test "V-013: a dead session is hidden from --list and pruned from the stock" {
  seed_stock \
    $'id-alive\ttask-complete\t200\tAlive\tALIVESUM' \
    $'id-dead\ttask-complete\t100\tDead\tDEADSUM'
  run_notifier STUB_INFO_FAIL=id-dead "$SCRIPT" --list "$STOCK" <<<""
  [ "$status" -eq 0 ]
  [[ "$output" == *ALIVESUM* ]]
  [[ "$output" != *DEADSUM* ]]
  grep -q $'^id-alive\t' "$STOCK"
  ! grep -q $'^id-dead\t' "$STOCK"
}

@test "V-015: a held lock fails open after ~5s without touching the stock" {
  seed_stock $'existing\tpermission\t100\tExisting\t'
  before=$(cat "$STOCK")
  lock="$STATE_HOME/jind-ai-notifier/stock.lock"
  ready="$BATS_TEST_TMPDIR/lock-ready"

  flock "$lock" -c "touch '$ready'; sleep 8" &
  holder=$!
  for _ in $(seq 1 100); do [ -f "$ready" ] && break; sleep 0.05; done

  start=$SECONDS
  run_notifier JIN_SESSION_ID=late \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="x" "$SCRIPT" listen
  elapsed=$((SECONDS - start))

  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true

  [ "$status" -eq 0 ]
  [ "$elapsed" -ge 4 ]
  [ "$(cat "$STOCK")" = "$before" ]
  [[ "$stderr" == *"could not lock"* ]]
}

@test "V-033: with no flock a live mkdir lock fails open after ~5s" {
  seed_stock $'existing\tpermission\t100\tExisting\t'
  before=$(cat "$STOCK")
  mkdir -p "$LOCK_DIR"
  # An owner that stays alive for the whole window: the bats process itself.
  printf '%s\n' "$$" >"$LOCK_DIR/pid"

  start=$SECONDS
  run_notifier PATH="$NO_FLOCK_PATH" JIN_SESSION_ID=late \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="x" "$SCRIPT" listen
  elapsed=$((SECONDS - start))

  [ "$status" -eq 0 ]
  [ "$elapsed" -ge 4 ]
  [ "$(cat "$STOCK")" = "$before" ]
  [[ "$stderr" == *"could not lock"* ]]
  [ -d "$LOCK_DIR" ] # a live holder's lock is never broken
}

@test "V-034: with no flock a lock whose owner died is reclaimed" {
  mkdir -p "$LOCK_DIR"
  dead_pid >"$LOCK_DIR/pid"

  start=$SECONDS
  run_notifier PATH="$NO_FLOCK_PATH" \
    JIN_SESSION_ID=sess-34 JIN_NOTIFY_KIND=permission "$SCRIPT" listen
  elapsed=$((SECONDS - start))

  [ "$status" -eq 0 ]
  # A live holder is given the full budget before anyone doubts it, so the
  # reclaim deliberately costs LOCK_WAIT. Only the first run after the death
  # pays it — the directory is gone afterwards.
  [ "$elapsed" -ge 4 ]
  grep -q $'^sess-34\t' "$STOCK"
  [ ! -d "$LOCK_DIR" ]
}

@test "V-035: with no flock an owner-less lock is reclaimed too" {
  # A directory with no pid file: the creator was killed in the microseconds
  # between the mkdir and recording itself. Nobody will ever remove it, so
  # every later run would fail open forever if we did not reclaim it.
  mkdir -p "$LOCK_DIR"

  start=$SECONDS
  run_notifier PATH="$NO_FLOCK_PATH" \
    JIN_SESSION_ID=sess-35 JIN_NOTIFY_KIND=permission "$SCRIPT" listen
  elapsed=$((SECONDS - start))

  [ "$status" -eq 0 ]
  [ "$elapsed" -ge 4 ]
  grep -q $'^sess-35\t' "$STOCK"
  [ ! -d "$LOCK_DIR" ]
}

@test "V-037: a lock that changes hands mid-check is never torn down" {
  # The TOCTOU that a naive "is the recorded PID alive?" walks into: the owner
  # we sampled exits, its successor takes the directory, and we would break a
  # live lock. lock_owner_gone must notice the claim changed.
  mkdir -p "$LOCK_DIR"
  dead_pid >"$LOCK_DIR/pid"

  run env -i PATH="$NO_FLOCK_PATH" HOME="$BATS_TEST_TMPDIR" \
    LOCK_DIR="$LOCK_DIR" LIVE="$$" \
    "$BASH" -c '
      source "$1"
      # Hand the lock to a live owner while lock_owner_gone is between its two
      # reads (it sleeps 0.05s there).
      ( sleep 0.02; printf "%s\n" "$LIVE" >"$LOCK_DIR/pid" ) &
      lock_owner_gone "$LOCK_DIR" && echo "TORE-DOWN" || echo "kept"
      wait
    ' _ "$SCRIPT"
  [ "$status" -eq 0 ]
  [ "$output" = "kept" ]
}

@test "V-030: a sound_command that fails never reaches the caller" {
  write_config 'sound = on' \
    'sound_command = no-such-command-here && printf "ran\n" >>"$CMD_LOG"'
  run_notifier \
    JIN_SESSION_ID=sess-30 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  assert_no_file "$CMD_LOG"
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  grep -q $'^sess-30\t' "$STOCK"
}

@test "V-041: the self-test reports sound = off and fails" {
  write_config 'sound = off'
  run_notifier "$SCRIPT" sound-test </dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"sound is off"* ]]
  assert_no_file "$SOUND_LOG"
}

@test "V-042: the self-test names an unreadable sound_file and fails" {
  write_config 'sound = on' 'sound_file = ~/no-such-sound.oga'
  stub_players
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" "$SCRIPT" sound-test </dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"no-such-sound.oga (NOT readable)"* ]]
  assert_no_file "$SOUND_LOG"
}

@test "V-043: the self-test reports an absent audio player and fails" {
  : >"$BATS_TEST_TMPDIR/ding.oga"
  write_config 'sound = on' "sound_file = $BATS_TEST_TMPDIR/ding.oga"
  run_notifier PATH="$STUB_DIR:$NO_PLAYER_BIN" "$SCRIPT" sound-test </dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"player         (none found)"* ]]
}

@test "V-044: the self-test surfaces a sound_command's exit status" {
  # The mirror image of V-030: a real dispatch detaches the command and drops
  # its status on the floor, which is precisely why this verb has to keep it.
  write_config 'sound = on' 'sound_command = exit 3'
  run_notifier "$SCRIPT" sound-test </dev/null
  [ "$status" -eq 1 ]
  [[ "$output" == *"exited 3"* ]]
}

@test "V-024: resolve_player gives up when PATH holds no player" {
  mkdir -p "$BATS_TEST_TMPDIR/empty-bin"
  # Absolute "$BASH": PATH here holds no player *and* no interpreter, so `env`
  # would have nothing to exec.
  run env -i PATH="$BATS_TEST_TMPDIR/empty-bin" HOME="$BATS_TEST_TMPDIR" \
    "$BASH" -c '
      source "$1"
      resolve_player "$2" && echo "unexpectedly resolved"
    ' _ "$SCRIPT" "$BATS_TEST_TMPDIR/ding.oga"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# --- 境界値 --------------------------------------------------------------

@test "V-016: an empty stock shows the no-pending message" {
  run_notifier "$SCRIPT" --list "$STOCK" <<<"x"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No pending notifications"* ]]
  ! grep -q 'session focus' "$STUB_LOG" 2>/dev/null
}

@test "V-017: control chars, ANSI, and long multibyte text sanitize to one <=120-char field" {
  raw=$'col1\tcol2\n\033[31mred\033[0m'"$(printf 'あ%.0s' $(seq 1 200))"
  run_notifier JIN_SESSION_ID=sess-17 \
    JIN_NOTIFY_KIND=task-complete STUB_OUTPUT="$raw" "$SCRIPT" listen
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  [ "$(awk -F'\t' 'NR==1{print NF}' "$STOCK")" -eq 5 ]

  summary=$(field 5)
  chars=$(printf '%s' "$summary" | LC_ALL=C.UTF-8 wc -m)
  [ "$chars" -le 120 ]
  [ "$summary" = "$(printf '%s' "$summary" | tr -d '[:cntrl:]')" ]
}

@test "V-025: comments, odd spacing, quotes and a leading ~ all parse" {
  touch "$BATS_TEST_TMPDIR/my ding.oga"
  write_config \
    '# notification sound' \
    '   sound=on' \
    '  sound_file  =  "~/my ding.oga"  ' \
    ''
  stub_players
  run_notifier PATH="$PLAYER_DIR:$SAFE_PATH" \
    JIN_SESSION_ID=sess-25 JIN_NOTIFY_KIND=permission \
    "$SCRIPT" listen
  [ "$status" -eq 0 ]
  wait_for_file "$SOUND_LOG"
  grep -qF "$BATS_TEST_TMPDIR/my ding.oga" "$SOUND_LOG"
  [[ "$stderr" != *"config"* ]]
}

@test "V-026: aplay is used for WAV only, never for another container" {
  stub_players aplay
  run env -i PATH="$PLAYER_DIR" HOME="$BATS_TEST_TMPDIR" \
    "$BASH" -c '
      source "$1"
      resolve_player "$2" && printf "wav: %s\n" "${PLAYER_CMD[*]}"
      resolve_player "$3" || echo "oga: none"
    ' _ "$SCRIPT" "$BATS_TEST_TMPDIR/x.wav" "$BATS_TEST_TMPDIR/x.oga"
  [ "$status" -eq 0 ]
  [[ "$output" == *"wav: aplay -q $BATS_TEST_TMPDIR/x.wav"* ]]
  [[ "$output" == *"oga: none"* ]]
}

@test "V-036: a keg-only flock is found even though PATH cannot see it" {
  # Homebrew's util-linux is keg-only, so its flock lives off PATH entirely.
  keg="$BATS_TEST_TMPDIR/keg/flock"
  mkdir -p "$(dirname "$keg")"
  printf '#!/bin/sh\nexit 0\n' >"$keg"
  chmod +x "$keg"

  run env -i PATH="$NO_FLOCK_BIN" HOME="$BATS_TEST_TMPDIR" \
    "$BASH" -c '
      source "$1"
      FLOCK_CANDIDATES=("$2")
      resolve_flock
      printf "%s" "${FLOCK_BIN:-none}"
    ' _ "$SCRIPT" "$keg"
  [ "$status" -eq 0 ]
  [ "$output" = "$keg" ]
}

@test "V-018: stock_delete_exact is a no-op once the line was overwritten" {
  mkdir -p "$(dirname "$STOCK")"
  run env -i PATH="$SAFE_PATH" HOME="$BATS_TEST_TMPDIR" \
    LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    bash -c '
      source "$1"
      STOCK="$2"
      stock_upsert "$3"
      stock_upsert "$4"
      stock_delete_exact "$3"
    ' _ "$SCRIPT" "$STOCK" \
    $'idX\ttask-complete\t100\tName\tOLD-A' \
    $'idX\tpermission\t200\tName\t'
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$STOCK")" -eq 1 ]
  [ "$(field 2)" = "permission" ]
  [ "$(field 3)" = "200" ]
}
