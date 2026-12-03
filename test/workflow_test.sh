#!/usr/bin/env bash
# Tests for the wake workflow's ping decision (lib/ping.sh, sourced).
#
# Run: bash test/workflow_test.sh
#
# The ping decision is factored out of .github/workflows/wake.yml into
# lib/ping.sh so it can be tested off-GitHub. The workflow sources the same
# file; these tests exercise the function with fixture due.json files.
#
# Case (d) — ping_decision_failed_ping_retries — is the anti-regression test
# for the v1 bug (wake.yml marked an entry fired on ANY non-000 response, so
# a 502 while the sprite was still booting consumed the wake and the job
# never fired). sprite-ops's Review Focus owns this case.

set -u

cd "$(dirname "$0")/.."
. lib/ping.sh

PASS=0
FAIL=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# fixture <window_id> <wake_epoch> <expires_epoch> <acked> -> path
fixture() {
	local f="$TMP/$1.json"
	jq -n --arg w "$1" --argjson wa "$2" --argjson ex "$3" --argjson a "$4" \
		'{entries:[{window_id:$w,wake_epoch:$wa,expires_epoch:$ex,acked:$a}]}' >"$f"
	printf '%s' "$f"
}

check() { # <label> <condition>
	if eval "$2"; then
		PASS=$((PASS + 1))
		echo "ok   $1"
	else
		FAIL=$((FAIL + 1))
		echo "FAIL $1"
	fi
}

# Window between 1000 and 2000; "now" 1500 is inside it. Boundary cases use
# now == wake_epoch (due) and now == expires_epoch (not due).
ping_decision_unacked_due() {
	local f out
	f=$(fixture w1 1000 2000 false)
	out=$(ping_decision "$f" 1500 true)
	check "unacked+due -> ping" "[ \"\$out\" = w1 ]"
	out=$(ping_decision "$f" 1000 true)
	check "now == wake_epoch -> ping" "[ \"\$out\" = w1 ]"
	out=$(ping_decision "$f" 1999 true)
	check "just before expiry -> ping" "[ \"\$out\" = w1 ]"
}

ping_decision_acked_skips() {
	local f out
	f=$(fixture w1 1000 2000 true)
	out=$(ping_decision "$f" 1500 true)
	check "acked -> no ping" "[ -z \"\$out\" ]"
}

ping_decision_expired_skips() {
	local f out
	f=$(fixture w1 1000 2000 false)
	out=$(ping_decision "$f" 2000 true)
	check "now == expires_epoch -> no ping" "[ -z \"\$out\" ]"
	out=$(ping_decision "$f" 3000 true)
	check "past expiry -> no ping" "[ -z \"\$out\" ]"
	out=$(ping_decision "$f" 999 true)
	check "before wake_epoch -> no ping" "[ -z \"\$out\" ]"
}

# The anti-regression test: a failed ping (non-2xx, timeout — simulated by a
# failing ping command) must leave due.json untouched, so the next tick pings
# the entry again. The old code consumed the wake instead.
ping_decision_failed_ping_retries() {
	local f out sum_before sum_after
	f=$(fixture w1 1000 2000 false)
	sum_before=$(sha256sum "$f" | cut -d' ' -f1)

	# Ping fails (as curl does on 502-with--f, timeout, or connection refused).
	out=$(ping_decision "$f" 1500 false)
	check "failed ping still reports the window as attempted" "[ \"\$out\" = w1 ]"
	sum_after=$(sha256sum "$f" | cut -d' ' -f1)
	check "failed ping does not modify due.json" "[ \"\$sum_before\" = \"\$sum_after\" ]"

	# The sprite gate never got to ack, so the next call pings again.
	out=$(ping_decision "$f" 1500 true)
	check "next tick pings the still-unacked entry" "[ \"\$out\" = w1 ]"
	sum_after=$(sha256sum "$f" | cut -d' ' -f1)
	check "due.json still untouched after retry" "[ \"\$sum_before\" = \"\$sum_after\" ]"
}

ping_decision_deadman_pings() {
	local f out
	f=$(fixture deadman 1000 2000 false)
	out=$(ping_decision "$f" 1500 true)
	check "deadman due -> pinged like any entry" "[ \"\$out\" = deadman ]"
	f=$(fixture deadman 1000 2000 true)
	out=$(ping_decision "$f" 1500 true)
	check "deadman acked -> no ping" "[ -z \"\$out\" ]"
}

ping_decision_empty_ok() {
	local out
	out=$(ping_decision "$TMP/missing.json" 1500 true)
	check "missing due.json -> no pings, no crash" "[ -z \"\$out\" ]"
	: >"$TMP/empty.json"
	out=$(ping_decision "$TMP/empty.json" 1500 true)
	check "empty due.json -> no pings, no crash" "[ -z \"\$out\" ]"
	printf '{"entries": []}' >"$TMP/noentries.json"
	out=$(ping_decision "$TMP/noentries.json" 1500 true)
	check "entries-less due.json -> no pings, no crash" "[ -z \"\$out\" ]"
	printf '{"jobs": []}' >"$TMP/legacy.json"
	out=$(ping_decision "$TMP/legacy.json" 1500 true)
	check "legacy-shape due.json -> no pings, no crash" "[ -z \"\$out\" ]"
}

for t in \
	ping_decision_unacked_due \
	ping_decision_acked_skips \
	ping_decision_expired_skips \
	ping_decision_failed_ping_retries \
	ping_decision_deadman_pings \
	ping_decision_empty_ok; do
	"$t"
done

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
