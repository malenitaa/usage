#!/usr/bin/env bash
#
# Claude Code statusLine script — writes official rate_limits usage
# (5h / 7d rolling windows) to ~/.claude/quota-status/current.json
# and prints a plain-text summary line for the Claude Code UI.
#
# Security notes:
#   - stdin is read exactly once into $input and only ever passed to
#     jq as DATA (via a pipe), never interpolated into a shell string,
#     heredoc, eval, or another script. This avoids the class of bug
#     where a crafted cwd/payload breaks out of a quoted context and
#     gets executed.
#   - No network access. No eval. Only writes to its own state file
#     under ~/.claude/quota-status/, via temp-file + atomic rename.

set -euo pipefail

STATE_DIR="$HOME/.claude/quota-status"
STATE_FILE="$STATE_DIR/current.json"
CONFIG_FILE="$HOME/.claude/usage-app-config.json"

mkdir -p "$STATE_DIR"

now_epoch="$(date +%s)"

# System language, not the shell's own locale env vars: many Mac users run
# a terminal with $LANG unset/C while their actual system language (what
# the README's audience actually reads) is something else entirely.
# `defaults read -g AppleLocale` is the authoritative source on macOS;
# $LC_ALL/$LC_MESSAGES/$LANG is the portable fallback everywhere else.
# Only Spanish gets its own set of strings -- every other language falls
# back to English rather than defaulting to Spanish for everyone, which is
# what this script did unconditionally before.
sys_locale=""
if command -v defaults >/dev/null 2>&1; then
  sys_locale="$(defaults read -g AppleLocale 2>/dev/null || true)"
fi
if [[ -z "$sys_locale" ]]; then
  sys_locale="${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}"
fi
case "$sys_locale" in
  es*) lang_code="es" ;;
  *) lang_code="en" ;;
esac

if [[ "$lang_code" == "es" ]]; then
  msg_no_jq="No se encontró jq en el PATH — instalá jq para habilitar el seguimiento de cupo."
  msg_no_jq_line="Uso de Claude: jq no encontrado"
  msg_no_rate_limits="No hay datos de rate_limits en el payload — requiere una cuenta Pro/Max de claude.ai y al menos una respuesta en esta sesión (Claude Code 2.1+)."
  msg_parse_error="No se pudo parsear el payload JSON del statusline."
  msg_line_bar_template="Uso de Claude — 5h [%s]  7d [%s]\n"
  msg_line_numbers_template="Uso de Claude — 5h: %s%%  7d: %s%%\n"
  msg_no_data_yet="Uso de Claude: sin datos todavía\n"
else
  msg_no_jq="jq was not found in PATH — install jq to enable quota tracking."
  msg_no_jq_line="Claude usage: jq not found"
  msg_no_rate_limits="No rate_limits data in the payload — requires a Pro/Max claude.ai account and at least one response in this session (Claude Code 2.1+)."
  msg_parse_error="Could not parse the statusline JSON payload."
  msg_line_bar_template="Claude usage — 5h [%s]  7d [%s]\n"
  msg_line_numbers_template="Claude usage — 5h: %s%%  7d: %s%%\n"
  msg_no_data_yet="Claude usage: no data yet\n"
fi

if ! command -v jq >/dev/null 2>&1; then
  # jq isn't available yet in this branch (that's the point of the check),
  # so this has to be a plain printf, not a jq-built JSON string. Safe
  # because msg_no_jq is one of our own fixed strings above, never
  # attacker/user-controlled input.
  # Without jq there is no way to merge into the schema-2 file without
  # clobbering other accounts' entries, so only write when no file exists
  # yet (the message is what matters — it tells the app what to say).
  if [[ ! -f "$STATE_FILE" ]]; then
    tmp_file="$(mktemp "$STATE_DIR/.current.json.XXXXXX")"
    printf '{"available": false, "message": "%s", "written_at": %s}\n' "$msg_no_jq" "$now_epoch" > "$tmp_file"
    mv -f "$tmp_file" "$STATE_FILE"
  fi
  echo "$msg_no_jq_line"
  exit 0
fi

# Independent of trayDisplay (the GUI menu bar's own setting, in the
# same file) — this app and the GUI app are separate processes reading
# the same config, so any combination of the two works without conflict.
statusline_display="numbers"
if [[ -f "$CONFIG_FILE" ]]; then
  candidate="$(jq -r '.statuslineDisplay // "numbers"' "$CONFIG_FILE" 2>/dev/null || echo "numbers")"
  case "$candidate" in
    numbers | bar | none) statusline_display="$candidate" ;;
    *) statusline_display="numbers" ;;
  esac
fi

# Which account this session belongs to. Concurrent sessions can be logged
# into different accounts via CLAUDE_CONFIG_DIR (e.g. an alias exporting a
# per-account config dir), and the statusline inherits each session's
# environment, so this attribution is exact even when sessions overlap. The
# rolling windows are per ACCOUNT, so mixing readings from two accounts into
# one pair of windows produced a chimera: each window silently showed
# whichever account had reported the later resets_at.
account_file="${CLAUDE_CONFIG_DIR:-$HOME}/.claude.json"
account_id="default"
if [[ -f "$account_file" ]]; then
  candidate="$(jq -r '.oauthAccount.emailAddress // empty' "$account_file" 2>/dev/null || true)"
  if [[ -n "$candidate" ]]; then
    account_id="$candidate"
  fi
fi

input="$(cat)"

# Claude Code can run multiple concurrent sessions (different terminals,
# a desktop app session, etc.) that all share this one state file. Each
# session's payload only carries the rate_limits it personally last saw,
# which can lag behind another session's fresher reading. To avoid a
# lagging session silently overwriting a higher, more current percentage
# with a stale lower one, we compare against whatever is already on disk
# and keep the higher reading for as long as it is the same window.
# The file as a whole is schema 2: {schema: 2, accounts: {<id>: entry}}.
# resolve_window below compares readings WITHIN one account, so what it
# needs as "old state" is this account's own entry. A schema-1 file (one
# accountless entry at the top level) is treated as empty rather than
# migrated: there is no way to know which account wrote it, and the
# windows relearn themselves on the next few refreshes anyway.
old_file="{}"
old_state="{}"
if [[ -f "$STATE_FILE" ]]; then
  old_candidate="$(cat "$STATE_FILE" 2>/dev/null || true)"
  if printf '%s' "$old_candidate" | jq -e . >/dev/null 2>&1; then
    if [[ "$(printf '%s' "$old_candidate" | jq -r '.schema // 1')" == "2" ]]; then
      old_file="$old_candidate"
      old_state="$(printf '%s' "$old_candidate" | jq -c --arg id "$account_id" '.accounts[$id] // {}')"
    fi
  fi
fi

# Single jq pass over the raw stdin payload — the only place untrusted
# data is parsed. Everything downstream reads from jq's own output,
# never from $input again.
state_json="$(
  printf '%s' "$input" | jq -c --argjson written_at "$now_epoch" --argjson old_state "$old_state" --arg no_rate_limits_msg "$msg_no_rate_limits" '
    def round1dp: if . == null then null else ((. * 10 | round) / 10) end;
    # resets_at identifies WHICH window a reading describes, and it is the
    # only reliable way to order two readings that came from different
    # sessions. An idle session keeps reporting whatever window it last
    # saw, which can be a window that already ended, so both halves of
    # this matter:
    #
    #   new resets_at < old  -> the session is describing a window that
    #                           has already rolled over. Strictly stale,
    #                           discard it however high its number is.
    #   new resets_at > old  -> a genuine rollover. Take it immediately,
    #                           even though the number drops to near zero.
    #   same resets_at       -> same window, and usage inside a window
    #                           only accumulates, so the highest reading
    #                           anyone reported is the true one.
    #
    # This replaces a rule that only held a higher value for 5 minutes and
    # only against drops of 20+ points. Both knobs were guesses, and the
    # time limit defeated the purpose: an idle session writes whenever it
    # happens to refresh, usually well past those 5 minutes, so the stale
    # number won and no warning was raised.
    def resolve_window(old_window; new_window):
      (old_window.pct // null) as $old_pct
      | (old_window.resets_at // null) as $old_resets_at
      | (new_window.resets_at // null) as $new_resets_at
      # An incomplete NEW reading (a session whose payload is missing this
      # window) must never erase a known value: two concurrent sessions of
      # one account can disagree on which windows they carry, and the one
      # with less information used to null out the data of the other on every
      # refresh, ping-ponging the panel between a number and --%.
      | if new_window.pct == null or $new_resets_at == null
        then (if $old_pct == null then new_window + {captured_at: $written_at, stale_suspect: false} else old_window end)
        elif $old_pct == null or $old_resets_at == null
        then new_window + {captured_at: $written_at, stale_suspect: false}
        elif $new_resets_at < $old_resets_at then old_window + {stale_suspect: true}
        elif $new_resets_at > $old_resets_at then new_window + {captured_at: $written_at, stale_suspect: false}
        elif $old_pct > new_window.pct then old_window + {stale_suspect: true}
        else new_window + {captured_at: $written_at, stale_suspect: false}
        end;
    ($old_state.five_hour // null) as $old_fh
    | ($old_state.seven_day // null) as $old_sd
    | (.rate_limits.five_hour.used_percentage // null | round1dp) as $fh_pct
    | (.rate_limits.seven_day.used_percentage // null | round1dp) as $sd_pct
    | {
      model: (.model.display_name // .model.id // null),
      five_hour: resolve_window($old_fh; {pct: $fh_pct, resets_at: (.rate_limits.five_hour.resets_at // null)}),
      seven_day: resolve_window($old_sd; {pct: $sd_pct, resets_at: (.rate_limits.seven_day.resets_at // null)}),
      # Per-session figures, unlike the windows above, which are per account.
      # Whichever session refreshed last is the one recorded here - the menu
      # bar app lives outside Claude Code and has no session of its own, so
      # "the session you are looking at" can only be approximated by the most
      # recently active one. That is why the name travels with the numbers:
      # so the panel can never show you one session labelled as another.
      session: {
        name: (.session_name // null),
        tokens_in: (.context_window.total_input_tokens // null),
        tokens_out: (.context_window.total_output_tokens // null),
        context_pct: (.context_window.used_percentage // null),
        context_size: (.context_window.context_window_size // null)
      },
      written_at: $written_at
    }
    | . + {available: ((.five_hour.pct != null) or (.seven_day.pct != null))}
    | if .available then . else
        {available: false, model: .model, message: $no_rate_limits_msg, written_at: $written_at}
      end
  ' 2>/dev/null
)" || state_json="" # jq may print a reading before failing on what follows it

if [[ -z "$state_json" ]]; then
  # A payload we cannot read says nothing about usage: report it, but leave
  # this account's last good reading as it is.
  if [[ "$(printf '%s' "$old_state" | jq -r '.available // false')" == "true" ]]; then
    printf '%s\n' "$msg_parse_error"
    exit 0
  fi
  state_json="$(jq -n --argjson written_at "$now_epoch" --arg message "$msg_parse_error" '{available: false, message: $message, written_at: $written_at}')"
fi

# Fold this account's entry back into the whole file, preserving every
# other account's entry untouched. Entries that no session has refreshed
# in 30 days are pruned — a logged-out account would otherwise show its
# last reading forever.
file_json="$(
  jq -nc --argjson old_file "$old_file" --argjson entry "$state_json" \
        --arg id "$account_id" --argjson now "$now_epoch" '
    $old_file
    | {schema: 2, accounts: (.accounts // {}), written_at: $now}
    | .accounts[$id] = ($entry + {account: $id})
    | .accounts |= with_entries(select((.value.written_at // 0) >= ($now - 2592000)))
  '
)"

tmp_file="$(mktemp "$STATE_DIR/.current.json.XXXXXX")"
printf '%s\n' "$file_json" > "$tmp_file"
mv -f "$tmp_file" "$STATE_FILE"

# Build the human-readable statusline line from our OWN trusted state
# file (already-validated JSON), not from the raw stdin payload. "bar"
# and "numbers" are mutually exclusive by design — a single terminal
# line doesn't have room to show both without getting cramped, so pick
# one or the other. "none" prints nothing on success (errors below are
# always shown regardless of the setting, since they're not a display
# preference — they mean something needs fixing).
if [[ "$(printf '%s' "$state_json" | jq -r '.available')" == "true" ]]; then
  case "$statusline_display" in
    none)
      : # intentionally silent
      ;;
    bar)
      # 10-segment bar using Unicode block glyphs (█ filled / ░ empty).
      # Needs a terminal font with those glyphs — if yours renders them
      # as boxes or "?", switch statuslineDisplay back to "numbers".
      bars="$(
        printf '%s' "$state_json" | jq -r '
          def bar: (. // 0) as $p | ([$p / 10 | round, 10] | min) as $f
            | ([range(0; 10) as $i | if $i < $f then "█" else "░" end] | join(""));
          "\(.five_hour.pct | bar)\t\(.seven_day.pct | bar)"
        '
      )"
      fh_bar="${bars%%$'\t'*}"
      sd_bar="${bars#*$'\t'}"
      printf "$msg_line_bar_template" "$fh_bar" "$sd_bar"
      ;;
    numbers | *)
      # Capped at 100 for display only (the state file keeps the raw figure):
      # the real number can exceed 100 when a request admitted just under the
      # cap finishes and its full cost lands on the window, and Anthropic own
      # usage screen caps what it shows the same way.
      fh="$(printf '%s' "$state_json" | jq -r 'if .five_hour.pct != null then ([.five_hour.pct, 100] | min | tostring) else "?" end')"
      sd="$(printf '%s' "$state_json" | jq -r 'if .seven_day.pct != null then ([.seven_day.pct, 100] | min | tostring) else "?" end')"
      printf "$msg_line_numbers_template" "$fh" "$sd"
      ;;
  esac
else
  printf "$msg_no_data_yet"
fi
