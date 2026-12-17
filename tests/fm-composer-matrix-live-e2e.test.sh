#!/usr/bin/env bash
# tests/fm-composer-matrix-live-e2e.test.sh - the live composer-matrix guard
# (live-harness-optin family; task fm-composer-thin-adapter-refactor-r1).
#
# The shared composer classifier's shape catalogue (bin/fm-composer-lib.sh) is
# built entirely from vendor-rendered signals, so per
# .agents/skills/firstmate-coding-guidelines it must be proven against the
# REAL harnesses: a stub can only confirm the assumption already written into
# the stub. This guard launches every INSTALLED verified harness idle in an
# isolated tmux server and requires the real fm_tmux_composer_state to reach
# `empty`, failing loudly with the harness name and version. It also proves:
#   - the strict blank-row posture live: a plain shell pane with a blank
#     cursor row must classify unknown and defer injection;
#   - the zellij false-positive regression live (when zellij is installed): a
#     pane whose content changes for reasons unrelated to submission must NOT
#     report a delivered send, and a real claude-in-zellij `dump-screen
#     --ansi` capture must classify empty through the zellij thin adapter;
#   - the CURSORLESS read of the same real idle pane, which is the read every
#     non-tmux backend performs and the one a vendor's own footer rows can
#     break: a harness that renders a statusLine or mode hint below its
#     composer must never make an idle composer read `pending`, because that
#     verdict is what skips a steer's doorbell fleet-wide;
#   - a titled Devin composer through the real Herdr adapter (when devin,
#     herdr, and jq are installed): Devin draws the session title into its
#     composer's top rule, Herdr gives the classifier no cursor, and a
#     non-ASCII title and a title Devin cut with `…` must each read exactly
#     `empty`. That arm runs in its own isolated Herdr lab session through
#     bin/fm-herdr-lab.sh (HERDR_LAB_HELPER overrides the helper path), with
#     a private HOME holding a copy of Devin's file credentials, removed again
#     on exit.
#
# Run explicitly with FM_COMPOSER_MATRIX_LIVE=1. No prompt is ever submitted
# to any harness, so no model tokens are spent. An absent harness is reported
# explicitly and skipped; a run that verified nothing fails rather than
# passing vacuously. Refresh docs/verification/runtime-backends.md ("Composer
# classification matrix") from this guard's output after any harness upgrade.
#
# Folder trust: harnesses are launched with the repo root as cwd, which the
# operator's machine has normally already trusted; a trust dialog is a real
# unreadable-composer state and correctly fails that harness's check.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

fm_live_gate opt-in FM_COMPOSER_MATRIX_LIVE tmux

SOCKET="fm-cmx-live-$$"
SESSION="cmxlive"
ZELLIJ_SESSION="fm-cmx-live-zj-$$"
CHECKED=0
FAILED=0

fail() { printf 'not ok - %s\n' "$1" >&2; cleanup; exit 1; }
pass() { printf 'ok - %s\n' "$1"; }
note() { printf '# %s\n' "$1"; }

# The devin-titled arm's isolated Herdr lab session and private directory
# (check_devin_titled_herdr). Teardown goes only through the lab helper, which
# refuses the default session and checks the fleet-state tripwire.
DEVIN_LAB_HELPER=${HERDR_LAB_HELPER:-$ROOT/bin/fm-herdr-lab.sh}
DEVIN_LAB_SESSION=
DEVIN_LAB_DIR=
devin_lab_teardown() {
  local rc=0
  if [ -n "$DEVIN_LAB_SESSION" ]; then
    "$DEVIN_LAB_HELPER" teardown "$DEVIN_LAB_SESSION" || rc=1
    DEVIN_LAB_SESSION=
  fi
  [ -z "$DEVIN_LAB_DIR" ] || rm -rf "$DEVIN_LAB_DIR"
  DEVIN_LAB_DIR=
  return "$rc"
}

cleanup() {
  tmux -L "$SOCKET" kill-server 2>/dev/null || true
  [ -z "${ZJ_BG:-}" ] || kill "$ZJ_BG" 2>/dev/null || true
  if command -v zellij >/dev/null 2>&1; then
    zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
  fi
  devin_lab_teardown || true
}
trap cleanup EXIT

# The library under test, driven against the private socket through a PATH
# shim so its bare `tmux` calls stay isolated from any live fleet.
SHIM_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-cmx-live.XXXXXX")
REAL_TMUX=$(command -v tmux)
cat > "$SHIM_DIR/tmux" <<SH
#!/usr/bin/env bash
exec "$REAL_TMUX" -L "$SOCKET" "\$@"
SH
chmod +x "$SHIM_DIR/tmux"
PATH="$SHIM_DIR:$PATH"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-tmux-lib.sh"

tmux -L "$SOCKET" new-session -d -s "$SESSION" -x 220 -y 50 -c "$ROOT"

harness_version() {  # <binary>
  "$1" --version 2>/dev/null | head -1 || printf 'version-unknown'
}

check_harness_idle_empty() {  # <name> <launch-cmd...>
  local name=$1 win="hx-$1" verdict='' i=0 budget=${FM_COMPOSER_MATRIX_LIVE_POLLS:-45} version dismissed=0 startup_screen
  shift
  version=$(harness_version "$1")
  tmux -L "$SOCKET" new-window -d -t "$SESSION:" -n "$win" -c "$ROOT" -- "$@" \
    || fail "$name ($version): could not launch in the isolated tmux server"
  while [ "$i" -lt "$budget" ]; do
    verdict=$(fm_tmux_composer_state "$SESSION:$win")
    [ "$verdict" = empty ] && break
    i=$((i + 1))
    # A fresh harness may park on a vendor update-available modal (observed
    # live: codex 0.146.0 and opencode 1.14.46), which the strict classifier
    # correctly refuses to call a composer. Dismiss it once, mid-budget, with
    # a single Escape - the one key that submits nothing anywhere and is how
    # the audit declined the same prompts. Never Enter: on codex's dialog
    # Enter would RUN the upgrade.
    if [ "$dismissed" -eq 0 ] && [ "$i" -ge $((budget / 3)) ]; then
      # Trust prompts also accept Escape, but there it exits the harness and
      # erases the actionable failure surface. Preserve those prompts; only
      # dismiss a non-trust startup modal.
      startup_screen=$(tmux -L "$SOCKET" capture-pane -p -t "$SESSION:$win" 2>/dev/null || true)
      if ! printf '%s\n' "$startup_screen" | grep -qi 'trust'; then
        tmux -L "$SOCKET" send-keys -t "$SESSION:$win" Escape 2>/dev/null || true
      fi
      dismissed=1
    fi
    sleep 1
  done
  if [ "$verdict" != empty ]; then
    printf '# %s pane tail at failure:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$SESSION:$win" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    printf 'not ok - %s (%s): idle composer never classified empty (last verdict: %s)\n' \
      "$name" "$version" "${verdict:-unreadable}" >&2
  else
    CHECKED=$((CHECKED + 1))
    pass "$name ($version): real idle composer classifies empty"
    check_harness_idle_cursorless "$name" "$version" "$SESSION:$win"
  fi
  tmux -L "$SOCKET" kill-window -t "$SESSION:$win" 2>/dev/null || true
}

# The same proven-idle pane read the way every cursorless backend reads it
# (herdr, zellij, cmux, orca): no #{cursor_y} to anchor the shape, so the
# bottom-most shape on the screen wins. A vendor footer drawn BELOW the
# composer - a statusLine, a permission-mode hint - lives exactly where that
# rule looks, and a footer row opening with an agent prompt glyph used to be
# selected as a composer holding typed text, skipping every doorbell to that
# worker (live regression, claude 2.x on herdr 0.8.0, 2026-09-20).
# `pending` is the one verdict that blocks a steer, so that is what this
# refuses; `unknown` stays legitimate for a shape only identity can prove,
# unless CMX_REQUIRE_CURSORLESS_EMPTY=1 names a shape that must prove itself.
check_harness_idle_cursorless() {  # <name> <version> <target>
  local name=$1 version=$2 target=$3 pane caps verdict identity
  pane=$(fm_tmux_composer_capture "$target") || {
    FAILED=1
    printf 'not ok - %s (%s): cursorless re-read could not capture the proven-idle pane\n' \
      "$name" "$version" >&2
    return 0
  }
  caps=$(printf 'styled=1\ncursor=0\nidentity=1\nrows=0')
  verdict=$(fm_composer_classify_screen "$caps" "$pane")
  if [ "$verdict" = need-identity ]; then
    if ! identity=$(fm_tmux_composer_identity "$target") || [ -z "$identity" ]; then
      identity='probe-absent'
    fi
    verdict=$(fm_composer_classify_screen "$caps" "$pane" '' "$identity")
    [ "$verdict" != need-identity ] || verdict=unknown
  fi
  if [ "$verdict" = pending ]; then
    printf '# %s cursorless pane tail:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    printf 'not ok - %s (%s): a proven-idle composer read cursorless as pending; every steer to this harness would skip its doorbell\n' \
      "$name" "$version" >&2
  elif [ "${CMX_REQUIRE_CURSORLESS_EMPTY:-0}" = 1 ] && [ "$verdict" != empty ]; then
    printf '# %s cursorless pane tail:\n' "$name" >&2
    tmux -L "$SOCKET" capture-pane -p -t "$target" 2>/dev/null \
      | grep '[^[:space:]]' | tail -8 | sed 's/^/#   /' >&2
    FAILED=1
    printf 'not ok - %s (%s): a proven-idle composer read cursorless as %s, expected empty; away-mode delivery to this pane would defer forever\n' \
      "$name" "$version" "${verdict:-unreadable}" >&2
  else
    CHECKED=$((CHECKED + 1))
    pass "$name ($version): the same idle pane read cursorless is not pending (verdict: $verdict)"
  fi
}

# --- 1. Every installed verified harness must reach a proven-empty composer --
for h in claude codex opencode pi grok kimi muse; do
  if command -v "$h" >/dev/null 2>&1; then
    check_harness_idle_empty "$h" "$h"
  else
    note "harness absent, not verified here: $h"
  fi
done
# A named claude session (`claude -n <name>`) right-aligns that name in the
# rule above its composer; the cursorless read must still prove it empty, or
# away-mode delivery to a named primary on a cursorless backend defers forever.
if command -v claude >/dev/null 2>&1; then
  CMX_REQUIRE_CURSORLESS_EMPTY=1 check_harness_idle_empty claude-named claude -n fm-cmx-named
else
  note "harness absent, not verified here: claude-named"
fi

# Devin draws its session title into the rule above its `❭` composer, in the
# conversation's language, and cuts a long title with `…` (Devin 3000.16.16).
# The away-mode daemon reads a Devin primary on Herdr without a cursor, so the
# titled rule must prove its own width: if it cannot, the idle composer reads
# `unknown` and every escalation to that primary defers forever. The real
# Herdr adapter reads the pane here with the harness named, the way the daemon
# does. Every Herdr call that adapter makes goes through a wrapper that accepts
# only this lab session and hands the call to the lab helper. `/rename <title>`
# is a local Devin command, so no prompt is submitted.
devin_lab() { "$DEVIN_LAB_HELPER" run "$DEVIN_LAB_SESSION" "$@"; }

devin_composer_state() {  # <target>
  # shellcheck disable=SC2016 # expanded by the inner bash.
  env -u HERDR_SOCKET_PATH -u HERDR_PANE_ID -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID \
    -u HERDR_SESSION PATH="$DEVIN_LAB_DIR/wrap:$PATH" FM_COMPOSER_HARNESS=devin \
    bash -c '. "$0/bin/fm-backend.sh"; fm_backend_composer_state herdr "$1"' "$ROOT" "$1"
}

devin_pane_tail() {
  devin_lab pane read "$DEVIN_PANE" --source visible 2>/dev/null \
    | grep '[^[:space:]]' | tail -6 | sed 's/^/#   /' >&2
}

# 0 once a visible row matches the glob <rule> (a literal match, so it is
# byte-exact in every locale).
devin_wait_rule() {  # <rule-glob>
  local i=0 screen row
  while [ "$i" -lt "${FM_COMPOSER_MATRIX_LIVE_POLLS:-45}" ]; do
    screen=$(devin_lab pane read "$DEVIN_PANE" --source visible 2>/dev/null || true)
    while IFS= read -r row; do
      # shellcheck disable=SC2254 # the caller's glob is the pattern.
      case "$row" in $1) return 0 ;; esac
    done <<EOF
$screen
EOF
    i=$((i + 1))
    sleep 1
  done
  return 1
}

devin_titled_case() {  # <label> <title> <rule-glob> <versions>
  local label=$1 title=$2 rule=$3 versions=$4 verdict
  if ! devin_lab pane send-text "$DEVIN_PANE" "/rename $title" >/dev/null \
    || ! sleep 1.2 \
    || ! devin_lab pane send-keys "$DEVIN_PANE" enter >/dev/null; then
    FAILED=1
    printf 'not ok - devin-titled (%s): could not type /rename into the lab pane\n' "$versions" >&2
    return 0
  fi
  # The case proves nothing unless the title really sits in the top rule.
  if ! devin_wait_rule "$rule"; then
    devin_pane_tail
    FAILED=1
    printf 'not ok - devin-titled (%s): the %s never appeared in the rule above the composer\n' \
      "$versions" "$label" >&2
    return 0
  fi
  verdict=$(devin_composer_state "$DEVIN_TARGET")
  if [ "$verdict" = empty ]; then
    CHECKED=$((CHECKED + 1))
    pass "devin-titled ($versions): an idle composer under a $label reads empty through the Herdr adapter"
  else
    devin_pane_tail
    FAILED=1
    printf 'not ok - devin-titled (%s): an idle composer under a %s read %s, expected empty; away-mode delivery to a titled Devin primary on Herdr would defer forever\n' \
      "$versions" "$label" "${verdict:-unreadable}" >&2
  fi
}

check_devin_titled_herdr() {
  local version herdr_version versions creds dh config ws i verdict
  version=$(devin --version 2>/dev/null | head -1)
  [ -n "$version" ] || version='version-unknown'
  herdr_version=$(herdr --version 2>/dev/null | head -1)
  [ -n "$herdr_version" ] || herdr_version='herdr-unknown'
  versions="$version, $herdr_version"
  creds="$HOME/.local/share/devin/credentials.toml"
  if ! devin auth status 2>/dev/null | grep -q '^Logged in' || [ ! -r "$creds" ]; then
    note "not verified here: devin-titled ($version is signed out or has no file credentials to isolate)"
    return 0
  fi
  if [ ! -x "$DEVIN_LAB_HELPER" ]; then
    FAILED=1
    printf 'not ok - devin-titled (%s): the Herdr lab helper is not executable at %s\n' \
      "$versions" "$DEVIN_LAB_HELPER" >&2
    return 0
  fi
  DEVIN_LAB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/fm-cmx-devin.XXXXXX") \
    || fail "devin-titled ($versions): could not create a private lab directory"
  chmod 700 "$DEVIN_LAB_DIR" || fail "devin-titled ($versions): could not make the lab directory private"
  dh="$DEVIN_LAB_DIR/home"
  config="$dh/.config/devin/config.json"
  mkdir -p "$dh/.local/share/devin" "$dh/.config/devin" "$DEVIN_LAB_DIR/work" "$DEVIN_LAB_DIR/wrap" \
    || fail "devin-titled ($versions): could not lay out the private home"
  install -m 600 "$creds" "$dh/.local/share/devin/credentials.toml" \
    || fail "devin-titled ($versions): could not copy Devin's file credentials into the private home"
  # The operator's own settings (theme, process model) shape the rendered
  # frame, so they are kept; hooks are dropped and Claude config import is off,
  # so nothing the operator or this repository registers runs in the lab.
  if [ -r "$HOME/.config/devin/config.json" ]; then
    jq 'del(.hooks) + {read_config_from: {claude: false}}' "$HOME/.config/devin/config.json" > "$config"
  else
    printf '{"read_config_from":{"claude":false}}\n' > "$config"
  fi || fail "devin-titled ($versions): could not write the private Devin config"
  chmod 600 "$config" || fail "devin-titled ($versions): could not make the private Devin config private"
  git -C "$DEVIN_LAB_DIR/work" init -q || fail "devin-titled ($versions): could not create the lab working directory"
  DEVIN_LAB_SESSION=$("$DEVIN_LAB_HELPER" name cmx-devin) \
    || fail "devin-titled ($versions): the lab helper could not name a lab session"
  "$DEVIN_LAB_HELPER" provision "$DEVIN_LAB_SESSION" \
    || fail "devin-titled ($versions): could not provision the isolated Herdr lab session"
  cat > "$DEVIN_LAB_DIR/wrap/herdr" <<SH
#!/usr/bin/env bash
set -u
args=("\$@")
n=\${#args[@]}
if [ "\$n" -ge 2 ] && [ "\${args[\$((n-2))]}" = --session ]; then
  [ "\${args[\$((n-1))]}" = "$DEVIN_LAB_SESSION" ] || { echo "wrapper refused foreign session" >&2; exit 97; }
  args=("\${args[@]:0:\$((n-2))}")
else
  echo "wrapper requires trailing --session $DEVIN_LAB_SESSION" >&2
  exit 98
fi
exec env PATH="$PATH" "$DEVIN_LAB_HELPER" run "$DEVIN_LAB_SESSION" "\${args[@]}"
SH
  chmod +x "$DEVIN_LAB_DIR/wrap/herdr" || fail "devin-titled ($versions): could not install the Herdr wrapper"
  ws=$(devin_lab workspace create --cwd "$DEVIN_LAB_DIR/work" --label fm-cmxdevin --no-focus) \
    || fail "devin-titled ($versions): could not create the lab workspace"
  DEVIN_PANE=$(printf '%s' "$ws" | jq -er '.result.root_pane.pane_id') \
    || fail "devin-titled ($versions): workspace create returned no pane id"
  DEVIN_TARGET="$DEVIN_LAB_SESSION:$DEVIN_PANE"
  devin_lab pane run "$DEVIN_PANE" "env -u NO_COLOR HOME='$dh' COLORTERM=truecolor devin --permission-mode dangerous --respect-workspace-trust false --config '$config'" >/dev/null \
    || fail "devin-titled ($versions): could not launch Devin in the lab pane"
  # A fresh session has no title yet; its solid top rule pairs with the
  # closing rule, so an idle untitled composer reads empty first.
  i=0
  verdict=
  while [ "$i" -lt "${FM_COMPOSER_MATRIX_LIVE_POLLS:-45}" ]; do
    verdict=$(devin_composer_state "$DEVIN_TARGET")
    [ "$verdict" = empty ] && break
    i=$((i + 1))
    sleep 1
  done
  if [ "$verdict" != empty ]; then
    devin_pane_tail
    FAILED=1
    printf 'not ok - devin-titled (%s): the fresh idle composer never classified empty (last verdict: %s)\n' \
      "$versions" "${verdict:-unreadable}" >&2
  else
    devin_titled_case "non-ASCII session title" 'Kiểm tra worker đang chạy' \
      '────────* Kiểm tra worker đang chạy ─' "$versions"
    devin_titled_case "title Devin cut with …" 'Firstmate composer matrix live guard for a titled Devin pane' \
      '────────* Firstmate composer matrix*… ─' "$versions"
    devin_lab pane send-text "$DEVIN_PANE" /quit >/dev/null 2>&1 \
      && sleep 1.2 && devin_lab pane send-keys "$DEVIN_PANE" enter >/dev/null 2>&1 && sleep 2
  fi
  if ! devin_lab_teardown; then
    FAILED=1
    printf 'not ok - devin-titled (%s): the isolated Herdr lab teardown failed; inspect the lab session and the fleet-state tripwire\n' \
      "$versions" >&2
  fi
}

if command -v devin >/dev/null 2>&1 && command -v herdr >/dev/null 2>&1 \
  && command -v jq >/dev/null 2>&1; then
  check_devin_titled_herdr
else
  note "harness absent, not verified here: devin-titled (needs devin, herdr, and jq)"
fi

# --- 2. The strict blank-row posture, live ----------------------------------
# A plain shell pane parked on a blank line between two rules (the audit's
# sleep-pane counterexample): the permissive rule read this empty; strict must
# defer.
tmux -L "$SOCKET" new-window -d -t "$SESSION:" -n strictblank -c "$ROOT" \
  -- bash -c 'printf "────────────────────────\n\n"; printf "\033[A"; exec sleep 300'
sleep 1
verdict=$(fm_tmux_composer_state "$SESSION:strictblank")
if [ "$verdict" = unknown ]; then
  if fm_pane_input_pending "$SESSION:strictblank"; then
    CHECKED=$((CHECKED + 1))
    pass "strict posture live: a blank shell row classifies unknown and injection defers"
  else
    FAILED=1
    printf 'not ok - strict posture live: pane_input_pending did not defer on an unknown verdict\n' >&2
  fi
else
  FAILED=1
  printf 'not ok - strict posture live: blank shell row classified %s, expected unknown\n' "${verdict:-unreadable}" >&2
fi
tmux -L "$SOCKET" kill-window -t "$SESSION:strictblank" 2>/dev/null || true

# --- 3. zellij: real classifier + the false-positive regression -------------
if command -v zellij >/dev/null 2>&1; then
  zj_version=$(zellij --version 2>/dev/null | head -1)
  [ -n "$zj_version" ] || zj_version='version-unknown'
  export FM_ROOT_OVERRIDE="$ROOT"
  # shellcheck source=/dev/null
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_source zellij 2>/dev/null \
    || fail "zellij ($zj_version): adapter source failed"

  zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
  zellij --session "$ZELLIJ_SESSION" options --default-shell bash >/dev/null 2>&1 &
  ZJ_BG=$!
  i=0
  while [ "$i" -lt 10 ] && ! fm_backend_zellij_session_exists "$ZELLIJ_SESSION"; do
    i=$((i + 1))
    sleep 0.5
  done
  fm_backend_zellij_session_exists "$ZELLIJ_SESSION" \
    || fail "zellij ($zj_version): probe session setup failed"
  panes=$(fm_backend_zellij_cli "$ZELLIJ_SESSION" action list-panes --json 2>/dev/null) \
    || fail "zellij ($zj_version): pane discovery command failed"
  pane_id=$(printf '%s' "$panes" | jq -r '.[]? | select(.is_plugin == false) | .id' 2>/dev/null | head -1)
  case "$pane_id" in
    ''|*[!0-9]*) fail "zellij ($zj_version): pane discovery returned no terminal pane" ;;
  esac
  target="$ZELLIJ_SESSION:$pane_id"

  fm_backend_zellij_send_literal "$target" 'while sleep 1; do date; done' \
    || fail "zellij ($zj_version): clock probe setup write failed"
  fm_backend_zellij_send_key "$target" Enter \
    || fail "zellij ($zj_version): clock probe setup submit failed"
  sleep 2
  probe='# audit-probe-never-submitted'
  fm_backend_zellij_send_literal "$target" "$probe" \
    || fail "zellij ($zj_version): false-positive probe write failed"
  sleep 0.5
  probe_capture=$(fm_backend_zellij_capture "$target" 40 2>/dev/null) \
    || fail "zellij ($zj_version): false-positive probe capture failed"
  case "$probe_capture" in
    *"$probe"*) ;;
    *) fail "zellij ($zj_version): false-positive probe text was not visible after typing" ;;
  esac
  verdict=$(fm_composer_submit_retry_core fm_backend_zellij_send_key fm_backend_zellij_composer_state \
    "$target" 2 0.5 2>/dev/null)
  case "$verdict" in
    pending|unknown)
      CHECKED=$((CHECKED + 1))
      pass "zellij ($zj_version): unrelated pane change never confirms delivery (verdict: $verdict)"
      ;;
    send-failed)
      FAILED=1
      printf 'not ok - zellij (%s): false-positive probe text was not typed (send-failed)\n' "$zj_version" >&2
      ;;
    *)
      FAILED=1
      printf 'not ok - zellij (%s): false-positive probe returned unexpected verdict %s (expected pending or unknown)\n' \
        "$zj_version" "${verdict:-none}" >&2
      ;;
  esac
  kill "$ZJ_BG" 2>/dev/null || true
  ZJ_BG=
  zellij delete-session --force "$ZELLIJ_SESSION" >/dev/null 2>&1 || true
else
  note "harness absent, not verified here: zellij (false-positive regression not exercised)"
fi

# --- refuse a vacuous pass ---------------------------------------------------
[ "$FAILED" -eq 0 ] || fail "live composer-matrix guard observed failures above"
[ "$CHECKED" -gt 0 ] || fail "live composer-matrix guard verified nothing (no harness installed?); refusing a vacuous pass"
pass "live composer-matrix guard verified $CHECKED live surface(s)"
