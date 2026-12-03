# sprite-sched

External clock for an evener sprite (a Fly.io Sprite running evener). The
sprite pauses ~30s after inbound activity stops and only inbound HTTP can
wake it, so the wake trigger must live off-machine. This repo holds
`due.json` — opaque window ids with wake/expiry times, no secrets — and two
workflows:

- **`wake.yml`** — checks `due.json` every 5 minutes (GitHub's cron floor)
  and pings the sprite's public URL while an entry is due and unacked.
- **`ping-at.yml`** — manual dispatch for a guaranteed one-shot ping at an
  exact moment (use it while a new repo's cron schedule is still activating,
  or whenever timing matters).

The wake URL is **never committed**: it lives in the `SPRITE_URL` Actions
repo secret (set it under Settings → Secrets and variables → Actions). Both
workflows fail fast with a clear error when the secret is unset.

## The `due.json` contract

```json
{"entries": [{"window_id": "<opaque id>", "wake_epoch": <unix seconds>,
              "expires_epoch": <unix seconds>, "acked": false}]}
```

- `window_id` — opaque id produced by the sprite side.
- `wake_epoch` — earliest unix time at which the sprite should be pinged.
- `expires_epoch` — after this time the window has lapsed: stop pinging and
  never ping it again.
- `acked` — the only thing that stops pinging before expiry.

A `due.json` still in the legacy `{"jobs": ...}` shape (pre-cutover)
parses as **zero entries** — the new reader (`lib/ping.sh`) ignores it
and pings nothing. That is why the cutover pushes the workflow and the
first new-shape projection in the same sitting.

### Who writes what

The ping-decision logic is factored into `lib/ping.sh`, which the workflow
sources and `test/workflow_test.sh` tests. The responsibilities are strict:

- **sprite-ops `ops sync` / gate** regenerates `due.json` wholesale and
  pushes it here (the repo's content is a mirror, not a database).
- **the sprite gate acks** — after the sprite has handled a wake it sets
  `acked: true` for that entry and pushes. This is the only writer of
  `acked`.
- **the workflow only reads and pings** — it never writes `due.json`, never
  commits, and never consumes a wake.

### Acked semantics: failed pings retry, never consume

An entry is pinged while `now >= wake_epoch && !acked && now < expires_epoch`.
If a ping fails — non-2xx response, timeout, the edge answering 502 while the
sprite is still booting — **nothing changes**: the entry simply stays
unacked, and the next 5-minute tick pings it again. A wake is never consumed
by a failed delivery. `ping_decision` ignores the ping's exit status and
output entirely; the state transition lives entirely with the gate's ack
push. (This fixes the v1 bug, where `wake.yml` marked an entry `fired: true`
on any non-000 curl exit code and a 502 during boot permanently ate the
wake.)

### The deadman entry

`window_id: "deadman"` is a normal entry with its own `wake_epoch` /
`expires_epoch`; `ping_decision` handles it exactly like any other entry —
due and unacked → pinged. The gate's syncs regenerate it at each anchor
(latest ack + 26h, so the sprite gets woken periodically even when no
scheduled job is due). When a sync succeeds while a deadman cycle is
already due, the gate acks that cycle — the sprite is demonstrably up,
so the pings would only keep it awake — and the ack carries across
regenerations until the anchor moves, which re-arms a fresh unacked
deadman. A deadman that is not yet due is never acked: it stays armed
as the backstop for a gate that stops pushing.

## Sprite side

Wake windows are registered from the sprite by the scheduler replacement
(sprite-ops `ops sync`), which regenerates and pushes `due.json` here. The
sprite-side gate runs due work as unattended evener one-shots, acks the
entries it handled by pushing this repo, and releases the machine to sleep
when they finish.

Timing is best-effort: GitHub cron has a 5-minute floor and can lag several
minutes at busy times.
