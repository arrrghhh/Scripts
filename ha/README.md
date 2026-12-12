# ha/ — read-only evidence extraction for Home Assistant errors

When Home Assistant fails an automation or script, the phone push only carries a
summary line, for example:

```
⚠️ Automation failed
fireplace_on: Error executing script. Invalid data for call_service at pos 2: ...
```

That text is generated on the host by the `automation_failure_watchdog`
automation, which listens for `system_log_event` and forwards
`trigger.event.data.message[0]`. It deliberately does **not** forward the
traceback, so the push alone is not debuggable.

`ha-error-context.py` pulls the missing evidence back out of the running
instance — read-only — so an agent (or you) can see the exact automation, run,
timestamp, step, service-call data and traceback behind a notification.

## Where to look first

1. **HA UI is authoritative.** Notification → open the automation → **Traces**.
   The failing step shows the error and the step config.
2. **`ha-error-context.py`** for a CLI/API view (also works over SSH from the
   workstation, and produces one blob an agent can read).
3. **The log file** (`~/.homeassistant/home-assistant.log`) only as a fallback:
   it rotates roughly daily, so anything older is gone. Traces survive restarts
   but each item keeps only `stored_traces` runs (`automation_failure_watchdog`
   keeps 20; most others keep the default 5).

## Usage

On the node (token resolves from `~/.config/opencode/secrets/ha-<hostname>-token`):

```bash
# everything HA logged in the last 6h
python3 ~/Scripts/ha/ha-error-context.py

# you just got a push — paste its body
python3 ~/Scripts/ha/ha-error-context.py \
  --notification "fireplace_on: Error executing script. Invalid data for call_service at pos 2: ..."

# narrower / older
python3 ~/Scripts/ha/ha-error-context.py --since 48h --grep "pos 2"
python3 ~/Scripts/ha/ha-error-context.py --item fireplace_on --since 24h
python3 ~/Scripts/ha/ha-error-context.py --since 2026-12-09T03:00:00Z --until 2026-12-09T04:00:00Z

# machine-readable (same data, stable keys) + save a copy
python3 ~/Scripts/ha/ha-error-context.py --since 12h --json --out /tmp/err.json
```

From a workstation, pipe the script over SSH so nothing is written on the host:

```bash
ssh summitserver 'python3 - --since 12h --grep "call_service"' < ha/ha-error-context.py
ssh nas          'python3 - --notification "..."'                    < ha/ha-error-context.py
```

`--notification` splits `item: message` into an `--item` (to select traces) and a
keyword (to select log evidence). `--grep` is repeatable and matches any keyword,
case-insensitively, against logger name, all message variants, exceptions and
log blocks.

## What the report contains

| Section | Source | Notes |
|---|---|---|
| SYSTEM LOG | WS `system_log/list` | Structured, includes the full `exception` traceback. Capped at ~50 distinct entries since HA start (`max_entries`), so it is the *fastest* source, not the oldest. |
| AUTOMATION / SCRIPT TRACES | WS `trace/list` + `trace/get` | Failing steps include the step config (secrets redacted) and context id. Failing runs are always shown; non-failing runs are listed one line each unless `--verbose`. |
| LOG FILE | `home-assistant.log` (+ `.1`, `.2`, `.gz`) | Durable copy of the same traceback; window-filtered. Also the only source for errors older than the in-memory system log. |
| LOGBOOK | REST `/api/logbook/<ts>` | Opt-in (`--logbook`); noisy, filtered to automation/script entities plus keyword hits. |
| PERSISTENT NOTIFICATIONS | WS `persistent_notification/get` | Any persistent notification whose text/time matches the window. |

## Read-only guarantee

The script only performs:

* `GET /api/config`, and `GET /api/logbook/<ts>` when `--logbook` is passed;
* WebSocket `system_log/list`, `trace/list`, `trace/get`, `persistent_notification/get`.

No service calls, no state writes, no file writes (except `--out`). The token is
read from disk and sent as an `Authorization` header / `auth` frame; it is never
printed, and secret-looking keys and `Bearer …` values inside traces are redacted
before rendering.

## Known limits (why an old notification may still be undebuggable)

* `home-assistant.log` rotates about once a day (`home-assistant.log.1` is the
  previous one). Older tracebacks are gone.
* `system_log` is in memory only and capped at ~50 distinct entries.
* Traces are kept per automation: last 5 by default, `stored_traces` where set.
  A frequently-triggered automation can evict its own failing trace within
  minutes.
* The watchdog drops `exception` and only pushes `message[0]` (the *first*
  message variant, which can differ from the latest when HA aggregates repeats).

Possible host-side hardening (not applied — needs an explicit go-ahead, and
these live in `~/.homeassistant/automations.yaml`, not in this repo):

* include the first line(s) of `trigger.event.data.exception` in the push, or a
  `notification_id` that can be looked up later;
* raise `trace: stored_traces` for the automations that actually fail;
* ship `home-assistant.log` somewhere durable (or lengthen rotation) if
  post-mortem evidence beyond a day matters.

## Deploy

Tracked in `Scripts.git`. Hosts get it via `docker-conf-sync@<endpoint>.timer`
(every 10 min) at `~/Scripts/ha/ha-error-context.py`. No install step, no
service, nothing to restart.
