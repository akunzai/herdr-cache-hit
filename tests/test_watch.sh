#!/usr/bin/env bash
set -u
ROOT="$(cd -- "$(dirname -- "$0")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/cache-hit-test.XXXXXX")
trap 'cancel_timer; rm -rf "$TMP"' EXIT
export CODEX_SESSIONS_DIR="$TMP/sessions" HERDR_PLUGIN_STATE_DIR="$TMP/state" HODEX_SESSIONS_DIR="$TMP/unused"
export AGY_STATUSLINE_STATE_DIR="$TMP/agy-statusline"
export HERDR_PLUGIN_CONFIG_DIR="$TMP/config"
export HERDR_NO_TIMER=1
mkdir -p "$CODEX_SESSIONS_DIR/2026/09/06"
source "$ROOT/lib/core.sh"; source "$ROOT/lib/codex.sh"; source "$ROOT/lib/agy.sh"; source "$ROOT/lib/claude.sh"; source "$ROOT/lib/opencode.sh"; source "$ROOT/lib/cache.sh"
fail=0
ok() { printf 'ok - %s\n' "$1"; }
not_ok() { printf 'not ok - %s\n' "$1"; fail=1; }
assert_eq() { if [[ "$1" == "$2" ]]; then ok "$3"; else printf 'not ok - %s\n' "$3"; fail=1; fi; }
assert_cmd() { if eval "$1" >/dev/null 2>&1; then ok "$2"; else not_ok "$2"; fi; }
assert_eq "$(sh "$ROOT/scripts/run-bash.sh" -c 'printf launched')" launched 'sh launcher starts Bash'
# A native Windows jq would end every raw line in \r; values must compare exactly.
assert_eq "$(jq -rn '"t1", "t2"' | od -An -c | tr -d ' \n')" 't1\nt2\n' 'jq raw output has LF line endings'
if command -v python3 >/dev/null 2>&1; then
  if python3 "$ROOT/tests/test_claude_session.py"; then
    ok 'Claude missing-session resolver fixtures'
  else
    not_ok 'Claude missing-session resolver fixtures'
  fi
  if python3 "$ROOT/tests/test_opencode_session.py"; then
    ok 'OpenCode missing-session resolver fixtures'
  else
    not_ok 'OpenCode missing-session resolver fixtures'
  fi
fi

# Warmer duration is measured from the first warm attempt and can be set at
# the root (global mode) or overridden per agent. Zero remains unlimited.
duration_sid=duration_session
duration_now=$(date +%s)
duration_started=$(warm_started_path agy "$duration_sid")
mkdir -p "$CONFIG_DIR" "$STATE_DIR"
printf '{"agy":{"cache_warmer_sessions":["%s"],"cache_warmer_duration_hours":2}}\n' "$duration_sid" >"$CONFIG_FILE"
printf '%s\n' "$((duration_now - 3599))" >"$duration_started"
assert_cmd "warmer_enabled_for_session agy '$duration_sid'" 'finite warmer duration remains active before its deadline'
printf '%s\n' "$((duration_now - 7201))" >"$duration_started"
assert_cmd "! warmer_enabled_for_session agy '$duration_sid'" 'finite warmer duration expires after the configured hours'
printf '{"cache_warmer_global_enabled":true,"cache_warmer_duration_hours":0}\n' >"$CONFIG_FILE"
assert_cmd "warmer_enabled_for_session agy '$duration_sid'" 'zero warmer duration stays unlimited in global mode'

pid_is_live() {
  if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
    kill -0 "$1" 2>/dev/null
    return $?
  fi
  local stat
  stat=$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ') || return 1
  [[ -n "$stat" && "$stat" != Z* ]]
}
sid=aaa111; roll="$CODEX_SESSIONS_DIR/2026/09/06/rollout-$sid.jsonl"
printf '%s\n' '{"type":"session_meta","payload":{"id":"aaa111","cwd":"/same"}}' 'not json' '{"type":"token_usage_record","timestamp":"2026-09-06T10:00:00Z","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":500},"model":"m1","model_provider":"p1"}}' '{"type":"incomplete"}' >"$roll"
printf '%s\n' '{"type":"session_meta","payload":{"id":"wrong"}}' >"$TMP/rollout-bbb222.jsonl"
assert_eq "$(rollout_for_session "$sid")" "$roll" 'native ID selects exact rollout'
assert_eq "$(rollout_for_session bbb222 || true)" '' 'wrong rollout identity is rejected'

# UUIDv7 fast path test: historical session from May 2026 resolved without scanning
uuid7="019e0779-180e-7ec2-9d3c-e18de4536265"
mkdir -p "$CODEX_SESSIONS_DIR/2026/05/08"
roll7="$CODEX_SESSIONS_DIR/2026/05/08/rollout-$uuid7.jsonl"
printf '%s\n' "{\"type\":\"session_meta\",\"payload\":{\"id\":\"$uuid7\"}}" >"$roll7"
assert_eq "$(rollout_for_session "$uuid7")" "$roll7" 'UUIDv7 timestamp selects exact historical rollout'

# Revert keeps the thread ID but switches to a new immutable rollout. The
# superseded branch may contain newer usage than the retained prefix.
branch_old="$CODEX_SESSIONS_DIR/2026/05/08/rollout-branch.jsonl"
branch_new="$CODEX_SESSIONS_DIR/2026/09/06/rollout-branch_segment.jsonl"
printf '%s\n' '{"type":"session_meta","payload":{"id":"branch"}}' '{"type":"token_usage_record","timestamp":"2026-09-06T10:10:00Z","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":500}}}' >"$branch_old"
printf '%s\n' '{"type":"session_meta","payload":{"id":"branch","history_base":{"thread_id":"branch","end_ordinal_exclusive":1}}}' '{"type":"token_usage_record","timestamp":"2026-09-06T10:05:00Z","payload":{"usage":{"input_tokens":2000,"cached_input_tokens":1500}}}' >"$branch_new"
python3 - "$TMP" "$branch_new" <<'PY'
import pathlib, sqlite3, sys
db = sqlite3.connect(str(pathlib.Path(sys.argv[1]) / 'state_5.sqlite'))
db.execute('CREATE TABLE threads (id TEXT PRIMARY KEY, rollout_path TEXT)')
db.execute('INSERT INTO threads VALUES (?, ?)', ('branch', sys.argv[2]))
db.commit()
db.close()
PY
assert_cmd '[[ "$(rollout_for_session branch)" -ef "$branch_new" ]]' 'Codex database selects current branch even when discarded usage is newer'
assert_eq "$(codex_usage branch | cut -f3-5)" $'2026-09-06T10:05:00Z\t2000\t1500' 'current branch usage drives the cache clock'
rm "$TMP/state_5.sqlite"
printf '%s\n' '{"type":"token_usage_record","timestamp":"2026-09-06T10:15:00Z","payload":{"usage":{"input_tokens":3000,"cached_input_tokens":2500}}}' >>"$branch_new"
touch "$branch_old"
assert_eq "$(rollout_for_session branch)" "$branch_new" 'without a database newest valid usage wins across matching files despite old file mtime'
printf '%s\n' '{"type":"session_meta","payload":{"id":"other"}}' '{"type":"token_usage_record","timestamp":"2026-09-06T10:30:00Z","payload":{"usage":{"input_tokens":4000,"cached_input_tokens":3500}}}' >"$CODEX_SESSIONS_DIR/rollout-branch_wrong.jsonl"
printf '%s\n' '{"type":"session_meta","payload":{"id":"branch"}}' '{"type":"token_usage_record","timestamp":' >"$CODEX_SESSIONS_DIR/rollout-branch_partial.jsonl"
assert_eq "$(rollout_for_session branch)" "$branch_new" 'foreign and incomplete matching rollouts do not displace valid usage'
rm "$branch_old" "$branch_new" "$CODEX_SESSIONS_DIR/rollout-branch_wrong.jsonl" "$CODEX_SESSIONS_DIR/rollout-branch_partial.jsonl"

assert_eq "$(latest_usage "$roll" "$sid")" $'2026-09-06T10:00:00Z\t1000\t500\tm1\tp1' 'malformed lines are ignored'

# Codex CLI token_count uses per-request counts, not cumulative session totals.
modern_roll="$CODEX_SESSIONS_DIR/2026/09/06/rollout-modern.jsonl"
cat >"$modern_roll" <<'JSONL'
{"type":"session_meta","payload":{"id":"modern","model_provider":"custom-provider"}}
{"type":"turn_context","payload":{"model":"gpt-current"}}
{"type":"event_msg","timestamp":"2026-09-06T10:03:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100000,"cached_input_tokens":90000},"last_token_usage":{"input_tokens":1000,"cached_input_tokens":400}}}}
{"type":"event_msg","timestamp":"2026-09-06T10:04:00Z","payload":{"type":"token_count","info":null,"rate_limits":{}}}
not json
{"type":"event_msg","payload":
JSONL
assert_eq "$(latest_usage "$modern_roll" modern)" $'2026-09-06T10:03:00Z\t1000\t400\tgpt-current\tcustom-provider' 'Codex token_count reads last usage and ignores quota-only and partial rows'
assert_eq "$(codex_usage modern | cut -f1-10)" $'codex\tmodern\t2026-09-06T10:03:00Z\t1000\t400\t0\t0\t0\tgpt-current\tcustom-provider' 'Codex adapter preserves model/provider column alignment'
printf '%s\n' '{"type":"token_usage_record","timestamp":"2026-09-06T10:05:00Z","payload":{"session_id":"modern","usage":{"input_tokens":2000,"cached_input_tokens":1600}}}' >>"$modern_roll"
assert_eq "$(latest_usage "$modern_roll" modern)" $'2026-09-06T10:05:00Z\t2000\t1600\tgpt-current\tcustom-provider' 'newer token_usage_record wins and inherits rollout metadata'
printf '%s\n' '{"type":"turn_context","payload":{"model":"next-model"}}' >>"$modern_roll"
assert_eq "$(latest_usage "$modern_roll" modern | cut -f4)" gpt-current 'later turn context does not relabel previous usage'
printf '%s\n' '{"type":"event_msg","timestamp":"2026-09-06T10:06:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":3000,"cached_input_tokens":0}}}}' >>"$modern_roll"
assert_eq "$(latest_usage "$modern_roll" modern)" $'2026-09-06T10:06:00Z\t3000\t0\tnext-model\tcustom-provider' 'newer token_count wins including a real zero-cache request'
printf '%s\n' '{"type":"token_usage_record","timestamp":"2026-09-06T10:07:00Z","payload":{"session_id":"other","usage":{"input_tokens":4000,"cached_input_tokens":3500}}}' '{"type":"event_msg","timestamp":"2026-09-06T10:08:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":4000,"cached_input_tokens":-1}}}}' '{"type":"event_msg","timestamp":"2026-09-06T10:09:00Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":4000,"cached_input_tokens":3500}}}}' >>"$modern_roll"
assert_eq "$(latest_usage "$modern_roll" modern | cut -f1-3)" $'2026-09-06T10:06:00Z\t3000\t0' 'foreign session, invalid counts, and cumulative-only rows are ignored'
bare_roll="$TMP/bare-codex.jsonl"
printf '%s\n' '{"type":"token_usage_record","timestamp":"2026-09-06T10:00:00Z","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":500}}}' >"$bare_roll"
assert_eq "$(latest_usage "$bare_roll" bare)" $'2026-09-06T10:00:00Z\t1000\t500\tcodex\topenai' 'missing model/provider use nonempty defaults before TSV parsing'

compacted_roll="$CODEX_SESSIONS_DIR/2026/09/06/rollout-compacted.jsonl"
cat >"$compacted_roll" <<'JSONL'
{"type":"session_meta","payload":{"id":"compacted"}}
{"type":"event_msg","timestamp":"2026-09-06T10:00:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":231896,"cached_input_tokens":13312,"total_tokens":231901}}}}
{"type":"compacted","timestamp":"2026-09-06T10:30:00Z","payload":{}}
{"type":"event_msg","timestamp":"2026-09-06T10:30:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"total_tokens":25411}}}}
JSONL
assert_eq "$(latest_usage "$compacted_roll" compacted | cut -f1-3)" $'2026-09-06T10:00:00Z\t231896\t13312' 'compaction preserves the actual request counters and timestamp'
compacted_display=$(HERDR_PLUGIN_STATE_DIR="$TMP/compacted-state" HERDR_PLUGIN_CONFIG_DIR="$TMP/compacted-config" bash -c '
  source "$1/lib/core.sh"; source "$1/lib/codex.sh"; source "$1/lib/cache.sh"
  mkdir -p "$STATE_DIR" "$CONFIG_DIR"
  report_pane() { printf "%s|%s" "$7" "$8"; }
  clear_pane() { printf "cleared"; }
  update_pane compacted-pane codex compacted
' _ "$ROOT")
assert_eq "$compacted_display" '⇣13.3k|unknown' 'fresh state after compaction restores last-request cache reads without a false miss'
printf '%s\n' '{"type":"token_usage_record","timestamp":"2026-09-06T10:31:00Z","payload":{"usage":{"input_tokens":0,"cached_input_tokens":0}}}' >>"$compacted_roll"
assert_eq "$(latest_usage "$compacted_roll" compacted | cut -f1-3)" $'2026-09-06T10:00:00Z\t231896\t13312' 'legacy zero-token reports also preserve last-request usage'
printf '%s\n' '{"type":"event_msg","timestamp":"2026-09-06T10:40:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":25411,"cached_input_tokens":0}}}}' >>"$compacted_roll"
assert_eq "$(latest_usage "$compacted_roll" compacted | cut -f1-3)" $'2026-09-06T10:40:00Z\t25411\t0' 'a real request with no cache reads still replaces pre-compaction usage'
printf '%s\n' '{"type":"event_msg","timestamp":"2026-09-06T10:41:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"total_tokens":12000}}}}' >>"$compacted_roll"
assert_eq "$(latest_usage "$compacted_roll" compacted | cut -f1-3)" $'2026-09-06T10:40:00Z\t25411\t0' 'later compaction does not overwrite the last real cache miss'
context_only_roll="$TMP/context-only.jsonl"
printf '%s\n' '{"type":"event_msg","timestamp":"2026-09-06T10:30:00Z","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":0,"cached_input_tokens":0,"total_tokens":25411}}}}' >"$context_only_roll"
assert_eq "$(latest_usage "$context_only_roll" context-only)" '' 'a context-only report is not evidence of a cache miss'
assert_eq "$(CODEX_HOME="$TMP/custom-home" env -u CODEX_SESSIONS_DIR -u HODEX_SESSIONS_DIR bash -c 'source "$1/lib/core.sh"; printf "%s" "$SESSIONS_DIR"' _ "$ROOT")" "$TMP/custom-home/sessions" 'Codex home overrides the default session directory'

if python3 - "$ROOT" "$TMP" <<'PY'
import json, os, pathlib, runpy, sys, time
module = runpy.run_path(str(pathlib.Path(sys.argv[1]) / 'lib/codex_session.py'))
resolve = module['resolve_session']
assert module['is_codex_process']({'name': 'codex.exe', 'argv0': r'C:\Tools\codex.exe'})
print('ok - Windows Codex executable is recognized for session recovery')
sessions = pathlib.Path(sys.argv[2]) / 'resolver-sessions'
sessions.mkdir()
started = time.time()
process = {'foreground_processes': [{'name': 'codex', 'argv': ['codex'], 'pid': os.getpid()}]}
def fixture(sid, created, **extra):
    payload = {'id': sid, 'cwd': '/same', 'timestamp': created, 'originator': 'codex-tui', 'source': 'vscode', **extra}
    path = sessions / f'rollout-{sid}.jsonl'
    path.write_text(json.dumps({'type': 'session_meta', 'payload': payload}) + '\n')
    return path
fresh = time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(started))
old = '2026-01-01T00:00:00Z'
fixture('root', fresh)
fixture('child', fresh, parent_thread_id='root', source={'subagent': {}}, thread_source='subagent')
assert resolve(sessions, '/same', 'p1', process, [], started) == 'root'
print('ok - missing native ID resolves a fresh root and excludes subagents')
fixture('collision', fresh)
assert resolve(sessions, '/same', 'p1', process, [], started) is None
print('ok - simultaneous same-directory roots are ambiguous')
resume = {'foreground_processes': [{'name': 'codex', 'argv': ['codex', 'resume', 'root', '--yolo']}]}
assert resolve(sessions, '/same', 'p1', resume, [{'agent': 'codex', 'pane_id': 'p2', 'cwd': '/same'}], started) == 'root'
print('ok - explicit resume ID disambiguates same-directory panes')
resume['foreground_processes'][0]['argv'].insert(1, '--no-daemon')
assert resolve(sessions, '/same', 'p1', resume, [{'agent': 'codex', 'pane_id': 'p2', 'cwd': '/same'}], started) == 'root'
print('ok - explicit resume ID survives the no-daemon global flag')
fixture('root', old)
fixture('collision', old)
claimed = [{'agent': 'codex', 'pane_id': 'p2', 'cwd': '/other', 'agent_session': {'kind': 'id', 'value': 'collision'}}]
assert resolve(sessions, '/same', 'p1', process, claimed, started) == 'root'
print('ok - unique active cwd fallback excludes sessions assigned to other panes')
assert resolve(sessions, '/same', 'p1', process, [], started) is None
print('ok - multiple active roots refuse a newest-file guess')
assert resolve(sessions, '/same', 'p1', process, claimed + [{'agent': 'codex', 'pane_id': 'p3', 'cwd': '/same'}], started) is None
print('ok - cwd fallback refuses multiple live panes in the same directory')
assert resolve(sessions, '/same', 'p1', {'foreground_processes': []}, claimed, started) is None
print('ok - missing Codex foreground process cannot select a historical session')
assert resolve(sessions, '/same', 'p1', process, claimed, None) is None
print('ok - missing process launch time cannot select a historical session')
fixture('root', fresh)
resumed = fixture('collision', old)
with resumed.open('a') as handle:
    handle.write(json.dumps({'type': 'token_usage_record', 'timestamp': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(started + 1)), 'payload': {'usage': {'input_tokens': 1000, 'cached_input_tokens': 400}}}) + '\n')
assert resolve(sessions, '/same', 'p1', process, [], started) == 'collision'
print('ok - interactive resume selects the used root instead of an empty bootstrap thread')
other = fixture('other-active', old)
for path, total_in, total_out in [(resumed, 98901000, 241030), (other, 41000, 1800)]:
    with path.open('a') as handle:
        handle.write(json.dumps({'type': 'token_usage_record', 'timestamp': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime(started + 1)), 'payload': {'usage': {'input_tokens': 1000, 'cached_input_tokens': 400}, 'thread_token_usage': {'input_tokens': total_in, 'output_tokens': total_out}}}) + '\n')
title_panes = [{'pane_id': 'p1', 'agent': 'codex', 'cwd': '/same', 'terminal_title_stripped': 'Working | Context 78% used | 98.9M in | 241K out | GPT-current'}]
assert resolve(sessions, '/same', 'p1', process, title_panes, started) == 'collision'
print('ok - pane title totals disambiguate multiple active root rollouts')
with other.open('a') as handle:
    handle.write(json.dumps({'type': 'event_msg', 'timestamp': fresh, 'payload': {'type': 'token_count', 'info': {'total_token_usage': {'input_tokens': 98902000, 'output_tokens': 241000}}}}) + '\n')
assert resolve(sessions, '/same', 'p1', process, title_panes, started) is None
print('ok - indistinguishable rounded title totals remain ambiguous')
assert abs(module['process_started'](os.getpid()) - started) < 5
print('ok - process start time is read from the local process table')
PY
then :; else not_ok 'Codex missing-session resolver fixtures'; fi

assert_eq "$(fmt_tokens 0)" 0 'zero formatting'; assert_eq "$(fmt_tokens 10000)" 10.0k 'thousands formatting'; assert_eq "$(fmt_tokens 2000000)" 2.0M 'millions formatting'
init_state; report_pane() { :; }; clear_pane() { :; }
update_pane paneA "$sid"; d1=$(jq -r .active.deadline "$(state_path paneA)"); update_pane paneA "$sid"; d2=$(jq -r .active.deadline "$(state_path paneA)")
assert_eq "$d1" "$d2" 'cached records do not extend deadline'
mkdir -p "$HERDR_PLUGIN_CONFIG_DIR"
printf '%s\n' '{"codex":{"enabled":false}}' >"$HERDR_PLUGIN_CONFIG_DIR/config.json"
assert_eq "$(config_bool codex enabled true)" false 'per-agent enabled setting is read'
rm -f "$HERDR_PLUGIN_CONFIG_DIR/config.json"
printf '%s\n' '{"type":"session_meta","payload":{"id":"aaa111"}}' '{"type":"token_usage_record","timestamp":"2026-09-06T10:01:00Z","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":0},"model":"m1","model_provider":"p1"}}' >"$roll"
update_pane paneA "$sid"; assert_cmd "jq -e '.active == null' \"$(state_path paneA)\"" 'cold transition sets active null'
assert_cmd "jq -e '.\"p1:m1\" | length == 1' \"$OBSERVATIONS_FILE\"" 'cold transition records observation in shared observations.json'

# Switch to m2/p2 at 10:02:00Z with the one-hour Codex estimate.
printf '%s\n' '{"type":"session_meta","payload":{"id":"aaa111"}}' '{"type":"token_usage_record","timestamp":"2026-09-06T10:02:00Z","payload":{"usage":{"input_tokens":1,"cached_input_tokens":1},"model":"m2","model_provider":"p2"}}' >"$roll"
update_pane paneA "$sid"; assert_cmd "jq -e '.active.model == \"m2\" and .active.provider == \"p2\"' \"$(state_path paneA)\"" 'model/provider are isolated'

# A hit after 45 minutes remains within the default estimate.
printf '%s\n' '{"type":"session_meta","payload":{"id":"aaa111"}}' '{"type":"token_usage_record","timestamp":"2026-09-06T10:47:00Z","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":800},"model":"m2","model_provider":"p2"}}' >"$roll"
update_pane paneA "$sid"
assert_cmd "jq -e '(.\"p2:m2\" // []) | length == 0' \"$OBSERVATIONS_FILE\"" 'a hit within the Codex estimate does not teach a new lifetime'

# Cross-pane sharing: paneB with same model/provider reads from shared observations
record_observation p2 m2 2700
record_observation p2 m2 3300
learned=$(get_learned_ttl p2 m2 1800)
assert_eq "$learned" 3000 'shared observations compute learned TTL across panes'

# Only repeated lower observations shorten Codex's one-hour estimate.
record_observation codex-test codex-model 600
record_observation codex-test codex-model 900
learned=$(get_learned_ttl codex-test codex-model 3600 3600 true)
assert_eq "$learned" 3600 'two lower Codex observations keep the one-hour estimate'
record_observation codex-test codex-model 1200
learned=$(get_learned_ttl codex-test codex-model 3600 3600 true)
assert_eq "$learned" 900 'three lower Codex observations shorten the estimate'
record_observation codex-test codex-long 3900 7200
record_observation codex-test codex-long 4200 7200
record_observation codex-test codex-long 4500 7200
learned=$(get_learned_ttl codex-test codex-long 3600 7200 true)
assert_eq "$learned" 3600 'longer Codex observations do not extend the baseline'

# An upgrade rebases an existing Codex deadline without resetting hit time.
rebase_now=$(date +%s)
rebase_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
codex_usage() { printf 'codex\tsRebase\t%s\t1000\t800\t0\t0\t0\tmRebase\tpRebase\t/same\n' "$rebase_ts"; }
rebase_sig='codex|sRebase|mRebase|pRebase|1000|800|0|0|0'
jq -n --arg sig "$rebase_sig" --argjson now "$rebase_now" '{active:{agent:"codex",session_id:"sRebase",model:"mRebase",provider:"pRebase",signature:$sig,hit_at:$now,deadline:($now+2467),input:1000,read:800,write:0,write5m:0,write1h:0},observations:[]}' >"$(state_path paneRebase)"
update_pane paneRebase codex sRebase
assert_eq "$(jq -r '.active.deadline' "$(state_path paneRebase)")" "$((rebase_now + 3600))" 'upgrade rebases an old Codex estimate from its original hit time'
codex_usage() { return 1; }
jq -n --argjson now "$rebase_now" '{active:{agent:"codex",session_id:"sNoRecord",model:"mRebase",provider:"pRebase",signature:"old",hit_at:$now,deadline:($now+2467),input:1000,read:800,write:0,write5m:0,write1h:0},observations:[]}' >"$(state_path paneRebaseNoRecord)"
update_pane paneRebaseNoRecord codex sNoRecord
assert_eq "$(jq -r '.active.deadline' "$(state_path paneRebaseNoRecord)")" "$((rebase_now + 3600))" 'upgrade rebases cached Codex state when usage is temporarily unavailable'
unset -f codex_usage

# Elapsed estimates retain the last request without asserting cache eviction.
policy_epoch=$(parse_timestamp '2026-10-23T08:00:00Z')
policy_cached=800
codex_usage() { printf 'codex\tpolicy-session\t2026-10-23T08:00:00Z\t1000\t%s\t0\t0\t0\tpolicy-model\topenai\t/same\n' "$policy_cached"; }
report_pane() { policy_state=$8; policy_status=$5; policy_pct=$6; policy_deadline=${10}; }
now=$policy_epoch update_pane panePolicy codex policy-session
assert_eq "$(jq -r '.active.deadline - .active.hit_at' "$(state_path panePolicy)")" 3600 'Codex default estimate lasts one hour'
now=$((policy_epoch + 3600)) update_pane panePolicy codex policy-session
assert_eq "$policy_state" unknown 'elapsed Codex estimate reports unknown instead of cold'
assert_eq "$policy_status" '?' 'unknown Codex cache has no expired snowflake'
assert_eq "$policy_pct" '80%' 'unknown Codex cache preserves the last-request hit percentage'
assert_eq "$policy_deadline" '' 'unknown Codex cache has no active sorting deadline'
codex_usage() { return 1; }
now=$((policy_epoch + 3630)) update_pane panePolicy codex policy-session
assert_eq "$policy_state" unknown 'missing usage after an elapsed estimate stays unknown'
assert_eq "$policy_pct" '80%' 'missing usage preserves historical hit percentage'
codex_usage() { printf 'codex\tpolicy-miss\t2026-10-23T08:00:00Z\t1000\t0\t0\t0\t0\tpolicy-model\topenai\t/same\n'; }
now=$policy_epoch update_pane panePolicyMiss codex policy-miss
assert_eq "$policy_state" cold 'a reported Codex miss still reports cold'
unset -f codex_usage
report_pane() { :; }

# Prefix shift guardrail: cold drop within 20s does not add to observations
printf '%s\n' '{"type":"session_meta","payload":{"id":"aaa111"}}' '{"type":"token_usage_record","timestamp":"2026-09-06T10:47:20Z","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":0},"model":"m2","model_provider":"p2"}}' >"$roll"
update_pane paneA "$sid"
assert_cmd "jq -e '.\"p2:m2\" | length == 2' \"$OBSERVATIONS_FILE\"" 'prefix shift under 60s is ignored by observation guardrail'

printf '%s\n' corrupt >"$(state_path paneB)"; update_pane paneB "$sid"; assert_cmd "jq -e . \"$(state_path paneB)\"" 'corrupt state is rebuilt'

# AGY and Claude adapter fixtures exercise native IDs, recent-tail parsing, and
# independent read/write counters without involving either CLI's status command.
agy_root="$TMP/agy"; claude_root="$TMP/claude"; export AGY_HOME="$agy_root" CLAUDE_CONFIG_DIR="$claude_root"
mkdir -p "$agy_root/antigravity/brain/agy-1/.system_generated/logs" "$claude_root/projects/-same"
agy_file="$agy_root/antigravity/brain/agy-1/.system_generated/logs/transcript.jsonl"
printf '%s\n' '{"conversation_id":"wrong","created_at":"2026-09-06T10:00:00Z","context_window":{"current_usage":{"input_tokens":1,"cache_read_input_tokens":1,"cache_creation_input_tokens":1}},"model":"bad"}' 'partial' '{"conversationId":"agy-1","created_at":"2026-09-06T10:01:00Z","context_window":{"current_usage":{"input_tokens":12000,"cache_read_input_tokens":48900,"cache_creation_input_tokens":3000}},"model":"Gemini 3.8 Flash"}' >"$agy_file"
assert_eq "$(agy_usage agy-1 | cut -f1-10)" $'agy\tagy-1\t2026-09-06T10:01:00Z\t12000\t48900\t3000\t0\t0\tGemini 3.8 Flash\tantigravity' 'AGY transcript maps read/write fields and rejects mismatched IDs'
assert_eq "$(agy_usage missing || true)" '' 'missing AGY transcript is unavailable'
# AGY 1.4 writes uncached input and cache reads at the top level of
# PLANNER_RESPONSE steps, without a nested usage object or a cache-write count.
mkdir -p "$agy_root/antigravity/brain/agy-14/.system_generated/logs"
printf '%s\n' '{"step_index":7,"source":"MODEL","type":"PLANNER_RESPONSE","status":"DONE","created_at":"2026-11-03T11:19:26Z","input_tokens":4604,"cache_read_tokens":74867,"output_tokens":3}' \
  '{"step_index":8,"source":"USER","type":"USER_INPUT","status":"DONE","created_at":"2026-11-03T11:20:00Z"}' >"$agy_root/antigravity/brain/agy-14/.system_generated/logs/transcript.jsonl"
assert_eq "$(agy_usage agy-14 | cut -f1-8)" $'agy\tagy-14\t2026-11-03T11:19:26Z\t4604\t74867\t0\t0\t0' 'AGY 1.4 top-level token counts are read from PLANNER_RESPONSE steps'
agy_cli_root="$TMP/agy-cli"; mkdir -p "$agy_cli_root/brain/agy-cli-1/.system_generated/logs"; export AGY_CLI_HOME="$agy_cli_root"
printf '%s\n' '{"conversation_id":"agy-cli-1","created_at":"2026-09-06T10:03:00Z","context_window":{"current_usage":{"input_tokens":10,"cache_read_input_tokens":4,"cache_creation_input_tokens":2}},"model":"Gemini CLI"}' >"$agy_cli_root/brain/agy-cli-1/.system_generated/logs/transcript.jsonl"
assert_eq "$(agy_transcript_path agy-cli-1)" "$agy_cli_root/brain/agy-cli-1/.system_generated/logs/transcript.jsonl" 'AGY native CLI transcript path is discovered'
claude_file="$claude_root/projects/-same/claude-1.jsonl"
printf '%s\n' '{"sessionId":"claude-1","timestamp":"2026-09-06T10:02:00Z","message":{"usage":{"input_tokens":1000,"cache_read_input_tokens":400,"cache_creation":{"ephemeral_5m_input_tokens":50,"ephemeral_1h_input_tokens":25}},"model":"claude-sonnet"}}' >"$claude_file"
assert_eq "$(claude_usage claude-1 /same | cut -f1-10)" $'claude\tclaude-1\t2026-09-06T10:02:00Z\t1000\t400\t75\t50\t25\tclaude-sonnet\tanthropic' 'Claude transcript maps cache lifetime creation counters'
now=$(date +%s)
mkdir -p "$AGY_STATUSLINE_STATE_DIR"
jq -n --argjson now "$now" '{session_id:"agy-1",observed_at:$now,input_tokens:900,cache_read_tokens:800,cache_creation_tokens:100,model:"Gemini live",provider:"antigravity",deadline:($now+300)}' >"$AGY_STATUSLINE_STATE_DIR/agy-1.json"
jq -n --argjson now "$now" '{session_id:"agy-2",observed_at:$now,input_tokens:700,cache_read_tokens:0,cache_creation_tokens:600,model:"Gemini second",provider:"antigravity",deadline:($now+300)}' >"$AGY_STATUSLINE_STATE_DIR/agy-2.json"
assert_eq "$(agy_usage agy-1 | cut -f1,2,4-10)" $'agy\tagy-1\t900\t800\t100\t0\t0\tGemini live\tantigravity' 'AGY live statusline sidecar takes precedence'
assert_eq "$(agy_usage agy-2 | cut -f1,2,4-10)" $'agy\tagy-2\t700\t0\t600\t0\t0\tGemini second\tantigravity' 'parallel AGY sidecars remain session-isolated'
jq --argjson now "$now" '.observed_at = ($now - 180)' "$AGY_STATUSLINE_STATE_DIR/agy-1.json" >"$AGY_STATUSLINE_STATE_DIR/agy-1.tmp" && mv "$AGY_STATUSLINE_STATE_DIR/agy-1.tmp" "$AGY_STATUSLINE_STATE_DIR/agy-1.json"
assert_eq "$(agy_usage agy-1 | cut -f1,2,4-10)" $'agy\tagy-1\t900\t800\t100\t0\t0\tGemini live\tantigravity' 'AGY hot sidecar survives statusline silence until deadline'
jq -n --argjson now "$now" '{session_id:"agy-1",observed_at:($now-180),input_tokens:900,cache_read_tokens:800,cache_creation_tokens:100,model:"Gemini live",provider:"antigravity",deadline:($now+300)}' >"$AGY_STATUSLINE_STATE_DIR/agy-1.json"
update_pane paneAGY agy agy-1 /same; assert_cmd "jq -e '.active.agent == \"agy\" and .active.session_id == \"agy-1\" and .active.deadline == ($now + 300)' \"$(state_path paneAGY)\"" 'AGY state is isolated by agent and native ID and deadline'
jq --argjson now "$now" '.deadline = ($now - 1)' "$AGY_STATUSLINE_STATE_DIR/agy-1.json" >"$AGY_STATUSLINE_STATE_DIR/agy-1.tmp" && mv "$AGY_STATUSLINE_STATE_DIR/agy-1.tmp" "$AGY_STATUSLINE_STATE_DIR/agy-1.json"
assert_eq "$(agy_usage agy-1 | cut -f1,2,4-10)" $'agy\tagy-1\t12000\t48900\t3000\t0\t0\tGemini 3.8 Flash\tantigravity' 'expired AGY sidecar falls back to transcript data'
update_pane paneClaude claude claude-1 /same; assert_cmd "jq -e '.active.agent == \"claude\" and .active.provider == \"anthropic\"' \"$(state_path paneClaude)\"" 'Claude state is isolated by agent and provider'
mkdir "$STATE_DIR/watcher.lock"; printf '%s\n' 999999 >"$STATE_DIR/watcher.lock/pid"; assert_cmd 'acquire_lock' 'stale lock is recoverable'; cleanup; rm -rf "$STATE_DIR/watcher.lock"
if command -v python3 >/dev/null 2>&1; then
  py=$(python3 - "$roll" <<'PY'
import json,sys
last=''
for line in open(sys.argv[1]):
 try: o=json.loads(line)
 except json.JSONDecodeError: continue
 if o.get('type')=='token_usage_record':
  u=o.get('payload',{}).get('usage',{})
  if isinstance(u.get('input_tokens'),int) and isinstance(u.get('cached_input_tokens'),int): last='\t'.join([o.get('timestamp',''),str(u['input_tokens']),str(u['cached_input_tokens']),o.get('payload',{}).get('model',''),o.get('payload',{}).get('model_provider','')])
print(last)
PY
); assert_eq "$py" "$(latest_usage "$roll" "$sid")" 'Bash and Python fixture outputs agree'; fi

if command -v python3 >/dev/null 2>&1; then
  opencode_db="$TMP/opencode.db"
  python_db="$opencode_db"
  if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
    python_db=$(cygpath -m "$opencode_db")
  fi
  export OPENCODE_DB_PATH="$python_db"
  python3 -c "
import sqlite3
con = sqlite3.connect('$python_db')
cur = con.cursor()
cur.execute('CREATE TABLE session (id text PRIMARY KEY, directory text, time_created integer, time_updated integer, model text, tokens_input integer, tokens_cache_read integer, tokens_cache_write integer)')
cur.execute('CREATE TABLE message (id text PRIMARY KEY, session_id text, time_created integer, time_updated integer, data text)')
cur.execute('INSERT INTO session VALUES (?, ?, ?, ?, ?, ?, ?, ?)', ('oc-1', '/same', 1000, 2000, '{\"id\":\"m1\",\"providerID\":\"p1\"}', 10, 20, 5))
cur.execute('INSERT INTO message VALUES (?, ?, ?, ?, ?)', ('m1', 'oc-1', 1000, 2000, '{\"role\":\"assistant\",\"tokens\":{\"input\":15,\"cache\":{\"read\":45,\"write\":10}},\"modelID\":\"gpt-5\",\"providerID\":\"kiconnect\",\"time\":{\"completed\":1788784328200}}'))
con.commit()
con.close()
"
  assert_eq "$(opencode_usage oc-1 | cut -f1,2,4-10)" $'opencode\toc-1\t15\t45\t10\t0\t0\tgpt-5\tkiconnect' 'OpenCode message maps tokens, model, and provider'
  special_db="$TMP/opencode#query?percent%.db"
  cp "$opencode_db" "$special_db"
  assert_eq "$(opencode_usage oc-1 '' "$special_db" | cut -f1,2,4-10)" $'opencode\toc-1\t15\t45\t10\t0\t0\tgpt-5\tkiconnect' 'OpenCode reads database paths containing #, ?, and %'
  update_pane paneOC opencode oc-1 /same
  assert_cmd "jq -e '.active.agent == \"opencode\" and .active.session_id == \"oc-1\" and .active.model == \"gpt-5\"' \"$(state_path paneOC)\"" 'OpenCode pane state is recorded'

  # Test OpenCode with live WAL mode and genuinely uncheckpointed committed row
  if [[ "$(uname -s)" != MINGW* && "$(uname -s)" != MSYS* ]]; then
    wal_fifo="$TMP/wal_sync"
    mkfifo "$wal_fifo"
    python3 -c "
import sqlite3
con = sqlite3.connect('$python_db')
con.execute('PRAGMA journal_mode=WAL;')
cur = con.cursor()
cur.execute('INSERT INTO session VALUES (?, ?, ?, ?, ?, ?, ?, ?)', ('oc-wal', '/wal', 2000, 3000, '{\"id\":\"m-wal\",\"providerID\":\"p-wal\"}', 50, 100, 20))
cur.execute('INSERT INTO message VALUES (?, ?, ?, ?, ?)', ('m-wal-1', 'oc-wal', 2000, 3000, '{\"role\":\"assistant\",\"tokens\":{\"input\":30,\"cache\":{\"read\":90,\"write\":25}},\"modelID\":\"claude-3-7\",\"providerID\":\"anthropic\",\"time\":{\"completed\":1788784330000}}'))
con.commit()
# Signal commit is done, then block until reader signals us to close
open('$wal_fifo', 'w').write('ready\n')
open('$wal_fifo', 'r').read()
con.close()
" &
    wal_pid=$!
    # Wait for writer to signal commit is done (blocks until FIFO is written)
    read -r _ < "$wal_fifo"
    # Assert WAL file exists (writer still holds connection)
    assert_cmd "[[ -f '${opencode_db}-wal' ]]" 'WAL file exists while writer holds connection'
    assert_eq "$(opencode_usage oc-wal | cut -f1,2,4-10)" $'opencode\toc-wal\t30\t90\t25\t0\t0\tclaude-3-7\tanthropic' 'OpenCode reads committed rows from live WAL database'
    # Release writer
    echo "done" > "$wal_fifo"
    wait "$wal_pid" 2>/dev/null || true
    rm -f "$wal_fifo"
  fi
fi

fake="$TMP/fake-herdr"; reports="$TMP/watcher-reports"; panes="$TMP/panes.json"
# shellcheck disable=SC2016
printf '%s\n' '#!/usr/bin/env bash' 'if [[ "$1 $2" == "pane list" ]]; then cat "$FAKE_PANES"; elif [[ "$1 $2" == "pane process-info" ]]; then cat "${FAKE_PROCESS_INFO:-/dev/null}"; else printf "%s\n" "$*" >>"$FAKE_REPORTS"; fi' >"$fake"; chmod +x "$fake"
printf '%s\n' '{"result":{"panes":[{"pane_id":"p1","agent":"codex","cwd":"/same","agent_session":{"kind":"id","value":"aaa111"}},{"pane_id":"p2","agent":"codex","cwd":"/same","agent_session":{"kind":"id","value":"bbb222"}},{"pane_id":"p3","agent":"agy","cwd":"/same","agent_session":{"kind":"id","value":"agy-missing"}},{"pane_id":"p4","agent":"opencode","cwd":"/same","agent_session":{"kind":"id","value":"oc-1"}}]}}' >"$panes"
FAKE_PANES="$panes" FAKE_REPORTS="$reports" HERDR_BIN_PATH="$fake" WATCH_ONCE=1 bash "$ROOT/watch.sh"
assert_cmd "grep -q 'p1.*cache=' \"$reports\"" 'watcher reports native session pane'
assert_cmd "grep -q 'p1.*cache_status=' \"$reports\"" 'watcher reports granular cache_status'
assert_cmd "grep -q 'p1.*clear-token cache_pct' \"$reports\"" 'cold watcher clears formatted cache percentage'
assert_cmd "grep -q 'p1.*clear-token cache_pct_num' \"$reports\"" 'cold watcher clears numeric cache percentage'
assert_cmd "grep -q 'p1.*cache_tokens=' \"$reports\"" 'watcher reports granular cache_tokens'
assert_cmd "grep -q 'p1.*clear-token cache_deadline' \"$reports\"" 'watcher clears cache_deadline on cold pane'
assert_cmd "grep -q 'p1.*clear-token cache_remaining_secs' \"$reports\"" 'watcher clears cache_remaining_secs on cold pane'
assert_cmd "grep -q 'p2.*clear-token cache' \"$reports\"" 'missing rollout clears second pane'
assert_cmd "grep -q 'p2.*clear-token cache_deadline' \"$reports\"" 'missing rollout clears cache_deadline'
assert_cmd "grep -q 'p2.*clear-token cache_pct_num' \"$reports\"" 'missing rollout clears numeric percentage'
assert_cmd "grep -q 'p3.*cache_state=cold' \"$reports\"" 'missing AGY usage reports cold'
assert_cmd "grep -q 'p3.*clear-token cache_deadline' \"$reports\"" 'missing AGY usage clears cache_deadline'
assert_cmd "grep -q 'p4.*agent opencode.*cache=' \"$reports\"" 'watcher reports OpenCode session pane'
FAKE_REPORTS="$reports" HERDR_BIN_PATH="$fake" HERDR_PLUGIN_ROOT="$ROOT" bash -c \
  'source "$1/lib/core.sh"; report_pane paneNumeric codex "~12:00 80% ⇣800" 15000 "~12:00" "80%" "⇣800" hot "80% ⇣800" 2000000000 240 80' _ "$ROOT"
assert_cmd "grep -q 'paneNumeric.*cache_pct=80%' \"$reports\" && grep -q 'paneNumeric.*cache_remaining_secs=240' \"$reports\" && grep -q 'paneNumeric.*cache_pct_num=80' \"$reports\"" 'hot watcher reports formatted and numeric cache metadata'
printf '%s\n' '{"result":{"panes":[{"pane_id":"p1","agent":"codex","cwd":"/same","agent_session":{"kind":"id","value":"aaa111"}}]}}' >"$panes"
FAKE_PANES="$panes" FAKE_REPORTS="$reports" HERDR_BIN_PATH="$fake" WATCH_ONCE=1 bash "$ROOT/watch.sh"
assert_cmd "grep -q 'p2.*clear-token cache' \"$reports\"" 'closed pane is cleared'

# A missing native session ID must survive empty TSV fields and keep polling
# before the first token_count arrives, rather than waiting for a focus event.
recovery_process="$TMP/recovery-process.json"
recovery_reports="$TMP/recovery-reports"
recovery_wakes="$TMP/recovery-wakes"
recovery_roll="$CODEX_SESSIONS_DIR/2026/09/06/rollout-recovery.jsonl"
printf '%s\n' '{"result":{"process_info":{"foreground_processes":[{"name":"codex","argv":["codex","resume","recovery"],"pid":1}]}}}' >"$recovery_process"
printf '%s\n' '{"result":{"panes":[{"pane_id":"pRecovery","agent":"codex","cwd":"/same","agent_session":null}]}}' >"$panes"
printf '%s\n' '{"type":"session_meta","payload":{"id":"recovery","model_provider":"openai"}}' >"$recovery_roll"
FAKE_PANES="$panes" FAKE_PROCESS_INFO="$recovery_process" FAKE_REPORTS="$recovery_reports" FAKE_WAKE_FILE="$recovery_wakes" HERDR_BIN_PATH="$fake" HERDR_NO_TIMER='' bash -c \
  'source "$1/watch.sh"; schedule_wake() { printf "%s\n" "$1" >"$FAKE_WAKE_FILE"; }; cancel_timer() { printf "cancel\n" >"$FAKE_WAKE_FILE"; }; watch_main' _ "$ROOT"
assert_eq "$(cat "$recovery_wakes")" 15 'Codex pane with no usage schedules a 15-second refresh'
recovery_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '%s\n' "{\"type\":\"event_msg\",\"timestamp\":\"$recovery_ts\",\"payload\":{\"type\":\"token_count\",\"info\":{\"last_token_usage\":{\"input_tokens\":1000,\"cached_input_tokens\":400}}}}" >>"$recovery_roll"
FAKE_PANES="$panes" FAKE_PROCESS_INFO="$recovery_process" FAKE_REPORTS="$recovery_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"
assert_cmd "grep -q 'pRecovery.*cache_pct=40%' \"$recovery_reports\"" 'missing native ID publishes first token_count cache hit'
assert_cmd "jq -e '.active.session_id == \"recovery\" and .active.read == 400' \"$(state_path pRecovery)\"" 'missing native ID watcher keeps counters attached to the resolved session'
printf '%s\n' '{"result":{"panes":[]}}' >"$panes"
FAKE_PANES="$panes" FAKE_REPORTS="$recovery_reports" FAKE_WAKE_FILE="$recovery_wakes" HERDR_BIN_PATH="$fake" HERDR_NO_TIMER='' bash -c \
  'source "$1/watch.sh"; schedule_wake() { printf "%s\n" "$1" >"$FAKE_WAKE_FILE"; }; cancel_timer() { printf "cancel\n" >"$FAKE_WAKE_FILE"; }; watch_main' _ "$ROOT"
assert_eq "$(cat "$recovery_wakes")" cancel 'closing all Codex panes cancels cold refreshes'

# Windows paths contain backslashes escaped by jq @tsv. A resumed Claude pane
# must resolve its transcript from the decoded cwd and publish cache metadata.
claude_win_cwd='C:\work\claude'
claude_win_config="$TMP/claude-win-config"
claude_win_project=${claude_win_cwd//[^A-Za-z0-9]/-}
mkdir -p "$claude_win_config/projects/$claude_win_project"
claude_win_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '{"sessionId":"win-session","timestamp":"%s","message":{"usage":{"input_tokens":100,"cache_read_input_tokens":400,"cache_creation_input_tokens":20},"model":"claude-sonnet"}}\n' "$claude_win_ts" >"$claude_win_config/projects/$claude_win_project/win-session.jsonl"
jq -n --arg cwd "$claude_win_cwd" '{result:{panes:[{pane_id:"pClaudeWin",agent:"claude",cwd:$cwd,agent_session:null}]}}' >"$panes"
claude_win_process="$TMP/claude-win-process.json"
printf '%s\n' '{"result":{"process_info":{"foreground_processes":[{"name":"claude.exe","argv":["claude.exe","--resume","win-session"]}]}}}' >"$claude_win_process"
claude_win_reports="$TMP/claude-win-reports"
CLAUDE_CONFIG_DIR="$claude_win_config" FAKE_PANES="$panes" FAKE_PROCESS_INFO="$claude_win_process" FAKE_REPORTS="$claude_win_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"
assert_cmd "grep -q 'pClaudeWin.*cache=' \"$claude_win_reports\"" 'Windows Claude cwd resolves and reports cache metadata'
assert_cmd "jq -e '.active.session_id == \"win-session\"' \"$(state_path pClaudeWin)\"" 'Windows Claude cache belongs to the resumed session'

# AGY's statusline can arrive after the agent-detected event. Keep refreshing
# an agent pane with no usage so the new sidecar appears without a focus event.
printf '%s\n' '{"result":{"panes":[{"pane_id":"pAgyRefresh","agent":"agy","cwd":"/same","agent_session":{"kind":"id","value":"agy-refresh"}}]}}' >"$panes"
agy_refresh_reports="$TMP/agy-refresh-reports"
agy_refresh_wakes="$TMP/agy-refresh-wakes"
FAKE_PANES="$panes" FAKE_REPORTS="$agy_refresh_reports" FAKE_WAKE_FILE="$agy_refresh_wakes" HERDR_BIN_PATH="$fake" HERDR_NO_TIMER='' bash -c \
  'source "$1/watch.sh"; schedule_wake() { printf "%s\n" "$1" >"$FAKE_WAKE_FILE"; }; cancel_timer() { printf "cancel\n" >"$FAKE_WAKE_FILE"; }; watch_main' _ "$ROOT"
assert_eq "$(cat "$agy_refresh_wakes")" 15 'AGY pane with no usage schedules a refresh'
agy_refresh_now=$(date +%s)
mkdir -p "$AGY_STATUSLINE_STATE_DIR"
printf '{"session_id":"agy-refresh","observed_at":%s,"deadline":%s,"input_tokens":100,"cache_read_tokens":400,"cache_creation_tokens":20,"model":"agy-model","provider":"antigravity"}\n' "$agy_refresh_now" "$((agy_refresh_now + 600))" >"$AGY_STATUSLINE_STATE_DIR/agy-refresh.json"
FAKE_PANES="$panes" FAKE_REPORTS="$agy_refresh_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"
assert_cmd "grep -q 'pAgyRefresh.*cache_state=hot' \"$agy_refresh_reports\"" 'AGY sidecar appears on the next watcher refresh'

# OpenCode may have no Herdr session ID on Windows. Its database stores
# forward slashes, while Herdr reports backslashes in the pane cwd.
if command -v python3 >/dev/null 2>&1 && [[ -n "${OPENCODE_DB_PATH:-}" ]]; then
open_win_cwd='C:\work\opencode'
open_win_now=$(date +%s)
python3 - "$OPENCODE_DB_PATH" "$open_win_now" <<'PY'
from contextlib import closing
import sqlite3
import sys
with closing(sqlite3.connect(sys.argv[1])) as con:
    con.execute('ALTER TABLE session ADD COLUMN parent_id TEXT')
    con.execute('ALTER TABLE session ADD COLUMN title TEXT')
    con.execute('INSERT INTO session VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, ?)',
                ('oc-no-native', 'C:/work/opencode', int(sys.argv[2]) * 1000,
                 int(sys.argv[2]) * 1000, '{"id":"m","providerID":"p"}',
                 100, 400, 20, 'Greeting'))
    con.commit()
PY
jq -n --arg cwd "$open_win_cwd" '{result:{panes:[{pane_id:"pOpenWin",agent:"opencode",cwd:$cwd,terminal_title_stripped:"OC | Greeting",agent_session:null}]}}' >"$panes"
open_win_process="$TMP/open-win-process.json"
printf '%s\n' '{"result":{"process_info":{"foreground_processes":[{"name":"opencode.exe","argv":["opencode.exe","--session","oc-no-native"]}]}}}' >"$open_win_process"
open_win_reports="$TMP/open-win-reports"
FAKE_PANES="$panes" FAKE_PROCESS_INFO="$open_win_process" FAKE_REPORTS="$open_win_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"
assert_cmd "grep -q 'pOpenWin.*cache_pct=76%' \"$open_win_reports\"" 'Windows OpenCode pane without native ID reports its cache hit rate'
assert_cmd "jq -e '.active.session_id == \"oc-no-native\"' \"$(state_path pOpenWin)\"" 'Windows OpenCode metadata belongs to its resolved session'
fi

# Configurable symbols and expiring threshold tests
init_state
now=$(date +%s)
last_reported=""
last_deadline=""
last_pct=""
last_remaining=""
last_pct_num=""
report_pane() { last_reported="$3"; last_pct="${6:-}"; last_deadline="${10:-}"; last_remaining="${11:-}"; last_pct_num="${12:-}"; }
sig="codex|s1|m|p|1000|800|0|0|0"
codex_usage() { printf 'codex\ts1\t%s\t1000\t800\t0\t0\t0\tm\tp\t/same\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }

# Active pane survives transient missing record until deadline
jq -n --arg sig "agy|agy-survive|m|p|1000|800|0|0|0" --argjson now "$now" '{active:{agent:"agy",session_id:"agy-survive",model:"m",provider:"p",signature:$sig,hit_at:($now-60),deadline:($now+240),input:1000,read:800,write:0,write5m:0,write1h:0},observations:[]}' >"$(state_path paneSurvive)"
update_pane paneSurvive agy agy-survive
assert_cmd '[[ "$(jq -r .active.read "$(state_path paneSurvive)")" == "800" && "$last_reported" == *"800"* ]]' 'active pane preserves token counters on transient missing record'

# Active pane survives transient zero-cache record before deadline without wiping to 0% ⇣0
agy_usage() { printf 'agy\tagy-survive\t%s\t500\t0\t0\t0\t0\tm\tp\t/fake\t0\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }
update_pane paneSurvive agy agy-survive
assert_cmd '[[ "$(jq -r .active.read "$(state_path paneSurvive)")" == "800" && "$last_reported" == *"800"* && "$last_reported" != *"0% ⇣0"* ]]' 'active pane survives transient zero-cache record without wiping'

# Cold transition retains last known token counters instead of dropping to 0% ⇣0
now_expired=$((now + 300))
now=$now_expired update_pane paneSurvive agy agy-survive
assert_cmd '[[ -z "$last_deadline" && "$last_reported" == *"800"* && "$last_reported" != *"0% ⇣0"* ]]' 'cold transition retains token counters instead of dropping to 0% ⇣0'
assert_eq "$last_reported" "❄ ⇣800" 'default cold cache places snowflake immediately before retained token count'
assert_eq "$last_pct" "" 'shared cold formatter clears formatted percentage'
assert_eq "$last_pct_num" "" 'shared cold formatter clears numeric percentage'
assert_eq "$last_remaining" "" 'shared cold formatter clears remaining seconds'

# Subsequent watch pass while pane remains cold still retains token count
now_subsequent=$((now_expired + 30))
now=$now_subsequent update_pane paneSurvive agy agy-survive
assert_eq "$last_reported" "❄ ⇣800" 'subsequent cold watch pass retains token count instead of reverting to bare snowflake'

# Replacement session in same pane clears old session retained tokens
unset -f agy_usage
now=$((now_subsequent + 10)) update_pane paneSurvive agy agy-new-session
assert_eq "$last_reported" "❄" 'new session without cache starts with bare cold symbol without leaking previous session tokens'
assert_cmd '[[ "$(jq -r ".last_known" "$(state_path paneSurvive)")" == "null" ]]' 'replacement session clears old last_known state'

# Percentage-enabled agents also suppress percentages while cold.
codex_usage() { printf 'codex\tsess-cold\t%s\t1000\t0\t0\t0\t0\tm\tp\t/same\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }
jq -n --argjson now "$now" '{active:{agent:"codex",session_id:"sess-cold",model:"m",provider:"p",signature:"old",hit_at:($now-60),deadline:($now-1),input:1000,read:800,write:0,write5m:0,write1h:0},observations:[]}' >"$(state_path paneColdCodex)"
now=$now update_pane paneColdCodex codex sess-cold
assert_eq "$last_reported" "? 80% ⇣800" 'Codex elapsed estimate keeps retained usage with unknown status'
assert_eq "$last_pct" "80%" 'Codex unknown formatter retains last-request percentage'
assert_eq "$last_pct_num" "" 'Codex cold formatter clears numeric percentage'
assert_eq "$last_remaining" "" 'Codex cold formatter clears remaining seconds'
codex_usage() { printf 'codex\ts1\t%s\t1000\t800\t0\t0\t0\tm\tp\t/same\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }

# 1. Hot state: deadline 10 minutes ahead (> 300s)
jq -n --arg sig "$sig" --argjson now "$now" '{active:{agent:"codex",session_id:"s1",model:"m",provider:"p",signature:$sig,hit_at:($now-3000),deadline:($now+600)},observations:[]}' >"$(state_path paneSym)"
update_pane paneSym codex s1
assert_eq "$last_deadline" "$((now+600))" 'active pane passes deadline to report_pane'
if (( last_remaining >= 540 && last_remaining <= 600 )); then ok 'active pane passes remaining seconds to report_pane'; else not_ok 'active pane passes remaining seconds to report_pane'; fi
assert_eq "$last_pct_num" "80" 'active pane passes numeric percentage to report_pane'
assert_cmd "[[ \"$last_reported\" == '~'* && \"$last_reported\" != *'♨️'* ]]" 'hot cache displays clean clock without emoji by default'
assert_cmd "[[ \"$last_reported\" =~ ~[0-9]{2}:[0-9]{2} ]]" 'hot cache clock remains non-bold before threshold (>5m)'

# 2. Expiring state: deadline 4 minutes ahead (<= 300s)
jq -n --arg sig "$sig" --argjson now "$now" '{active:{agent:"codex",session_id:"s1",model:"m",provider:"p",signature:$sig,hit_at:($now-3360),deadline:($now+240)},observations:[]}' >"$(state_path paneSym)"
update_pane paneSym codex s1
assert_cmd "[[ \"$last_reported\" == *'⏰'* ]]" 'expiring cache under 5m displays ⏰ by default'
assert_cmd "[[ \"$last_reported\" =~ (𝟬|𝟭|𝟮|𝟯|𝟰|𝟱|𝟲|𝟳|𝟴|𝟵) ]]" 'expiring cache clock converts to bold digits under threshold (<=5m)'

# 3. Custom config override: custom hot, expiring symbols, and custom bold threshold
mkdir -p "$HERDR_PLUGIN_CONFIG_DIR"
printf '%s\n' '{"hot_symbol":"🔥","expiring_symbol":"⚡","expiring_threshold_seconds":60,"bold_threshold_seconds":60}' >"$HERDR_PLUGIN_CONFIG_DIR/config.json"
update_pane paneSym codex s1
assert_cmd "[[ \"$last_reported\" == *'🔥'* ]]" 'custom hot symbol and threshold are respected'
assert_cmd "[[ \"$last_reported\" =~ [0-9]{2}:[0-9]{2} ]]" 'clock stays non-bold when above custom bold threshold'
now=$(date +%s)
jq -n --arg sig "$sig" --argjson now "$now" '{active:{agent:"codex",session_id:"s1",model:"m",provider:"p",signature:$sig,hit_at:($now-3570),deadline:($now+30)},observations:[]}' >"$(state_path paneSym)"
update_pane paneSym codex s1
assert_cmd "[[ \"$last_reported\" == *'⚡'* ]]" 'custom expiring symbol is respected'
assert_cmd "[[ \"$last_reported\" =~ (𝟬|𝟭|𝟮|𝟯|𝟰|𝟱|𝟲|𝟳|𝟴|𝟵) ]]" 'clock becomes bold when under custom bold threshold'

# 4. Arbitrary user text/emoji/empty symbols
printf '%s\n' '{"hot_symbol":"[HOT]","expiring_symbol":"","cold_symbol":"🧊"}' >"$HERDR_PLUGIN_CONFIG_DIR/config.json"
jq -n --arg sig "$sig" --argjson now "$now" '{active:{agent:"codex",session_id:"s1",model:"m",provider:"p",signature:$sig,hit_at:($now-3000),deadline:($now+600)},observations:[]}' >"$(state_path paneSym)"
update_pane paneSym codex s1
assert_cmd "[[ \"$last_reported\" == *'[HOT]'* ]]" 'arbitrary text or emoji symbols are allowed'
rm -f "$HERDR_PLUGIN_CONFIG_DIR/config.json"

# TTL ceiling guardrail tests
# 1. Observations exceeding ceiling (e.g. 44005s from multi-hour idle) are rejected
record_observation pCeil mCeil 44005 3600
assert_cmd "! jq -e 'has(\"pCeil:mCeil\")' \"$OBSERVATIONS_FILE\"" 'observations exceeding ceiling are rejected by record_observation'

# 2. Corrupted or legacy observations exceeding ceiling in observations.json are filtered by get_learned_ttl
jq '.["pCeil:mCeil"] = [44005, 3000, 3200]' "$OBSERVATIONS_FILE" >"$OBSERVATIONS_FILE.tmp" && mv "$OBSERVATIONS_FILE.tmp" "$OBSERVATIONS_FILE"
learned_clamped=$(get_learned_ttl pCeil mCeil 1800 3600)
assert_eq "$learned_clamped" 3100 'get_learned_ttl filters out legacy observations exceeding ceiling'

# 3. Session isolation: surprise hit does NOT record across different session IDs in the same pane
roll_s2="$CODEX_SESSIONS_DIR/2026/09/06/rollout-s2.jsonl"
printf '%s\n' '{"type":"session_meta","payload":{"id":"s2"}}' '{"type":"token_usage_record","timestamp":"2026-09-06T15:00:00Z","payload":{"usage":{"input_tokens":1000,"cached_input_tokens":800},"model":"mIso","model_provider":"pIso"}}' >"$roll_s2"
jq -n --arg sig "codex|s1|mIso|pIso|1000|800|0|0|0" '{active:{agent:"codex",session_id:"s1",model:"mIso",provider:"pIso",signature:$sig,hit_at:1788690000,deadline:1788691800},observations:[]}' >"$(state_path paneIso)"
update_pane paneIso codex s2
assert_cmd "! jq -e 'has(\"pIso:mIso\")' \"$OBSERVATIONS_FILE\"" 'different session ID does not record surprise hit across sessions'

# 4. Timezone override in fmt_clock
clock_epoch=1788858000 # 2026-09-08 09:00:00 UTC
HERDR_PLUGIN_TIMEZONE="UTC" assert_eq "$(HERDR_PLUGIN_TIMEZONE="UTC" fmt_clock "$clock_epoch")" "09:00" 'fmt_clock formats in UTC with HERDR_PLUGIN_TIMEZONE'
if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
  HERDR_PLUGIN_TIMEZONE="CET-1CEST,M3.5.0,M10.5.0/3" assert_eq "$(HERDR_PLUGIN_TIMEZONE="CET-1CEST,M3.5.0,M10.5.0/3" fmt_clock "$clock_epoch")" "11:00" 'fmt_clock formats in CEST (+2) with HERDR_PLUGIN_TIMEZONE'
else
  HERDR_PLUGIN_TIMEZONE="Europe/Berlin" assert_eq "$(HERDR_PLUGIN_TIMEZONE="Europe/Berlin" fmt_clock "$clock_epoch")" "11:00" 'fmt_clock formats in CEST (+2) with HERDR_PLUGIN_TIMEZONE'
fi
printf '%s\n' '{"timezone":"UTC"}' >"$HERDR_PLUGIN_CONFIG_DIR/config.json"
assert_eq "$(fmt_clock "$clock_epoch")" "09:00" 'fmt_clock respects timezone from config.json'
assert_eq "$(to_bold_digits "09:00")" "𝟬𝟵:𝟬𝟬" 'to_bold_digits converts ascii numbers to mathematical sans-serif bold glyphs'
rm -f "$HERDR_PLUGIN_CONFIG_DIR/config.json"
# 5. Timer scheduling and cancellation
schedule_wake 100
assert_cmd "[[ -s \"$TIMER_PID_FILE\" ]]" 'schedule_wake records timer PID'
tpid=$(cat "$TIMER_PID_FILE")
assert_cmd "pid_is_live \"$tpid\"" 'scheduled timer process is running'
schedule_wake 100
replacement_tpid=$(cat "$TIMER_PID_FILE")
assert_cmd "[[ \"$tpid\" != \"$replacement_tpid\" ]] && ! pid_is_live \"$tpid\" && pid_is_live \"$replacement_tpid\"" 'rescheduling retains at most one live timer'
cancel_timer
assert_cmd "[[ ! -f \"$TIMER_PID_FILE\" ]]" 'cancel_timer removes PID file'
assert_cmd "! pid_is_live \"$replacement_tpid\"" 'cancel_timer stops the scheduled process'
# 6. Declarative view sort mode cycling and persistence
source "$ROOT/lib/view.sh"
last_rpc_method=""
last_rpc_params=""
herdr_view_rpc() { last_rpc_method="$1"; last_rpc_params="$2"; }

rm -f "$SORT_STATE_FILE"
assert_eq "$(get_sort_mode)" "native" 'default sort mode is native'
set_sort_mode "expiry"
assert_eq "$(get_sort_mode)" "expiry" 'set_sort_mode updates sort_mode.json'
assert_eq "$last_rpc_method" "agent.view.set" 'set_sort_mode expiry issues agent.view.set'
if [[ "$last_rpc_params" == *'"label": "expiry"'* ]]; then ok 'set_sort_mode expiry passes expiry label'; else not_ok 'set_sort_mode expiry passes expiry label'; fi

# Toggle tests: expiry <-> native
toggle_sort_mode >/dev/null
assert_eq "$(get_sort_mode)" "native" 'toggle from expiry yields native'
assert_eq "$last_rpc_method" "agent.view.clear" 'native mode clears agent view'

toggle_sort_mode >/dev/null
assert_eq "$(get_sort_mode)" "expiry" 'toggle from native yields expiry'
assert_eq "$last_rpc_method" "agent.view.set" 'expiry mode issues agent.view.set'
if [[ "$last_rpc_params" == *'"label": "expiry"'* ]]; then ok 'expiry mode passes expiry label'; else not_ok 'expiry mode passes expiry label'; fi

# 7. AGY statusline capture wrapper tests
cap_dir="$TMP/agy-capture-test"
export AGY_STATUSLINE_STATE_DIR="$cap_dir"
mkdir -p "$cap_dir"

# Valid payload
valid_payload='{"conversation_id":"cap-safe-1","model":{"display_name":"Gemini 3.8 Flash"},"context_window":{"current_usage":{"input_tokens":1000,"cache_read_input_tokens":400,"cache_creation_input_tokens":200}}}'
bash "$ROOT/scripts/agy-statusline-capture.sh" <<<"$valid_payload" >/dev/null
assert_cmd "[[ -s \"$cap_dir/cap-safe-1.json\" ]]" 'statusline wrapper creates state for valid payload'
assert_cmd "jq -e '.input_tokens == 1000 and .cache_read_tokens == 400 and .cache_creation_tokens == 200' \"$cap_dir/cap-safe-1.json\"" 'statusline wrapper stores correct token counters'

# Command injection payload attempt
rm -f "$TMP/injected_marker"
inject_payload='{"conversation_id":"cap-inject","model":"Gemini","context_window":{"current_usage":{"input_tokens":"100; touch '"$TMP"'/injected_marker;","cache_read_input_tokens":50,"cache_creation_input_tokens":10}}}'
bash "$ROOT/scripts/agy-statusline-capture.sh" <<<"$inject_payload" >/dev/null 2>&1 || true
assert_cmd "[[ ! -f \"$TMP/injected_marker\" ]]" 'statusline wrapper prevents command injection from token counters'
assert_cmd "[[ ! -e \"$cap_dir/cap-inject.json\" ]]" 'statusline wrapper rejects a non-numeric counter'
negative_payload='{"conversation_id":"cap-negative","model":"Gemini","context_window":{"current_usage":{"input_tokens":10,"cache_read_input_tokens":-1,"cache_creation_input_tokens":2}}}'
bash "$ROOT/scripts/agy-statusline-capture.sh" <<<"$negative_payload" >/dev/null 2>&1 || true
assert_cmd "[[ ! -e \"$cap_dir/cap-negative.json\" ]]" 'statusline wrapper rejects a negative counter'
fraction_payload='{"conversation_id":"cap-fraction","model":"Gemini","context_window":{"current_usage":{"input_tokens":10,"cache_read_input_tokens":1.5,"cache_creation_input_tokens":2}}}'
bash "$ROOT/scripts/agy-statusline-capture.sh" <<<"$fraction_payload" >/dev/null 2>&1 || true
assert_cmd "[[ ! -e \"$cap_dir/cap-fraction.json\" ]]" 'statusline wrapper rejects a fractional counter'

# Pass-through to real statusline
real_statusline="$TMP/fake_real_statusline.sh"
printf '%s\n' '#!/usr/bin/env bash' 'printf "PASSED:%s" "$(< /dev/stdin)"' >"$real_statusline"
chmod +x "$real_statusline"
out=$(AGY_STATUSLINE_SCRIPT="$real_statusline" bash "$ROOT/scripts/agy-statusline-capture.sh" <<<"HELLO_PAYLOAD")
assert_eq "$out" "PASSED:HELLO_PAYLOAD" 'statusline wrapper passes through to original script'

# Empty model strings survive structured parsing; an empty session creates no sidecar.
empty_model_payload='{"conversation_id":"cap-empty-model","model":"","context_window":{"current_usage":{"input_tokens":10,"cache_read_input_tokens":5,"cache_creation_input_tokens":0}}}'
bash "$ROOT/scripts/agy-statusline-capture.sh" <<<"$empty_model_payload" >/dev/null
assert_cmd "jq -e '.session_id == \"cap-empty-model\" and .model == \"\"' \"$cap_dir/cap-empty-model.json\"" 'statusline wrapper preserves an empty model string'
before_empty_session=$(find "$cap_dir" -type f | wc -l | tr -d ' ')
empty_session_payload='{"conversation_id":"","model":"Gemini","context_window":{"current_usage":{"input_tokens":10,"cache_read_input_tokens":5,"cache_creation_input_tokens":0}}}'
bash "$ROOT/scripts/agy-statusline-capture.sh" <<<"$empty_session_payload" >/dev/null
after_empty_session=$(find "$cap_dir" -type f | wc -l | tr -d ' ')
assert_eq "$after_empty_session" "$before_empty_session" 'statusline wrapper preserves and rejects an empty session identity'

# Installer preserves existing statuslines, is idempotent, and fails closed.
install_dir="$TMP/agy-install-regular"
mkdir -p "$install_dir"
printf '%s\n' 'ORIGINAL_STATUSLINE' >"$install_dir/statusline.sh"
AGY_CLI_CONFIG_DIR="$install_dir" bash "$ROOT/scripts/install-agy-statusline.sh" "$ROOT" >/dev/null
assert_cmd "[[ -L \"$install_dir/statusline.sh\" || -f \"$install_dir/statusline.sh\" ]] && grep -qx ORIGINAL_STATUSLINE \"$install_dir/statusline.real.sh\"" 'installer preserves a regular statusline as statusline.real.sh'
AGY_CLI_CONFIG_DIR="$install_dir" bash "$ROOT/scripts/install-agy-statusline.sh" "$ROOT" >/dev/null
assert_cmd "[[ -L \"$install_dir/statusline.sh\" || -f \"$install_dir/statusline.sh\" ]] && grep -qx ORIGINAL_STATUSLINE \"$install_dir/statusline.real.sh\"" 'installer reinstall is idempotent'
if AGY_CLI_CONFIG_DIR="$TMP/relative-install" bash "$ROOT/scripts/install-agy-statusline.sh" relative/path >/dev/null 2>&1; then
  not_ok 'installer rejects a relative clone path'
else
  ok 'installer rejects a relative clone path'
fi

install_symlink_dir="$TMP/agy-install-symlink"
mkdir -p "$install_symlink_dir"
printf '%s\n' 'LINK_TARGET' >"$install_symlink_dir/original.sh"
ln -s "$install_symlink_dir/original.sh" "$install_symlink_dir/statusline.sh"
if [[ -L "$install_symlink_dir/statusline.sh" ]]; then
  AGY_CLI_CONFIG_DIR="$install_symlink_dir" bash "$ROOT/scripts/install-agy-statusline.sh" "$ROOT" >/dev/null
  preserved_target=$(readlink "$install_symlink_dir/statusline.real.sh")
  assert_cmd "[[ -L \"$install_symlink_dir/statusline.real.sh\" && \"$preserved_target\" == \"$install_symlink_dir/original.sh\" ]]" 'installer preserves an existing statusline symlink'
fi

install_backup_dir="$TMP/agy-install-backup"
mkdir -p "$install_backup_dir"
printf '%s\n' 'CURRENT' >"$install_backup_dir/statusline.sh"
printf '%s\n' 'BACKUP' >"$install_backup_dir/statusline.real.sh"
if AGY_CLI_CONFIG_DIR="$install_backup_dir" bash "$ROOT/scripts/install-agy-statusline.sh" "$ROOT" >/dev/null 2>&1; then
  not_ok 'installer refuses an existing backup'
else
  ok 'installer refuses an existing backup'
fi
assert_cmd "grep -qx CURRENT \"$install_backup_dir/statusline.sh\" && grep -qx BACKUP \"$install_backup_dir/statusline.real.sh\"" 'backup refusal leaves both files unchanged'

# 8. Stale cache regression: session A -> session B in same focused pane
init_state
now=$(date +%s)
last_reported="" last_deadline=""
report_pane() { last_reported="$3"; last_deadline="${10:-}"; }
clear_pane() { last_reported="CLEARED"; last_deadline=""; }

# Session A has hot cache state in paneRestart
sig_a="codex|sess-A|m1|p1|1000|800|0|0|0"
jq -n --arg sig "$sig_a" --argjson now "$now" \
  '{active:{agent:"codex",session_id:"sess-A",model:"m1",provider:"p1",signature:$sig,hit_at:($now-60),deadline:($now+240),input:1000,read:800,write:0,write5m:0,write1h:0},observations:[]}' \
  >"$(state_path paneRestart)"

# Session B starts — same pane, same agent, different session_id, no usage yet
codex_usage() { return 1; }
update_pane paneRestart codex sess-B
assert_cmd '[[ "$(jq -r ".active" "$(state_path paneRestart)")" == "null" ]]' \
  'stale cache: session A state cleared when session B has no usage'

# Session B produces its first usage
codex_usage() { printf 'codex\tsess-B\t%s\t500\t300\t0\t0\t0\tm2\tp2\t/same\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; }
update_pane paneRestart codex sess-B
assert_cmd '[[ "$(jq -r ".active.session_id" "$(state_path paneRestart)")" == "sess-B" ]]' \
  'stale cache: session B metrics appear after first usage'
assert_cmd '[[ "$(jq -r ".active.read" "$(state_path paneRestart)")" == "300" ]]' \
  'stale cache: session B counters are correct'
unset -f codex_usage

# 9. Complete same-pane restart through watch_main. Timer lifecycle is tested
# above in-process so child reaping is deterministic on both Linux and macOS.
# Restore the production adapter after the preceding stale-state test replaced it.
# shellcheck source=../lib/codex.sh
. "$ROOT/lib/codex.sh"
rm -rf "$LOCK_DIR"
restart_reports="$TMP/restart-reports"
restart_panes="$TMP/restart-panes.json"
restart_a="$CODEX_SESSIONS_DIR/2026/09/06/rollout-restart-A.jsonl"
restart_b="$CODEX_SESSIONS_DIR/2026/09/06/rollout-restart-B.jsonl"
restart_ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '%s\n' '{"type":"session_meta","payload":{"id":"restart-A","cwd":"/same"}}' "{\"type\":\"token_usage_record\",\"timestamp\":\"$restart_ts\",\"payload\":{\"usage\":{\"input_tokens\":1000,\"cached_input_tokens\":800},\"model\":\"model-A\",\"model_provider\":\"provider-A\"}}" >"$restart_a"
rm -f "$ROLLOUT_INDEX"
printf '%s\n' '{"result":{"panes":[{"pane_id":"paneRestartWatch","agent":"codex","cwd":"/same","agent_session":{"kind":"id","value":"restart-A"}}]}}' >"$restart_panes"
rm -rf "$LOCK_DIR"
FAKE_PANES="$restart_panes" FAKE_REPORTS="$restart_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"

printf '%s\n' '{"result":{"panes":[{"pane_id":"paneRestartWatch","agent":"codex","cwd":"/same","agent_session":null}]}}' >"$restart_panes"
rm -rf "$LOCK_DIR"
FAKE_PANES="$restart_panes" FAKE_REPORTS="$restart_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"
assert_cmd "jq -e '.active == null' \"$(state_path paneRestartWatch)\"" 'watch_main clears session A state when identity disappears'

printf '%s\n' '{"result":{"panes":[{"pane_id":"paneRestartWatch","agent":"codex","cwd":"/same","agent_session":{"kind":"id","value":"restart-B"}}]}}' >"$restart_panes"
rm -rf "$LOCK_DIR"
FAKE_PANES="$restart_panes" FAKE_REPORTS="$restart_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"
assert_cmd "jq -e '.active == null' \"$(state_path paneRestartWatch)\"" 'watch_main keeps replacement session cold before its first record'

printf '%s\n' '{"type":"session_meta","payload":{"id":"restart-B","cwd":"/same"}}' "{\"type\":\"token_usage_record\",\"timestamp\":\"$restart_ts\",\"payload\":{\"usage\":{\"input_tokens\":500,\"cached_input_tokens\":300},\"model\":\"model-B\",\"model_provider\":\"provider-B\"}}" >"$restart_b"
rm -f "$ROLLOUT_INDEX"
FAKE_PANES="$restart_panes" FAKE_REPORTS="$restart_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"
assert_cmd "jq -e '.active.session_id == \"restart-B\" and .active.read == 300 and .active.model == \"model-B\"' \"$(state_path paneRestartWatch)\"" 'watch_main displays only session B data after its first record'
assert_eq "$(next_wake_delay 1 '')" "15" 'active cache rescan delay is capped at 15 seconds'
assert_eq "$(next_wake_delay 1 5)" "5" 'expiration transition preempts the 15-second rescan interval'
assert_eq "$(next_wake_delay 0 5 || true)" "" 'cold caches request no wake delay'
printf '%s\n' '{"result":{"panes":[{"pane_id":"paneRestartWatch","agent":"codex","cwd":"/same","agent_session":null}]}}' >"$restart_panes"
rm -rf "$LOCK_DIR"
FAKE_PANES="$restart_panes" FAKE_REPORTS="$restart_reports" HERDR_BIN_PATH="$fake" bash "$ROOT/watch.sh"
assert_cmd "jq -e '.active == null' \"$(state_path paneRestartWatch)\"" 'watch_main leaves the pane cold after session B disappears'

# 10. Download helper validation and replacement tests.
fixture_sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1"
  else
    sha256sum "$1"
  fi | awk '{print $1}'
}
dummy_bin_dir="$TMP/dummy_bin"
download_dir="$TMP/downloads"
fake_tools="$TMP/fake-download-tools"
mkdir -p "$dummy_bin_dir" "$download_dir" "$fake_tools"
dl_name="agy-usage-darwin-arm64"
dummy_file="$dummy_bin_dir/$dl_name"
# shellcheck disable=SC2016
printf '%s\n' '#!/usr/bin/env bash' 'case "$1" in -s) echo "${FAKE_UNAME_OS:-Darwin}" ;; -m) echo "${FAKE_UNAME_ARCH:-arm64}" ;; *) exit 1 ;; esac' >"$fake_tools/uname"
# shellcheck disable=SC2016
printf '%s\n' '#!/usr/bin/env bash' 'url=""; out=""; while [[ $# -gt 0 ]]; do case "$1" in -o) out=$2; shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac; done; src="$FAKE_DOWNLOADS/${url##*/}"; [[ -f "$src" ]] || exit 22; cp "$src" "$out"' >"$fake_tools/curl"
# shellcheck disable=SC2016
printf '%s\n' '#!/usr/bin/env bash' '[[ "$1" == -b ]] || exit 1; printf "%s\n" "$FAKE_FILE_TYPE"' >"$fake_tools/file"
chmod +x "$fake_tools/uname" "$fake_tools/curl" "$fake_tools/file"

run_download_failure() {
  local label=$1
  printf '%s\n' 'EXISTING_HELPER' >"$dummy_file"
  if PATH="$fake_tools:$PATH" FAKE_DOWNLOADS="$download_dir" FAKE_FILE_TYPE="$FAKE_FILE_TYPE" HERDR_CACHE_BIN_DIR="$dummy_bin_dir" HERDR_CACHE_HELPER_VERSION="0.1.0" bash "$ROOT/scripts/download-helpers.sh" >/dev/null 2>&1; then
    not_ok "$label"
  else
    ok "$label"
  fi
  assert_eq "$(<"$dummy_file")" "EXISTING_HELPER" "$label preserves the old helper"
  assert_cmd "! find \"$dummy_bin_dir\" -maxdepth 1 -name '.*.tmp.*' -o -name '.checksums.tmp.*' | grep -q ." "$label cleans temporary downloads"
}

printf '%s\n' 'NEW_HELPER' >"$download_dir/$dl_name"
FAKE_FILE_TYPE='Mach-O 64-bit executable arm64'
rm -f "$download_dir/checksums.txt"
run_download_failure 'missing checksums fail closed'
printf '%s\n' "bad $dl_name" >"$download_dir/checksums.txt"
run_download_failure 'malformed checksum entry fails closed'
good_sum=$(fixture_sha256 "$download_dir/$dl_name")
printf '%s  %s\n%s  %s\n' "$good_sum" "$dl_name" "$good_sum" "$dl_name" >"$download_dir/checksums.txt"
run_download_failure 'duplicate checksum entries fail closed'
printf '%064d  %s\n' 0 "$dl_name" >"$download_dir/checksums.txt"
run_download_failure 'checksum mismatch fails closed'
printf '%s  %s\n' "$good_sum" "$dl_name" >"$download_dir/checksums.txt"
FAKE_FILE_TYPE='HTML document, ASCII text'
run_download_failure 'wrong executable format fails closed'
FAKE_FILE_TYPE='Mach-O 64-bit executable x86_64'
run_download_failure 'wrong executable architecture fails closed'

FAKE_FILE_TYPE='Mach-O 64-bit executable arm64'
printf '%s\n' 'EXISTING_HELPER' >"$dummy_file"
if PATH="$fake_tools:$PATH" FAKE_DOWNLOADS="$download_dir" FAKE_FILE_TYPE="$FAKE_FILE_TYPE" HERDR_CACHE_BIN_DIR="$dummy_bin_dir" HERDR_CACHE_HELPER_VERSION="0.1.0" bash "$ROOT/scripts/download-helpers.sh" >/dev/null 2>&1; then
  ok 'verified helper replaces the old binary'
else
  not_ok 'verified helper replaces the old binary'
fi
assert_eq "$(<"$dummy_file")" "NEW_HELPER" 'successful verified replacement installs downloaded helper'
if [[ "$(uname -s)" != MINGW* && "$(uname -s)" != MSYS* ]]; then
  assert_cmd "[[ -x \"$dummy_file\" ]]" 'successful verified replacement is executable'
fi
assert_cmd "! find \"$dummy_bin_dir\" -maxdepth 1 -name '.*.tmp.*' -o -name '.checksums.tmp.*' | grep -q ." 'successful replacement cleans temporary downloads'

dl_name="agy-usage-windows-amd64.exe"
dummy_file="$dummy_bin_dir/$dl_name"
printf '%s\n' 'WINDOWS_HELPER' >"$download_dir/$dl_name"
good_sum=$(fixture_sha256 "$download_dir/$dl_name")
printf '%s  %s\n' "$good_sum" "$dl_name" >"$download_dir/checksums.txt"
FAKE_UNAME_OS=MINGW64_NT FAKE_UNAME_ARCH=x86_64
export FAKE_UNAME_OS FAKE_UNAME_ARCH
FAKE_FILE_TYPE='PE32+ executable for MS Windows 10.00 (console), x86-64, 8 sections'
if PATH="$fake_tools:$PATH" FAKE_DOWNLOADS="$download_dir" FAKE_FILE_TYPE="$FAKE_FILE_TYPE" HERDR_CACHE_BIN_DIR="$dummy_bin_dir" HERDR_CACHE_HELPER_VERSION="0.1.0" bash "$ROOT/scripts/download-helpers.sh" >/dev/null 2>&1; then
  ok 'Windows helper downloads and verifies its checksum'
else
  not_ok 'Windows helper downloads and verifies its checksum'
fi
assert_eq "$(<"$dummy_file")" 'WINDOWS_HELPER' 'Windows helper is installed with the .exe name'
FAKE_FILE_TYPE='PE32+ executable for MS Windows 10.00 (console), Aarch64, 8 sections'
run_download_failure 'wrong Windows helper architecture fails closed'
unset FAKE_UNAME_OS FAKE_UNAME_ARCH

# Without file(1), as in a default Termux, the executable header decides.
# The restricted PATH below links tools one by one; Git Bash turns those links
# into copies that cannot find the MSYS runtime DLL, so run this on macOS and
# Linux only. The fallback is the same Bash everywhere and the PE case runs here.
if [[ "$(uname -s)" != MINGW* && "$(uname -s)" != MSYS* ]]; then
nofile_tools="$TMP/nofile-tools"
mkdir -p "$nofile_tools"
cp "$fake_tools/uname" "$fake_tools/curl" "$nofile_tools/"
for tool in bash env tr sed head mkdir dirname rm mv cp chmod awk od cat shasum sha256sum; do
  tool_path=$(command -v "$tool" 2>/dev/null || true)
  [[ -n "$tool_path" && "$tool_path" == /* ]] && ln -sf "$tool_path" "$nofile_tools/$tool"
done
run_nofile_download() {
  printf '%s\n' 'EXISTING_HELPER' >"$dummy_file"
  good_sum=$(fixture_sha256 "$download_dir/$dl_name")
  printf '%s  %s\n' "$good_sum" "$dl_name" >"$download_dir/checksums.txt"
  PATH="$nofile_tools" FAKE_DOWNLOADS="$download_dir" HERDR_CACHE_BIN_DIR="$dummy_bin_dir" \
    HERDR_CACHE_HELPER_VERSION="0.1.0" "$nofile_tools/bash" "$ROOT/scripts/download-helpers.sh" >/dev/null 2>&1
}
elf_header() { # $1: e_machine bytes
  printf '\177ELF\002\001\001\000\000\000\000\000\000\000\000\000\002\000'"$1"
}
FAKE_UNAME_OS=Linux FAKE_UNAME_ARCH=aarch64
export FAKE_UNAME_OS FAKE_UNAME_ARCH
dl_name="agy-usage-linux-arm64"
dummy_file="$dummy_bin_dir/$dl_name"
elf_header '\267\000' >"$download_dir/$dl_name"
if run_nofile_download; then ok 'ELF aarch64 helper installs without file(1)'; else not_ok 'ELF aarch64 helper installs without file(1)'; fi
assert_cmd "cmp -s \"$download_dir/$dl_name\" \"$dummy_file\"" 'ELF helper installed without file(1) is the download'
elf_header '\076\000' >"$download_dir/$dl_name"
if run_nofile_download; then not_ok 'ELF x86-64 helper fails closed on aarch64 without file(1)'; else ok 'ELF x86-64 helper fails closed on aarch64 without file(1)'; fi
assert_eq "$(<"$dummy_file")" "EXISTING_HELPER" 'wrong ELF architecture without file(1) preserves the old helper'
printf '%s\n' '<html>Not Found</html>' >"$download_dir/$dl_name"
if run_nofile_download; then not_ok 'non-executable download fails closed without file(1)'; else ok 'non-executable download fails closed without file(1)'; fi
FAKE_UNAME_OS=Darwin FAKE_UNAME_ARCH=arm64
dl_name="agy-usage-darwin-arm64"
dummy_file="$dummy_bin_dir/$dl_name"
printf '\317\372\355\376\014\000\000\001\000\000\000\000\002\000\000\000' >"$download_dir/$dl_name"
if run_nofile_download; then ok 'Mach-O arm64 helper installs without file(1)'; else not_ok 'Mach-O arm64 helper installs without file(1)'; fi
FAKE_UNAME_OS=MINGW64_NT FAKE_UNAME_ARCH=x86_64
dl_name="agy-usage-windows-amd64.exe"
dummy_file="$dummy_bin_dir/$dl_name"
pe_fixture() { # $1: machine bytes; PE header at 0x40
  printf 'MZ'; head -c 58 /dev/zero; printf '\100\000\000\000'
  printf 'PE\000\000'"$1"; head -c 18 /dev/zero; printf '\013\002'
}
pe_fixture '\144\206' >"$download_dir/$dl_name"
if run_nofile_download; then ok 'PE32+ x86-64 helper installs without file(1)'; else not_ok 'PE32+ x86-64 helper installs without file(1)'; fi
pe_fixture '\144\252' >"$download_dir/$dl_name"
if run_nofile_download; then not_ok 'PE32+ Aarch64 helper fails closed without file(1)'; else ok 'PE32+ Aarch64 helper fails closed without file(1)'; fi
unset FAKE_UNAME_OS FAKE_UNAME_ARCH
fi

# 11. Auto-adaptive display-agent and mobile layout detection
da_reports="$TMP/display-agent-reports"
da_config_dir="$TMP/da-config"
mkdir -p "$da_config_dir"

# Default auto mode on desktop (width > 64) clears display agent
rm -f "$da_reports"
FAKE_REPORTS="$da_reports" HERDR_BIN_PATH="$fake" HERDR_PLUGIN_ROOT="$ROOT" HERDR_CURRENT_WIDTH=120 bash -c \
  'source "$1/lib/core.sh"; report_pane pDesktop codex "❄ ⇣500" 15000' _ "$ROOT"
assert_cmd "grep -q 'pDesktop.*--clear-display-agent' \"$da_reports\"" 'auto mode on desktop clears display-agent'
assert_cmd "! grep -q 'pDesktop.*--display-agent' \"$da_reports\"" 'auto mode on desktop does not inject display-agent'

# Default auto mode on mobile width (<= 64) injects display agent
rm -f "$da_reports"
FAKE_REPORTS="$da_reports" HERDR_BIN_PATH="$fake" HERDR_PLUGIN_ROOT="$ROOT" HERDR_CURRENT_WIDTH=50 bash -c \
  'source "$1/lib/core.sh"; report_pane pMobile codex "❄ ⇣500" 15000' _ "$ROOT"
assert_cmd "grep -q 'pMobile.*--display-agent codex \[❄ ⇣500\]' \"$da_reports\"" 'auto mode on mobile width injects display-agent'

# Termux environment injects display agent regardless of width
rm -f "$da_reports"
FAKE_REPORTS="$da_reports" HERDR_BIN_PATH="$fake" HERDR_PLUGIN_ROOT="$ROOT" HERDR_CURRENT_WIDTH=120 TERMUX_VERSION="0.118.0" bash -c \
  'source "$1/lib/core.sh"; report_pane pTermux codex "❄ ⇣500" 15000' _ "$ROOT"
assert_cmd "grep -q 'pTermux.*--display-agent codex \[❄ ⇣500\]' \"$da_reports\"" 'auto mode under Termux injects display-agent'

# Config override: display_agent = "never" forces clear on mobile
rm -f "$da_reports"
printf '{"display_agent":"never"}\n' >"$da_config_dir/config.json"
FAKE_REPORTS="$da_reports" HERDR_BIN_PATH="$fake" HERDR_PLUGIN_ROOT="$ROOT" HERDR_PLUGIN_CONFIG_DIR="$da_config_dir" HERDR_CURRENT_WIDTH=50 bash -c \
  'source "$1/lib/core.sh"; report_pane pNever codex "❄ ⇣500" 15000' _ "$ROOT"
assert_cmd "grep -q 'pNever.*--clear-display-agent' \"$da_reports\"" 'display_agent=never suppresses display-agent on mobile'

# Config override: display_agent = "always" forces injection on desktop
rm -f "$da_reports"
printf '{"display_agent":"always"}\n' >"$da_config_dir/config.json"
FAKE_REPORTS="$da_reports" HERDR_BIN_PATH="$fake" HERDR_PLUGIN_ROOT="$ROOT" HERDR_PLUGIN_CONFIG_DIR="$da_config_dir" HERDR_CURRENT_WIDTH=120 bash -c \
  'source "$1/lib/core.sh"; report_pane pAlways codex "❄ ⇣500" 15000' _ "$ROOT"
assert_cmd "grep -q 'pAlways.*--display-agent codex \[❄ ⇣500\]' \"$da_reports\"" 'display_agent=always injects display-agent on desktop'

# Snapshot layout area width detection via watch.sh
fake_snapshot="$TMP/fake-herdr-snapshot"
snapshot_panes="$TMP/snapshot-panes.json"
snapshot_reports="$TMP/snapshot-reports"
# shellcheck disable=SC2016
printf '%s\n' '#!/usr/bin/env bash' 'if [[ "$1 $2" == "api snapshot" ]]; then cat "$FAKE_SNAPSHOT"; elif [[ "$1 $2" == "pane list" ]]; then cat "$FAKE_PANES"; else printf "%s\n" "$*" >>"$FAKE_REPORTS"; fi' >"$fake_snapshot"; chmod +x "$fake_snapshot"

# Wide layout snapshot clears display-agent
printf '{"result":{"snapshot":{"panes":[{"pane_id":"pSnapWide","agent":"codex","cwd":"/same","agent_session":{"kind":"id","value":"sWide"}}],"layouts":[{"area":{"width":120,"height":40}}]}}}\n' >"$snapshot_panes"
printf '{"type":"session_meta","payload":{"id":"sWide","cwd":"/same"}}' >"$CODEX_SESSIONS_DIR/2026/09/06/rollout-sWide.jsonl"
rm -f "$snapshot_reports" "$ROLLOUT_INDEX"
rm -rf "$LOCK_DIR"
FAKE_SNAPSHOT="$snapshot_panes" FAKE_REPORTS="$snapshot_reports" HERDR_BIN_PATH="$fake_snapshot" WATCH_ONCE=1 bash "$ROOT/watch.sh"
assert_cmd "grep -q 'pSnapWide.*--clear-display-agent' \"$snapshot_reports\"" 'watch.sh detects wide snapshot layout and clears display-agent'

# Narrow layout snapshot injects display-agent
printf '{"result":{"snapshot":{"panes":[{"pane_id":"pSnapNarrow","agent":"codex","cwd":"/same","agent_session":{"kind":"id","value":"sNarrow"}}],"layouts":[{"area":{"width":50,"height":40}}]}}}\n' >"$snapshot_panes"
ts_narrow=$(date -u +%Y-%m-%dT%H:%M:%SZ)
printf '%s\n%s\n' '{"type":"session_meta","payload":{"id":"sNarrow","cwd":"/same"}}' "{\"type\":\"token_usage_record\",\"timestamp\":\"$ts_narrow\",\"payload\":{\"usage\":{\"input_tokens\":1000,\"cached_input_tokens\":500},\"model\":\"m\",\"model_provider\":\"p\"}}" >"$CODEX_SESSIONS_DIR/2026/09/06/rollout-sNarrow.jsonl"
rm -f "$snapshot_reports" "$ROLLOUT_INDEX"
rm -rf "$LOCK_DIR"
FAKE_SNAPSHOT="$snapshot_panes" FAKE_REPORTS="$snapshot_reports" HERDR_BIN_PATH="$fake_snapshot" WATCH_ONCE=1 bash "$ROOT/watch.sh"
assert_cmd "grep -q 'pSnapNarrow.*--display-agent codex' \"$snapshot_reports\"" 'watch.sh detects narrow snapshot layout and injects display-agent'

# Trailing rerun flag on lock contention
rerun_lock_dir="$STATE_DIR/watcher.lock"
rm -rf "$rerun_lock_dir"
mkdir -p "$rerun_lock_dir"
printf '%s\n' "$$" >"$rerun_lock_dir/pid"
assert_cmd "! acquire_lock" 'acquire_lock returns 1 when lock is held by live process'
assert_cmd "[[ -f \"$rerun_lock_dir/rerun\" ]]" 'contended acquire_lock touches rerun flag'
rm -rf "$rerun_lock_dir"

# Opt-in cache warmers submit only to an idle, unfocused pane with an empty prompt.
warm_state="$TMP/warm-state"
warm_config="$TMP/warm-config"
warm_log="$TMP/warm-prompts"
warm_fake="$TMP/fake-herdr-warm"
mkdir -p "$warm_state" "$warm_config"
cat >"$warm_fake" <<'SH'
#!/usr/bin/env bash
case "$1 $2" in
  "api snapshot")
    printf '{"result":{"snapshot":{"panes":[{"pane_id":"%s","agent":"%s","agent_status":"%s","focused":%s,"cwd":"%s","agent_session":{"kind":"id","value":"%s","path":"%s"}}]}}}\n' "${FAKE_PANE_ID:-pWarm}" "${FAKE_AGENT:-codex}" "${FAKE_STATUS:-idle}" "${FAKE_FOCUSED:-false}" "${FAKE_CWD:-/same}" "${FAKE_SESSION_ID:-warm-session-1}" "${FAKE_SESSION_PATH:-}"
    ;;
  "agent read")
    if [[ -n "${FAKE_PROMPT_LINE:-}" ]]; then printf '%s\n' "$FAKE_PROMPT_LINE"
    elif [[ "${FAKE_AGENT:-codex}" == agy ]]; then printf '>\n'
    elif [[ "${FAKE_AGENT:-codex}" == claude ]]; then printf '❯\n'
    else printf '› Ask Codex to do anything\n'; fi
    ;;
  "agent prompt") printf '%s\n' "$*" >>"$FAKE_PROMPT_LOG" ;;
esac
SH
chmod +x "$warm_fake"
warm_deadline=$(( $(date +%s) + 120 ))
warm_codex_sessions="$warm_state/codex-sessions"
mkdir -p "$warm_codex_sessions"
printf '{"type":"session_meta","payload":{"id":"warm-session-1"}}\n{"type":"event_msg","payload":{"type":"turn_started"}}\n{"type":"event_msg","payload":{"type":"turn_complete"}}\n' >"$warm_codex_sessions/warm-session-1.jsonl"
export CODEX_SESSIONS_DIR="$warm_codex_sessions"
printf '{"active":{"agent":"codex","session_id":"warm-session-1","model":"gpt-test","provider":"openai","signature":"sig","hit_at":%s,"deadline":%s},"last_known":null,"observations":[]}\n' "$((warm_deadline - 1800))" "$warm_deadline" >"$warm_state/state-pWarm.json"
printf '{"codex":{"cache_warmer_sessions":["warm-session-1"],"cache_warmer_max_per_session":2}}\n' >"$warm_config/config.json"
# Herdr App's display-only mode never warms, so it never asks Herdr for a snapshot either.
display_only_calls="$TMP/display-only-herdr-calls"
display_only_fake="$TMP/fake-herdr-display-only"
printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\\n" "$*" >>"$FAKE_CALLS"' >"$display_only_fake"
chmod +x "$display_only_fake"
FAKE_CALLS="$display_only_calls" HERDR_CACHE_DISPLAY_ONLY=1 HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$display_only_fake" bash -c 'source "$1/watch.sh"; maybe_warm_codex pWarm warm-session-1' _ "$ROOT"
assert_cmd "[[ ! -e \"$display_only_calls\" ]]" 'display-only mode skips warming checks for an armed session near expiry'
FAKE_PROMPT_LOG="$warm_log" FAKE_STATUS=working HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_codex pWarm warm-session-1' _ "$ROOT"
assert_cmd "[[ ! -s \"$warm_log\" ]]" 'Codex warmer skips a working parent session, including a subagent wait'
FAKE_PROMPT_LOG="$warm_log" FAKE_FOCUSED=true HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_codex pWarm warm-session-1' _ "$ROOT"
assert_cmd "[[ ! -s \"$warm_log\" ]]" 'Codex warmer skips a focused pane'
FAKE_PROMPT_LOG="$warm_log" FAKE_PROMPT_LINE='› typed user message' HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_codex pWarm warm-session-1' _ "$ROOT"
assert_cmd "[[ ! -s \"$warm_log\" ]]" 'Codex warmer skips a nonempty prompt editor'
FAKE_PROMPT_LOG="$warm_log" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_codex pWarm warm-session-1' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$warm_log\") -eq 1 ]]" 'Codex warmer submits one prompt only when all idle guards pass'
assert_eq "$(cat "$warm_state/codex-warm-count-warm-session-1")" 1 'Codex warmer records its per-session refresh count'
assert_cmd "[[ -e \"$warm_state/codex-warm-marker-warm-session-1\" ]]" 'Codex warmer marks observations affected by synthetic turns'
printf '{"cache_warmer_allow_focused_pane":true,"cache_warmer_allow_nonempty_prompt":true,"codex":{"cache_warmer_sessions":["warm-session-1"],"cache_warmer_max_per_session":2}}\n' >"$warm_config/config.json"
rm -f "$warm_state/codex-warm-epoch-warm-session-1"
FAKE_PROMPT_LOG="$warm_log" FAKE_FOCUSED=true FAKE_PROMPT_LINE='› typed user message' HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_codex pWarm warm-session-1' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$warm_log\") -eq 2 ]]" 'Codex explicit settings allow warming a focused pane with a draft'
printf '%s\n' '{"type":"session_meta","payload":{"id":"warm-session-1"}}' '{"type":"event_msg","payload":{"type":"turn_started"}}' >"$warm_codex_sessions/warm-session-1.jsonl"
assert_eq "$(CODEX_SESSIONS_DIR="$warm_codex_sessions" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; codex_activity_status warm-session-1' _ "$ROOT")" busy 'Codex lifecycle guard detects an unfinished turn'
printf '%s\n' '{"type":"event_msg","payload":{"type":"turn_complete"}}' >>"$warm_codex_sessions/warm-session-1.jsonl"
assert_eq "$(CODEX_SESSIONS_DIR="$warm_codex_sessions" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; codex_activity_status warm-session-1' _ "$ROOT")" idle 'Codex lifecycle guard clears after a completed turn'
printf '%s\n' '{"type":"session_meta","payload":{"id":"warm-session-1"}}' '{"type":"event_msg","payload":{"type":"task_started"}}' >"$warm_codex_sessions/warm-session-1.jsonl"
assert_eq "$(CODEX_SESSIONS_DIR="$warm_codex_sessions" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; codex_activity_status warm-session-1' _ "$ROOT")" busy 'Codex lifecycle guard detects current task_started events'
printf '%s\n' '{"type":"event_msg","payload":{"type":"task_complete"}}' >>"$warm_codex_sessions/warm-session-1.jsonl"
assert_eq "$(CODEX_SESSIONS_DIR="$warm_codex_sessions" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; codex_activity_status warm-session-1' _ "$ROOT")" idle 'Codex lifecycle guard clears after current task_complete events'
printf '{"type":"session_meta","payload":{"id":"no-lifecycle"}}\n' >"$warm_codex_sessions/no-lifecycle.jsonl"
assert_eq "$(CODEX_SESSIONS_DIR="$warm_codex_sessions" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; codex_activity_status no-lifecycle' _ "$ROOT")" unknown 'Codex lifecycle guard fails closed without turn events'
printf '{"codex":{"cache_warmer_sessions":["warm-session-1"],"cache_warmer_max_per_session":0}}\n' >"$warm_config/config.json"
printf '2\n' >"$warm_state/codex-warm-count-warm-session-1"
jq '.active.hit_at += 1 | .active.deadline += 1' "$warm_state/state-pWarm.json" >"$warm_state/state-pWarm.next"
mv "$warm_state/state-pWarm.next" "$warm_state/state-pWarm.json"
FAKE_PROMPT_LOG="$warm_log" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_codex pWarm warm-session-1' _ "$ROOT"
assert_eq "$(cat "$warm_state/codex-warm-count-warm-session-1")" 3 'unlimited Codex warming continues beyond the former two-attempt cap'
warm_observation_marker=$(codex_warm_marker_path warmer-observation-test)
: >"$warm_observation_marker"
record_warmed_observation codex warmer-observation-test warmer-provider warmer-model 900 1800
assert_cmd "! jq -e 'has(\"warmer-provider:warmer-model\")' '$OBSERVATIONS_FILE' >/dev/null 2>&1" 'warmer interval does not enter learned survival observations'
assert_cmd "[[ ! -e \"$warm_observation_marker\" ]]" 'warmer observation marker is consumed at the next survival result'

agy_warm_state="$TMP/agy-warm-state"
agy_warm_config="$TMP/agy-warm-config"
agy_warm_home="$TMP/agy-warm-home"
agy_warm_log="$TMP/agy-warm-prompts"
export AGY_CLI_HOME="$agy_warm_home/antigravity-cli"
mkdir -p "$agy_warm_state" "$agy_warm_config" "$agy_warm_home/antigravity-cli/brain/agy-warm-session/.system_generated/logs"
: >"$agy_warm_home/antigravity-cli/brain/agy-warm-session/.system_generated/logs/transcript.jsonl"
agy_margin_log="$TMP/agy-margin-prompts"
agy_margin_transcript="$agy_warm_home/antigravity-cli/brain/agy-margin-session/.system_generated/logs/transcript.jsonl"
mkdir -p "$(dirname "$agy_margin_transcript")"
: >"$agy_margin_transcript"
agy_margin_deadline=$(( $(date +%s) + 90 ))
printf '{"active":{"agent":"agy","session_id":"agy-margin-session","model":"gemini-test","provider":"google","signature":"sig","hit_at":%s,"deadline":%s},"last_known":null,"observations":[]}\n' "$((agy_margin_deadline - 300))" "$agy_margin_deadline" >"$agy_warm_state/state-pMargin.json"
printf '{"agy":{"cache_warmer_sessions":["agy-margin-session"]}}\n' >"$agy_warm_config/config.json"
FAKE_AGENT=agy FAKE_PANE_ID=pMargin FAKE_SESSION_ID=agy-margin-session FAKE_PROMPT_LOG="$agy_margin_log" AGY_HOME="$agy_warm_home" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pMargin agy-margin-session' _ "$ROOT"
assert_cmd "[[ ! -s \"$agy_margin_log\" ]]" 'AGY default margin waits while more than one minute remains'
agy_margin_deadline=$(( $(date +%s) + 35 ))
jq --argjson deadline "$agy_margin_deadline" --argjson hit "$((agy_margin_deadline - 300))" '.active.deadline=$deadline | .active.hit_at=$hit' "$agy_warm_state/state-pMargin.json" >"$agy_warm_state/state-pMargin.next"
mv "$agy_warm_state/state-pMargin.next" "$agy_warm_state/state-pMargin.json"
FAKE_AGENT=agy FAKE_PANE_ID=pMargin FAKE_SESSION_ID=agy-margin-session FAKE_PROMPT_LOG="$agy_margin_log" AGY_HOME="$agy_warm_home" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pMargin agy-margin-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$agy_margin_log\") -eq 1 ]]" 'AGY default margin allows a warm turn with one minute remaining'
agy_warm_deadline=$(( $(date +%s) + 50 ))
printf '{"active":{"agent":"agy","session_id":"agy-warm-session","model":"gemini-test","provider":"google","signature":"sig","hit_at":%s,"deadline":%s},"last_known":null,"observations":[]}\n' "$((agy_warm_deadline - 1800))" "$agy_warm_deadline" >"$agy_warm_state/state-pWarm.json"
printf '{"agy":{"cache_warmer_sessions":["agy-warm-session"],"cache_warmer_max_per_session":2}}\n' >"$agy_warm_config/config.json"
FAKE_AGENT=agy FAKE_SESSION_ID=agy-warm-session FAKE_STATUS=working FAKE_PROMPT_LOG="$agy_warm_log" AGY_HOME="$agy_warm_home" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pWarm agy-warm-session' _ "$ROOT"
assert_cmd "[[ ! -s \"$agy_warm_log\" ]]" 'AGY warmer skips a working parent session'
FAKE_AGENT=agy FAKE_SESSION_ID=agy-warm-session FAKE_FOCUSED=true FAKE_PROMPT_LOG="$agy_warm_log" AGY_HOME="$agy_warm_home" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pWarm agy-warm-session' _ "$ROOT"
assert_cmd "[[ ! -s \"$agy_warm_log\" ]]" 'AGY warmer skips a focused pane'
FAKE_AGENT=agy FAKE_SESSION_ID=agy-warm-session FAKE_PROMPT_LINE=$'>\n> typed user message' FAKE_PROMPT_LOG="$agy_warm_log" AGY_HOME="$agy_warm_home" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pWarm agy-warm-session' _ "$ROOT"
assert_cmd "[[ ! -s \"$agy_warm_log\" ]]" 'AGY warmer skips a nonempty prompt editor'
FAKE_AGENT=agy FAKE_SESSION_ID=agy-warm-session FAKE_PROMPT_LOG="$agy_warm_log" AGY_HOME="$agy_warm_home" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pWarm agy-warm-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$agy_warm_log\") -eq 1 ]]" 'AGY warmer submits on the standalone empty prompt line'
FAKE_AGENT=agy FAKE_SESSION_ID=agy-warm-session FAKE_PROMPT_LOG="$agy_warm_log" AGY_HOME="$agy_warm_home" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pWarm agy-warm-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$agy_warm_log\") -eq 1 ]]" 'AGY warmer does not repeat within one unchanged cache window'
assert_eq "$(cat "$agy_warm_state/agy-warm-count-agy-warm-session")" 1 'AGY warmer records its per-session attempt count'
printf '{"cache_warmer_allow_focused_pane":true,"cache_warmer_allow_nonempty_prompt":true,"agy":{"cache_warmer_sessions":["agy-warm-session"],"cache_warmer_max_per_session":2}}\n' >"$agy_warm_config/config.json"
rm -f "$agy_warm_state/agy-warm-epoch-agy-warm-session"
FAKE_AGENT=agy FAKE_SESSION_ID=agy-warm-session FAKE_FOCUSED=true FAKE_PROMPT_LINE=$'>\n> typed user message' FAKE_PROMPT_LOG="$agy_warm_log" AGY_HOME="$agy_warm_home" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pWarm agy-warm-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$agy_warm_log\") -eq 2 ]]" 'AGY explicit settings allow warming a focused pane with a draft'
agy_task_root="$TMP/agy-task-home"
export AGY_CLI_HOME="$agy_task_root/antigravity-cli"
agy_task_transcript="$agy_task_root/antigravity-cli/brain/agy-task-session/.system_generated/logs/transcript.jsonl"
mkdir -p "$(dirname "$agy_task_transcript")"
printf '%s\n' "{\"type\":\"GENERIC\",\"content\":\"Task: agy-task-session/task-1\\nStatus: RUNNING\"}" >"$agy_task_transcript"
agy_task_deadline=$(( $(date +%s) + 50 ))
printf '{"active":{"agent":"agy","session_id":"agy-task-session","model":"gemini-test","provider":"google","signature":"sig","hit_at":%s,"deadline":%s},"last_known":null,"observations":[]}\n' "$((agy_task_deadline - 1800))" "$agy_task_deadline" >"$agy_warm_state/state-pTask.json"
printf '{"agy":{"cache_warmer_sessions":["agy-task-session"]}}\n' >"$agy_warm_config/config.json"
agy_task_prompt_count=$(wc -l <"$agy_warm_log")
FAKE_AGENT=agy FAKE_SESSION_ID=agy-task-session FAKE_PROMPT_LOG="$agy_warm_log" AGY_HOME="$agy_task_root" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent agy pTask agy-task-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$agy_warm_log\") -eq $agy_task_prompt_count ]]" 'AGY warmer skips a pane with a running background task despite idle status'
assert_eq "$(AGY_HOME="$agy_task_root" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" bash -c 'source "$1/watch.sh"; agy_activity_status agy-task-session' _ "$ROOT")" busy 'AGY activity guard detects a running delegated task'
printf '%s\n' '{"type":"SYSTEM_MESSAGE","content":"Task id \"agy-task-session/task-1\" finished with result"}' >>"$agy_task_transcript"
assert_cmd "AGY_HOME='$agy_task_root' bash -c 'source \"$ROOT/lib/agy.sh\"; ! agy_has_running_background_task agy-task-session'" 'AGY transcript guard releases the session after the background task finishes'
assert_eq "$(AGY_HOME="$agy_task_root" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" bash -c 'source "$1/watch.sh"; agy_activity_status agy-task-session' _ "$ROOT")" idle 'AGY activity guard clears after task completion'
printf '%s\n' "{\"type\":\"GENERIC\",\"content\":\"Task: agy-task-session/task-2\\nStatus: RUNNING\"}" \
  '{"type":"SYSTEM_MESSAGE","content":"Task id \"agy-task-session/task-2\" was canceled with result:\nTool execution was canceled"}' >>"$agy_task_transcript"
assert_cmd "AGY_HOME='$agy_task_root' bash -c 'source \"$ROOT/lib/agy.sh\"; ! agy_has_running_background_task agy-task-session'" 'AGY transcript guard releases the session after a background task is canceled'
assert_eq "$(AGY_HOME="$agy_task_root" HERDR_PLUGIN_STATE_DIR="$agy_warm_state" HERDR_PLUGIN_CONFIG_DIR="$agy_warm_config" bash -c 'source "$1/watch.sh"; agy_activity_status agy-task-session' _ "$ROOT")" idle 'AGY activity guard clears after a canceled task'
agy_warm_marker=$(warm_marker_path agy agy-observation-test)
: >"$agy_warm_marker"
record_warmed_observation agy agy-observation-test agy-provider agy-model 900 1800
assert_cmd "! jq -e 'has(\"agy-provider:agy-model\")' '$OBSERVATIONS_FILE' >/dev/null 2>&1" 'AGY warmed interval is excluded from learned survival observations'

# Claude warming requires a known cache lifetime and an exactly empty Claude composer.
claude_warm_log="$TMP/claude-warm-prompts"
claude_config="$TMP/claude-config"
claude_transcript="$claude_config/projects/-same/claude-warm-session.jsonl"
mkdir -p "$(dirname "$claude_transcript")"
printf '{"type":"assistant","message":{"content":[{"type":"text","text":"ready"}]}}\n' >"$claude_transcript"
claude_warm_deadline=$(( $(date +%s) + 50 ))
printf '{"active":{"agent":"claude","session_id":"claude-warm-session","model":"claude-test","provider":"anthropic","signature":"sig","hit_at":%s,"deadline":%s,"cache_ttl":300,"write5m":1000},"last_known":null,"observations":[]}' "$((claude_warm_deadline - 300))" "$claude_warm_deadline" >"$warm_state/state-pClaude.json"
printf '{"claude":{"cache_warmer_sessions":["claude-warm-session"]}}\n' >"$warm_config/config.json"
FAKE_AGENT=claude FAKE_PANE_ID=pClaude FAKE_SESSION_ID=claude-warm-session FAKE_PROMPT_LOG="$claude_warm_log" CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent claude pClaude claude-warm-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$claude_warm_log\") -eq 1 ]]" 'Claude warmer submits near expiry with an empty composer'
printf '{"active":{"agent":"claude","session_id":"claude-warm-session","model":"claude-test","provider":"anthropic","signature":"sig2","hit_at":%s,"deadline":%s,"cache_ttl":300},"last_known":null,"observations":[]}' "$((claude_warm_deadline - 301))" "$((claude_warm_deadline + 1))" >"$warm_state/state-pClaudeTyped.json"
FAKE_AGENT=claude FAKE_PANE_ID=pClaudeTyped FAKE_SESSION_ID=claude-warm-session FAKE_PROMPT_LINE=$'❯\n❯ typed message' FAKE_PROMPT_LOG="$claude_warm_log" CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent claude pClaudeTyped claude-warm-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$claude_warm_log\") -eq 1 ]]" 'Claude warmer skips a nonempty composer'
printf '{"cache_warmer_allow_focused_pane":true,"cache_warmer_allow_nonempty_prompt":true,"claude":{"cache_warmer_sessions":["claude-warm-session"],"cache_warmer_max_per_session":2}}\n' >"$warm_config/config.json"
rm -f "$warm_state/claude-warm-epoch-claude-warm-session"
FAKE_AGENT=claude FAKE_PANE_ID=pClaudeTyped FAKE_SESSION_ID=claude-warm-session FAKE_FOCUSED=true FAKE_PROMPT_LINE=$'❯\n❯ typed message' FAKE_PROMPT_LOG="$claude_warm_log" CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent claude pClaudeTyped claude-warm-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$claude_warm_log\") -eq 2 ]]" 'Claude explicit settings allow warming a focused pane with a draft'
printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu-active","name":"Bash","input":{"command":"sleep 3600"}}]}}\n' >"$claude_transcript"
assert_eq "$(CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; claude_activity_status claude-warm-session /same' _ "$ROOT")" busy 'Claude activity guard detects an unfinished tool call'
printf '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-active","content":"done"}]}}\n' >>"$claude_transcript"
assert_eq "$(CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; claude_activity_status claude-warm-session /same' _ "$ROOT")" idle 'Claude activity guard clears after the tool result'
printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu-bg","name":"Bash","input":{"command":"long job","run_in_background":true}}]}}\n{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-bg","content":"Background task ID: job-1"}]}}\n' >"$claude_transcript"
assert_eq "$(CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; claude_activity_status claude-warm-session /same' _ "$ROOT")" unknown 'Claude activity guard fails closed while a background shell task lacks completion'
printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu-poll","name":"BashOutput","input":{"task_id":"job-1"}}]}}\n{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-poll","content":"Task completed with exit code 0"}]}}\n' >>"$claude_transcript"
assert_eq "$(CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; claude_activity_status claude-warm-session /same' _ "$ROOT")" idle 'Claude activity guard clears after observed background task completion'
claude_activity() { CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" bash -c 'source "$1/watch.sh"; claude_activity_status claude-warm-session /same' _ "$ROOT"; }
cat >"$claude_transcript" <<'JSONL'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu-fail","name":"Bash","input":{"command":"false"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-fail","content":"Exit code 1","is_error":true}]},"toolUseResult":"Error: Exit code 1"}
JSONL
assert_eq "$(claude_activity)" idle 'Claude activity guard reads a failed tool call whose toolUseResult is a string'
cat >"$claude_transcript" <<'JSONL'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu-bgid","name":"Bash","input":{"command":"long job","run_in_background":true}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-bgid","content":"Command running in background with ID: bgjob7. Output is being written to: /tmp/bgjob7.output"}]},"toolUseResult":{"stdout":"","stderr":"","backgroundTaskId":"bgjob7"}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-other","content":"<task-notification>\n<task-id>bgjob7</task-id>\n<status>completed</status>\n</task-notification>"}]}}
{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>bgjob7</task-id>\n<tool-use-id>toolu-bgid</tool-use-id>\n<status>running</status>\n</task-notification>"}
JSONL
assert_eq "$(claude_activity)" unknown 'Claude activity guard keeps a background shell task open until a final notification arrives'
cat >>"$claude_transcript" <<'JSONL'
{"type":"queue-operation","operation":"enqueue","content":"<task-notification>\n<task-id>bgjob7</task-id>\n<tool-use-id>toolu-bgid</tool-use-id>\n<status>completed</status>\n<summary>Background command \"long job\" completed (exit code 0)</summary>\n</task-notification>"}
JSONL
assert_eq "$(claude_activity)" idle 'Claude activity guard clears a background shell task from its completion notification'
cat >"$claude_transcript" <<'JSONL'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu-agent","name":"Agent","input":{"description":"review","run_in_background":true}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-agent","content":"Async agent launched"}]},"toolUseResult":{"isAsync":true,"status":"async_launched","agentId":"agent42"}}
JSONL
assert_eq "$(claude_activity)" unknown 'Claude activity guard holds while a background agent runs'
cat >>"$claude_transcript" <<'JSONL'
{"type":"attachment","attachment":{"type":"queued_command","prompt":"<task-notification>\n<task-id>agent42</task-id>\n<tool-use-id>toolu-agent</tool-use-id>\n<status>failed</status>\n</task-notification>"}}
JSONL
assert_eq "$(claude_activity)" idle 'Claude activity guard clears a background agent from a queued notification'
cat >"$claude_transcript" <<'JSONL'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu-fg","name":"Bash","input":{"command":"./sync.sh"}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-fg","content":"index running in background\nbackground task failed max retries"}]},"toolUseResult":{"stdout":"index running in background","stderr":""}}
JSONL
assert_eq "$(claude_activity)" idle 'Claude activity guard ignores foreground output that mentions background work'
cat >"$claude_transcript" <<'JSONL'
{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu-slow","name":"Bash","input":{"command":"make all","timeout":120000}}]}}
{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"toolu-slow","content":"Command did not complete within its 120s timeout and was moved to the background with ID: slow9."}]},"toolUseResult":{"stdout":"","stderr":"","backgroundTaskId":"slow9"}}
JSONL
assert_eq "$(claude_activity)" unknown 'Claude activity guard tracks a timed-out command moved to the background'
cat >"$claude_transcript" <<'JSONL'
{"type":"assistant","message":{"content":[{"type":"text","text":"done"}]}}
{"type":"user","message":{"content":"next question"}}
{"type":"assistant","isApiErrorMessage":true,"error":"rate_limit","message":{"content":[{"type":"text","text":"You've hit your session limit"}]}}
JSONL
assert_eq "$(claude_activity)" unknown 'Claude activity guard skips while the latest reply is a usage-limit rejection'
cat >>"$claude_transcript" <<'JSONL'
{"type":"assistant","message":{"content":[{"type":"text","text":"answer after reset"}]}}
JSONL
assert_eq "$(claude_activity)" idle 'Claude activity guard resumes after a successful reply follows the rejection'
cat >"$claude_transcript" <<'JSONL'
{"type":"assistant","isApiErrorMessage":true,"error":"server_error","message":{"content":[{"type":"text","text":"API Error: Connection lost mid-response."}]}}
JSONL
assert_eq "$(claude_activity)" idle 'Claude activity guard does not block on a transient server error'
printf '{"active":{"agent":"claude","session_id":"claude-unknown-session","hit_at":%s,"deadline":%s},"last_known":null}' "$((claude_warm_deadline - 1800))" "$claude_warm_deadline" >"$warm_state/state-pClaudeUnknown.json"
printf '{"claude":{"cache_warmer_sessions":["claude-unknown-session"]}}\n' >"$warm_config/config.json"
claude_prompt_count=$(wc -l <"$claude_warm_log")
FAKE_AGENT=claude FAKE_PANE_ID=pClaudeUnknown FAKE_SESSION_ID=claude-unknown-session FAKE_PROMPT_LOG="$claude_warm_log" CLAUDE_CONFIG_DIR="$claude_config" HERDR_PLUGIN_STATE_DIR="$warm_state" HERDR_PLUGIN_CONFIG_DIR="$warm_config" HERDR_BIN_PATH="$warm_fake" bash -c 'source "$1/watch.sh"; maybe_warm_agent claude pClaudeUnknown claude-unknown-session' _ "$ROOT"
assert_cmd "[[ \$(wc -l <\"$claude_warm_log\") -eq $claude_prompt_count ]]" 'Claude warmer skips a cache with unknown lifetime'

# The watcher must route active Claude panes into the same opt-in warmer path.
claude_watch_calls="$TMP/claude-watch-warm-calls"
printf '{"result":{"snapshot":{"panes":[{"pane_id":"pWatchClaude","agent":"claude","cwd":"/same","agent_session":{"kind":"id","value":"watch-claude"}}]}}}\n' >"$snapshot_panes"
FAKE_SNAPSHOT="$snapshot_panes" FAKE_REPORTS="$snapshot_reports" FAKE_WARM_CALLS="$claude_watch_calls" HERDR_BIN_PATH="$fake_snapshot" bash -c '
  source "$1/watch.sh"
  update_pane() { ACTIVE_CACHE_COUNT=1; }
  maybe_warm_agent() { printf "%s\n" "$*" >>"$FAKE_WARM_CALLS"; }
  watch_main
' _ "$ROOT"
assert_cmd "grep -qx 'claude pWatchClaude watch-claude' '$claude_watch_calls'" 'watcher routes an active Claude pane to the warmer'

# The keyboard toggle persists the flag, and the normal cache token exposes armed state.
warm_toggle_config="$TMP/warm-toggle-config"
warm_toggle_state="$TMP/warm-toggle-state"
warm_toggle_fake="$TMP/fake-herdr-toggle"
mkdir -p "$warm_toggle_config" "$warm_toggle_state"
printf '{"bold_time":false}\n' >"$warm_toggle_config/config.json"
cat >"$warm_toggle_fake" <<'SH'
#!/usr/bin/env bash
if [[ "$1 $2" == "api snapshot" ]]; then
  printf '{"result":{"snapshot":{"panes":[{"pane_id":"pToggle","agent":"%s","agent_session":{"kind":"id","value":"toggle-session"}}]}}}\n' "${FAKE_TOGGLE_AGENT:-codex}"
elif [[ "$1 $2" == "notification show" ]]; then
  printf '%s\n' "$*" >>"$FAKE_NOTIFICATION_LOG"
fi
SH
chmod +x "$warm_toggle_fake"
warm_notification_log="$TMP/warm-notifications"
FAKE_NOTIFICATION_LOG="$warm_notification_log" HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "jq -e '.codex.cache_warmer_sessions == [\"toggle-session\"] and .bold_time == false' '$warm_toggle_config/config.json' >/dev/null" 'warmer toggle arms focused Codex session and preserves other config'
assert_cmd "grep -Fq 'notification show Cache warming enabled --body codex session will be warmed near its cache deadline. --sound none' '$warm_notification_log'" 'per-session warmer toggle shows a quiet Herdr notification'

HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "jq -e '.codex.cache_warmer_sessions == []' '$warm_toggle_config/config.json' >/dev/null" 'warmer toggle disarms focused Codex session'
FAKE_TOGGLE_AGENT=agy HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "jq -e '.agy.cache_warmer_sessions == [\"toggle-session\"]' '$warm_toggle_config/config.json' >/dev/null" 'warmer toggle arms a focused AGY session'
FAKE_TOGGLE_AGENT=agy HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "jq -e '.agy.cache_warmer_sessions == []' '$warm_toggle_config/config.json' >/dev/null" 'warmer toggle disarms a focused AGY session'
printf '{"codex":{"cache_warmer_sessions":["toggle-session"]},"agy":{"cache_warmer_sessions":[]}}\n' >"$warm_toggle_config/config.json"
FAKE_NOTIFICATION_LOG="$warm_notification_log" HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" global-toggle >/dev/null
assert_cmd "jq -e '.cache_warmer_global_enabled == true' '$warm_toggle_config/config.json' >/dev/null" 'global warmer toggle enables all supported sessions'
assert_cmd "grep -Fq 'notification show Cache warming enabled globally --body All Codex, AGY, and Claude sessions will be warmed near their cache deadlines. --sound none' '$warm_notification_log'" 'global warmer toggle shows a quiet Herdr notification'
assert_cmd "HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session agy future-session'" 'global warmer includes newly opened AGY sessions'
FAKE_TOGGLE_AGENT=agy HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "jq -e '.cache_warmer_global_excluded_sessions.agy == [\"toggle-session\"]' '$warm_toggle_config/config.json' >/dev/null" 'per-session toggle excludes a session during global mode'
FAKE_TOGGLE_AGENT=agy HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session agy toggle-session'" 'per-session toggle restores a session during global mode'
HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" bash "$ROOT/bin/herdr-cache-warm" global-toggle >/dev/null
assert_cmd "jq -e '.cache_warmer_global_enabled == false and .agy.cache_warmer_sessions == [] and .codex.cache_warmer_sessions == [\"toggle-session\"]' '$warm_toggle_config/config.json' >/dev/null" 'global warmer toggle returns to saved per-session settings'

# Per-agent cache_warmer_enabled overrides root cache_warmer_global_enabled.
printf '{"cache_warmer_global_enabled":false,"agy":{"cache_warmer_enabled":true}}\n' >"$warm_toggle_config/config.json"
assert_cmd "HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session agy future-session'" 'per-agent cache_warmer_enabled enables AGY sessions without global mode'
assert_cmd "! HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session codex future-session'" 'per-agent cache_warmer_enabled for AGY leaves Codex disabled'
assert_cmd "! HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session claude future-session'" 'per-agent cache_warmer_enabled for AGY leaves Claude disabled'
FAKE_TOGGLE_AGENT=agy HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "jq -e '.cache_warmer_global_excluded_sessions.agy == [\"toggle-session\"]' '$warm_toggle_config/config.json' >/dev/null" 'per-session toggle excludes an AGY session when agy.cache_warmer_enabled is true'
assert_cmd "! HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session agy toggle-session'" 'excluded AGY session stays disabled while agy.cache_warmer_enabled is true'
FAKE_TOGGLE_AGENT=agy HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session agy toggle-session'" 'per-session toggle restores an AGY session when agy.cache_warmer_enabled is true'
FAKE_TOGGLE_AGENT=codex HERDR_ACTIVE_PANE_ID=pToggle HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_toggle_fake" bash "$ROOT/bin/herdr-cache-warm" toggle >/dev/null
assert_cmd "jq -e '.codex.cache_warmer_sessions == [\"toggle-session\"]' '$warm_toggle_config/config.json' >/dev/null" 'per-session toggle for Codex still uses cache_warmer_sessions when only AGY auto-warms'
printf '{"cache_warmer_global_enabled":true,"claude":{"cache_warmer_enabled":false}}\n' >"$warm_toggle_config/config.json"
assert_cmd "! HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session claude future-session'" 'per-agent cache_warmer_enabled=false excludes Claude from root global warming'
assert_cmd "HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session agy future-session'" 'other agents still follow root global warming when only Claude disables it'
printf '{"cache_warmer_global_enabled":true,"agy":{"cache_warmer_enabled":"yes"}}\n' >"$warm_toggle_config/config.json"
assert_cmd "HERDR_PLUGIN_CONFIG_DIR='$warm_toggle_config' bash -c 'source \"$ROOT/lib/core.sh\"; warmer_enabled_for_session agy future-session'" 'malformed non-boolean per-agent cache_warmer_enabled falls back to root setting'

# A command-palette invocation focuses its own overlay. Resolve a unique agent
# session from the overlay's workspace context, and refuse ambiguous workspaces.
warm_context_fake="$TMP/fake-herdr-warm-context"
cat >"$warm_context_fake" <<'SH'
#!/usr/bin/env bash
if [[ "$1 $2" == "api snapshot" ]]; then
  cat "$FAKE_CONTEXT_SNAPSHOT"
elif [[ "$1 $2" == "notification show" ]]; then
  printf '%s\n' "$*" >>"$FAKE_NOTIFICATION_LOG"
fi
SH
chmod +x "$warm_context_fake"
warm_context_snapshot="$TMP/warm-context-snapshot.json"
printf '{"result":{"snapshot":{"panes":[{"pane_id":"pPalette","workspace_id":"wClaude","agent":null},{"pane_id":"pClaude","workspace_id":"wClaude","agent":"claude","agent_session":{"kind":"id","value":"palette-claude-session"}}]}}}\n' >"$warm_context_snapshot"
printf '{"bold_time":false}\n' >"$warm_toggle_config/config.json"
FAKE_CONTEXT_SNAPSHOT="$warm_context_snapshot" FAKE_NOTIFICATION_LOG="$warm_notification_log" HERDR_PLUGIN_CONTEXT_JSON='{"workspace_id":"wClaude","focused_pane_id":"pPalette"}' HERDR_WORKSPACE_ID=wClaude HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_context_fake" bash "$ROOT/bin/herdr-cache-warm" toggle-context >/dev/null
assert_cmd "jq -e '.claude.cache_warmer_sessions == [\"palette-claude-session\"]' '$warm_toggle_config/config.json' >/dev/null" 'command-palette session action targets the unique agent in its workspace'
printf '{"result":{"snapshot":{"panes":[{"pane_id":"pPalette","workspace_id":"wClaude","agent":null},{"pane_id":"pClaude","workspace_id":"wClaude","agent":"claude","agent_session":{"kind":"id","value":"palette-claude-session"}},{"pane_id":"pCodex","workspace_id":"wClaude","agent":"codex","agent_session":{"kind":"id","value":"palette-codex-session"}}]}}}\n' >"$warm_context_snapshot"
if FAKE_CONTEXT_SNAPSHOT="$warm_context_snapshot" HERDR_PLUGIN_CONTEXT_JSON='{"workspace_id":"wClaude","focused_pane_id":"pPalette"}' HERDR_WORKSPACE_ID=wClaude HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_context_fake" bash "$ROOT/bin/herdr-cache-warm" toggle-context >/dev/null 2>&1; then
  not_ok 'command-palette session action refuses an ambiguous workspace target'
else
  ok 'command-palette session action refuses an ambiguous workspace target'
fi
printf '{"codex":{"cache_warmer_sessions":["armed-session"],"cache_warmer_max_per_session":2}}\n' >"$warm_toggle_config/config.json"
printf '{"active":{"session_id":"armed-session"}}\n' >"$warm_toggle_state/state-pArmed.json"
warm_display_log="$TMP/warm-display-report"
warm_report_fake="$TMP/fake-herdr-report"
printf '%s\n' '#!/usr/bin/env bash' 'printf "%s\\n" "$*" >>"$FAKE_REPORTS"' >"$warm_report_fake"
chmod +x "$warm_report_fake"
FAKE_REPORTS="$warm_display_log" HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_report_fake" bash -c 'source "$1/lib/core.sh"; report_pane pArmed codex "~1:00 99% ⇣1k" 15000 "~1:00" "99%" "⇣1k" hot "99% ⇣1k" 2000000000 60 99' _ "$ROOT"
assert_cmd "grep -Fq 'cache=↻~1:00 99% ⇣1k' '$warm_display_log'" 'armed Codex cache displays the default refresh marker before the timer'
printf '{"cache_warmer_global_enabled":true,"codex":{"cache_warmer_sessions":[]}}\n' >"$warm_toggle_config/config.json"
printf '2\n' >"$warm_toggle_state/codex-warm-count-armed-session"
FAKE_REPORTS="$warm_display_log" HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_report_fake" bash -c 'source "$1/lib/core.sh"; report_pane pArmed codex "~1:00 99% ⇣1k" 15000 "~1:00" "99%" "⇣1k" hot "99% ⇣1k" 2000000000 60 99' _ "$ROOT"
assert_cmd "grep -Fq 'cache=↻~1:00 99% ⇣1k' '$warm_display_log'" 'global warmer marker remains visible after prior capped attempts'
printf '{"cache_warmer_symbol":"⟳","codex":{"cache_warmer_sessions":["armed-session"],"cache_warmer_max_per_session":2}}\n' >"$warm_toggle_config/config.json"
printf '0\n' >"$warm_toggle_state/codex-warm-count-armed-session"
FAKE_REPORTS="$warm_display_log" HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_report_fake" bash -c 'source "$1/lib/core.sh"; report_pane pArmed codex "~1:00 99% ⇣1k" 15000 "~1:00" "99%" "⇣1k" hot "99% ⇣1k" 2000000000 60 99' _ "$ROOT"
assert_cmd "grep -Fq 'cache=⟳~1:00 99% ⇣1k' '$warm_display_log'" 'cache warmer marker is configurable'
printf '{"cache_warmer_symbol":"↻","agy":{"cache_warmer_sessions":["agy-armed-session"],"cache_warmer_max_per_session":2}}\n' >"$warm_toggle_config/config.json"
printf '{"active":{"session_id":"agy-armed-session"}}\n' >"$warm_toggle_state/state-pAgyArmed.json"
FAKE_REPORTS="$warm_display_log" HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_report_fake" bash -c 'source "$1/lib/core.sh"; report_pane pAgyArmed agy "~1:00 99% ⇣1k" 15000 "~1:00" "99%" "⇣1k" hot "99% ⇣1k" 2000000000 60 99' _ "$ROOT"
assert_cmd "grep -Fq 'cache=↻~1:00 99% ⇣1k' '$warm_display_log'" 'armed AGY cache displays the auto-warm marker too'
: >"$warm_display_log"
FAKE_REPORTS="$warm_display_log" HERDR_CACHE_DISPLAY_ONLY=1 HERDR_PLUGIN_CONFIG_DIR="$warm_toggle_config" HERDR_PLUGIN_STATE_DIR="$warm_toggle_state" HERDR_BIN_PATH="$warm_report_fake" bash -c 'source "$1/lib/core.sh"; report_pane pAgyArmed agy "~1:00 99% ⇣1k" 15000 "~1:00" "99%" "⇣1k" hot "99% ⇣1k" 2000000000 60 99' _ "$ROOT"
assert_cmd "grep -Fq 'cache=~1:00 99% ⇣1k' '$warm_display_log'" 'display-only mode shows an armed cache without the warmer marker'

# Herdr App: the shim answers the plugin's herdr calls from herdr-core (`hc`).
app_hc="$TMP/app-hc"; app_state="$TMP/app-state"
cat >"$app_hc" <<'HC'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  "ls --json") [[ -z "${FAKE_HC_LS_FAIL:-}" ]] || exit 1; printf '%s\n' '{"terminals":[
    {"address":"t1","agent":"claude-code","state":"live","cwd":"/shell"},
    {"address":"t2","agent":null,"state":"live","cwd":"/shell"},
    {"address":"t3","agent":"codex","state":"finished","cwd":"/shell"},
    {"address":"vps/t4","agent":"codex","state":"live","cwd":"/remote"}]}' ;;
  "get t1") printf '%s\n' '{"address":"t1","pid":10,"cwd":"/shell","title":"Claude Code",
    "status":{"app":"claude-code","state":"idle"},
    "foreground":{"pid":11,"name":"claude","argv":["claude","--resume","s-1"],"cwd":"/work"}}' ;;
  *) exit 1 ;;
esac
HC
chmod +x "$app_hc"
app_shim() { HC_BIN_PATH="$app_hc" HERDR_PLUGIN_STATE_DIR="$app_state" bash "$ROOT/scripts/herdr-app-shim.sh" "$@"; }
assert_eq "$(app_shim api snapshot | jq -c '.result.snapshot.panes')" \
  '[{"pane_id":"t1","agent":"claude","agent_status":"idle","cwd":"/work","foreground_cwd":"/work","terminal_title":"Claude Code","focused":true,"agent_session":null}]' \
  'Herdr App shim lists live local agents with the agent folder'
assert_eq "$(app_shim pane process-info --pane t1 | jq -c '.result.process_info.foreground_processes[0] | [.pid, .argv0, .argv[2]]')" \
  '[11,"claude","s-1"]' 'Herdr App shim reports the agent process for session resolvers'
app_shim pane report-metadata t1 --agent claude --token cache=a --token cache_state=hot --ttl-ms 1000
app_shim pane report-metadata t1 --agent claude --token cache=b --clear-token cache_state
assert_eq "$(jq -c '[.agent, .tokens]' "$app_state/app-metadata/t1.json")" '["claude",{"cache":"b"}]' \
  'Herdr App shim merges reported tokens and clears removed ones'
assert_cmd "! app_shim agent prompt t1 hello" 'Herdr App shim refuses to type into terminals'
assert_cmd "! FAKE_HC_LS_FAIL=1 app_shim api snapshot" 'Herdr App shim snapshot fails when hc ls fails'
assert_cmd "! FAKE_HC_LS_FAIL=1 app_shim pane list" 'Herdr App shim pane list fails when hc ls fails'
# A failed listing must not read as "every terminal closed".
app_shim pane report-metadata t9 --agent codex --token cache=kept
printf 't9\n' >"$app_state/seen-panes"
if FAKE_HC_LS_FAIL=1 HC_BIN_PATH="$app_hc" HERDR_PLUGIN_STATE_DIR="$app_state" HERDR_BIN_PATH="$ROOT/scripts/herdr-app-shim.sh" \
  HERDR_NO_TIMER=1 HERDR_CACHE_DISPLAY_ONLY=1 bash "$ROOT/watch.sh" >/dev/null 2>&1; then
  not_ok 'watcher reports a failed Herdr App listing'
else
  ok 'watcher reports a failed Herdr App listing'
fi
assert_eq "$(jq -r '.tokens.cache' "$app_state/app-metadata/t9.json")" kept 'watcher keeps pane records when the Herdr App listing fails'

# Herdr App shim: AGY session resolution when switching conversations in the same process.
agy_app_hc="$TMP/agy-app-hc"; agy_lsof_bin="$TMP/agy-lsof-bin"; agy_cli_home="$TMP/agy-cli"
mkdir -p "$agy_lsof_bin" "$agy_cli_home/log"
cat >"$agy_app_hc" <<'HC'
#!/usr/bin/env bash
case "$1 ${2:-}" in
  "ls --json") printf '%s\n' '{"terminals":[{"address":"t10","agent":"antigravity","state":"live","cwd":"/work"}]}' ;;
  "get t10") printf '%s\n' '{"address":"t10","pid":10,"cwd":"/work","title":"Antigravity","status":{"app":"antigravity","state":"idle"},"foreground":{"pid":999999,"name":"agy","argv":["agy"],"cwd":"/work"}}' ;;
  *) exit 1 ;;
esac
HC
chmod +x "$agy_app_hc"
cat >"$agy_lsof_bin/lsof" <<'LSOF'
#!/usr/bin/env bash
old_id="11111111-1111-1111-1111-111111111111"
new_id="22222222-2222-2222-2222-222222222222"
printf 'n/tmp/agy/brain/%s\n' "$old_id"
printf 'n/tmp/agy/brain/%s\n' "$new_id"
case "${FAKE_LSOF_MODE:-}" in
  lock_and_db)
    printf 'n/tmp/agy/presence/%s.lock\n' "$new_id"
    printf 'n/tmp/agy/conversations/%s.db\n' "$new_id"
    ;;
  db_only)
    printf 'n/tmp/agy/conversations/%s.db\n' "$new_id"
    ;;
esac
LSOF
chmod +x "$agy_lsof_bin/lsof"
cat >"$agy_cli_home/log/cli-20261202_230404.log" <<'LOG'
I1202 23:04:04.367919      82 server.go:2949] Starting language server process with pid 999999
I1202 23:04:55.533080    2374 server.go:3630] GetConversationDetail: found conversation 11111111-1111-1111-1111-111111111111 (active=true)
I1202 23:05:34.770796    4413 server.go:1255] Created conversation 22222222-2222-2222-2222-222222222222 (backend=BACKEND_TYPE_UNSPECIFIED)
LOG
agy_app_shim() {
  PATH="$agy_lsof_bin:$PATH" AGY_CLI_HOME="$agy_cli_home" HC_BIN_PATH="$agy_app_hc" \
    HERDR_PLUGIN_STATE_DIR="$app_state" bash "$ROOT/scripts/herdr-app-shim.sh" "$@"
}
assert_eq "$(FAKE_LSOF_MODE=lock_and_db agy_app_shim pane list | jq -r '.result.panes[0].agent_session.value')" \
  '22222222-2222-2222-2222-222222222222' \
  'Herdr App shim prefers presence lock when old brain dir remains open'
assert_eq "$(FAKE_LSOF_MODE=db_only agy_app_shim pane list | jq -r '.result.panes[0].agent_session.value')" \
  '22222222-2222-2222-2222-222222222222' \
  'Herdr App shim prefers conversation db when presence lock is absent'
assert_eq "$(FAKE_LSOF_MODE=brain_only agy_app_shim pane list | jq -r '.result.panes[0].agent_session.value')" \
  '22222222-2222-2222-2222-222222222222' \
  'Herdr App shim falls back to process log when multiple brain dirs are open'

# Herdr App mod installer migrates legacy cache-hit-app config into herdr-app/cache-hit.
install_home="$TMP/install-home"
install_xdg="$install_home/.config"
install_bin="$TMP/install-bin"
mkdir -p "$install_xdg/herdr/plugins/config/cache-hit-app" "$install_bin"
printf '#!/usr/bin/env bash\nexit 0\n' >"$install_bin/herdr-app"
chmod +x "$install_bin/herdr-app"
printf '{"agy":{"cache_warmer_enabled":true}}\n' >"$install_xdg/herdr/plugins/config/cache-hit-app/config.json"
env -u HERDR_APP_HOME HOME="$install_home" XDG_CONFIG_HOME="$install_xdg" PATH="$install_bin:$PATH" bash "$ROOT/scripts/install-herdr-app-mod.sh" >/dev/null
assert_eq "$(jq -r '.agy.cache_warmer_enabled' "$install_xdg/herdr-app/cache-hit/config.json")" true 'installer copies legacy cache-hit-app config into herdr-app/cache-hit'
printf '{"agy":{"cache_warmer_enabled":false}}\n' >"$install_xdg/herdr-app/cache-hit/config.json"
env -u HERDR_APP_HOME HOME="$install_home" XDG_CONFIG_HOME="$install_xdg" PATH="$install_bin:$PATH" bash "$ROOT/scripts/install-herdr-app-mod.sh" >/dev/null
assert_eq "$(jq -r '.agy.cache_warmer_enabled' "$install_xdg/herdr-app/cache-hit/config.json")" false 'installer preserves existing herdr-app/cache-hit config'
custom_app_home="$TMP/custom-herdr-app"
HERDR_APP_HOME="$custom_app_home" HOME="$install_home" XDG_CONFIG_HOME="$install_xdg" PATH="$install_bin:$PATH" bash "$ROOT/scripts/install-herdr-app-mod.sh" >/dev/null
assert_cmd "[[ ! -e '$custom_app_home/cache-hit/config.json' ]]" 'installer skips legacy config migration when HERDR_APP_HOME is set'

if bash "$ROOT/tests/test_timer.sh"; then :; else not_ok 'background timer lifecycle'; fi

exit "$fail"
