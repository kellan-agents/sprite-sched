# ping_decision — which due.json entries to ping this tick.
#
# Sourced by .github/workflows/wake.yml and by test/workflow_test.sh, so the
# workflow's ping logic and its tests cannot drift apart.
#
# The contract (due.json, written and acked by the sprite-ops gate; this file
# only reads it):
#
#   {"entries": [{"window_id": ..., "wake_epoch": ..., "expires_epoch": ...,
#                 "acked": false}]}
#
# An entry is due for pinging while:
#
#   now >= wake_epoch && !acked && now < expires_epoch
#
# A failed ping (non-2xx response, timeout, connection refused) changes
# NOTHING: the entry simply stays unacked and the next tick retries. Only an
# ack (set by the sprite gate's push) stops the pinging. This function never
# writes to due.json and never consumes a wake on a failed delivery — that is
# the fix for the v1 bug where wake.yml marked entries fired on any non-000
# curl exit code.
#
# Usage: ping_decision <due_file> <now_epoch> <ping_cmd> [args...]
#
#   due_file    path to due.json (missing or unparseable -> no pings, exit 0)
#   now_epoch   current unix time in seconds
#   ping_cmd    command run once per due entry; its output and exit status
#               are ignored (delivery failures change nothing). In the
#               workflow this is: curl -s -o /dev/null --max-time 10 "$URL"
#
# Output: one window_id per line for each entry that was due this tick (and
# therefore pinged). Exit status is always 0.

ping_decision() {
	local due_file="$1" now_epoch="$2"
	shift 2

	# Missing due.json (gate has not pushed yet): nothing to do.
	if [ ! -f "$due_file" ]; then
		return 0
	fi

	local wids wid
	wids=$(jq -r --argjson now "$now_epoch" '
		.entries[]?
		| select(((.acked // false) | not)
			and ($now >= .wake_epoch)
			and ($now < .expires_epoch))
		| .window_id' "$due_file" 2>/dev/null) || return 0

	printf '%s\n' "$wids" | while IFS= read -r wid; do
		[ -n "$wid" ] || continue
		# Ping; result ignored on purpose — failure keeps the entry unacked
		# and the next tick retries. Nothing here writes to disk.
		"$@" >/dev/null 2>&1 || true
		printf '%s\n' "$wid"
	done
	return 0
}
