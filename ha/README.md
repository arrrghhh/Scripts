# ha/ — evidence extraction for Home Assistant errors

When Home Assistant fails an automation or script, the phone push only carries a
summary line, for example:

```
⚠️ Automation failed
fireplace_on: Error executing script. Invalid data for call_service at pos 2: ...
```

That text is generated on the host by the `automation_failure_watchdog`
automation, which listens for `system_log_event`. The push stays short on
purpose, so a second action on the same automation writes the **whole**
`system_log` record — including the traceback the push drops — into the recorder
DB with `logbook.log`:

```yaml
- action: logbook.log
  data:
    name: Automation failure detail
    entity_id: "automation.{{ trigger.event.data.name.split('.')[-1] }}"
    message: |
      {{ trigger.event.data.message[0] }}
      level=... logger=... count=...
      source=... first_occurred=... timestamp=...
      exception:
      {{ trigger.event.data.exception }}
  continue_on_error: true
```

This repo keeps no copy of that YAML: it lives in `~/.homeassistant/automations.yaml`
on each host (summitserver and nas), applied 2026-12-12 with a
`automations.yaml.bak-*` next to it. That capture is what makes a push
debuggable after the in-memory stores have moved on.

`ha-error-context.py` reads everything back — read-only — and prints one report
an agent can work from.

## Where to look first

1. **CAPTURED FAILURES** in the report (or the failing automation's **Activity**
   in the UI) — durable, survives restarts, kept ~10 days.
2. **HA UI Traces** — authoritative for the step config, but only the last
   `stored_traces` runs (`automation_failure_watchdog` keeps 20; most keep 5).
3. **`system_log`** — the same record in memory, fastest but capped at ~50
   distinct entries since HA start.
4. **The log file** (`~/.homeassistant/home-assistant.log`) — rotates roughly
   daily, so it is the shortest-lived copy.

## Usage

On the node (token resolves from `~/.config/opencode/secrets/ha-<hostname>-token`):

```bash
# everything HA recorded in the last 6h (captures included)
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
ssh summitserver 'python3 - --notification "..."' < ha/ha-error-context.py
ssh nas          'python3 - --since 48h --grep "call_service"' < ha/ha-error-context.py
```

`--notification` splits `item: message` into an item (selects traces and
captures) and a keyword (selects the other evidence). Captures are matched by
item alone, because push bodies are frequently truncated. `--grep` is repeatable
and matches any keyword, case-insensitively, against logger name, all message
variants, exceptions, captures and log blocks.

`--since 7d` works (the capture scan is sliced into 24h requests and capped at
the recorder's 10-day retention), but the cheap case is the push you just got.

## What the report contains

| Section | Source | Notes |
|---|---|---|
| CAPTURED FAILURES | `logbook.log` entries named `Automation failure detail`, via REST `/api/logbook/<ts>` | The full system_log record including traceback, written by the watchdog at alert time. Recorder DB: survives restarts, `purge_keep_days` default 10. |
| SYSTEM LOG | WS `system_log/list` | Structured, includes the full `exception` traceback. Capped at ~50 distinct entries since HA start (`max_entries`), so it is the *fastest* source, not the oldest. |
| AUTOMATION / SCRIPT TRACES | WS `trace/list` + `trace/get` | Failing steps include the step config (secrets redacted) and context id. Failing runs are always shown; non-failing runs are listed one line each unless `--verbose`. |
| LOG FILE | `home-assistant.log` (+ `.1`, `.2`, `.gz`) | Same traceback, window-filtered. Shortest-lived source. |
| LOGBOOK | REST `/api/logbook/<ts>` | Opt-in (`--logbook`); noisy, filtered to automation/script entities plus keyword hits. |
| PERSISTENT NOTIFICATIONS | WS `persistent_notification/get` | Any persistent notification whose text/time matches the window. |

## Read-only guarantee

The collector only performs:

* `GET /api/config` and `GET /api/logbook/<ts>`;
* WebSocket `system_log/list`, `trace/list`, `trace/get`, `persistent_notification/get`.

No service calls, no state writes, no file writes (except `--out`). The token is
read from disk and sent as an `Authorization` header / `auth` frame; it is never
printed, and secret-looking keys and `Bearer …` values inside traces are redacted
before rendering. (The *hosts* do write on failure — that is the watchdog's
`logbook.log` action, which is the point.)

Captured failure text is printed **verbatim** — it is the raw log message, and a
message can contain entity attributes or URL fragments. Treat a report like a
log excerpt, not like a sanitized summary.

## Known limits

* Captures are kept for `purge_keep_days` — 10 days on these instances (no
  `recorder:` override). After that the recorder purge removes them.
* `home-assistant.log` rotates about once a day; `system_log` holds ~50 entries
  in memory; traces keep only `stored_traces` runs. All three are much shorter
  than the capture.
* The capture inherits the watchdog's filters. On summitserver that is the 19
  named automations; on nas only `away_guard_on`, `home_guard_off`,
  `summer_to_winter`, `winter_to_summer`, `floor_heat_weather_offset` and a
  narrow message pattern. A failure outside those does not push and is not
  captured. Widening means editing the watchdog's conditions in
  `~/.homeassistant/automations.yaml`.
* The push itself still carries only `message[0]`; the capture is the detailed
  copy. If you want the exception line in the push too, that is a separate
  one-line template change.

Still available if more durability is ever needed (not applied):

* raise `trace: stored_traces` for the automations that actually fail;
* ship `home-assistant.log` somewhere durable, or lengthen rotation;
* replace `logbook.log` with a file sink (needs a `shell_command`/`notify`
  platform and a config restart), if 10 days is not enough.

## Deploy

The collector is tracked in `Scripts.git`. Hosts get it via
`docker-conf-sync@<endpoint>.timer` (every 10 min) at
`~/Scripts/ha/ha-error-context.py`. No install step, no service, nothing to
restart.

The watchdog change is **not** in this repo: it is a manual edit to
`~/.homeassistant/automations.yaml` on each host, followed by an
`automation.reload`. Re-applying it after a restore from an older backup: look
for the `- action: logbook.log` entry immediately before
`- action: notify.mobile_app_pixel_11_pro` inside `automation_failure_watchdog`.
