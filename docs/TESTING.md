# Running and testing FlagGuard

Six layers, cheapest and fastest first. Each one checks something the layer below cannot.

| Layer                   | What it proves                                 | Needs             |
| ----------------------- | ---------------------------------------------- | ----------------- |
| 1. Static checks        | The code compiles and is formatted             | nothing           |
| 2. Automated tests      | The logic is correct, including edge cases     | nothing           |
| 3. API by hand          | The HTTP layer accepts and rejects correctly   | FlagGuard running |
| 4. Flagsmith connection | The keys and endpoints work                    | Flagsmith + keys  |
| 5. Full demo            | The whole chain works end to end               | the Docker stack  |
| 6. Scenario tests       | FlagGuard behaves well when things are unusual | the Docker stack  |

---

## Layer 1: static checks

```bash
npm run typecheck     # TypeScript: no type errors
npm run format:check  # Prettier: consistent style
```

## Layer 2: automated tests

```bash
npm test              # all packages
npm run test:watch    # re-runs on save, while developing
npm run check         # layers 1 and 2 together: what CI runs on every push
```

72 tests, no network and no Flagsmith account needed. They include the failure scenarios from
the design doc: a shared outage, a 3-request sample at 3 AM, a flag at 100% rollout with no
baseline, reports arriving late, floods, bad keys and a Flagsmith that stays down.

## Layer 3: the API by hand

> These reports describe a badly broken feature, so with `dry_run: false` FlagGuard will
> disable the flag for real after three of them. Either set `dry_run: true` for this layer,
> or turn the flag back on afterwards: FlagGuard notices and starts guarding it again.

```bash
npm run dev:server                  # terminal 1
curl localhost:4000/health          # terminal 2
scripts/send-report.sh 80 1         # 80 errors ON vs 1 OFF, per 100 requests -> HTTP 202
```

Check that bad input is refused, not accepted:

| Command                                         | Expected                        |
| ----------------------------------------------- | ------------------------------- |
| `curl -X POST localhost:4000/v1/report -d '{}'` | 401, no ingest key              |
| `scripts/send-report.sh 500 1`                  | 400, errors exceed requests     |
| 25 rapid calls to `send-report.sh`              | 429 with a `Retry-After` header |

## Layer 4: the Flagsmith connection

Read-only; changes nothing.

```bash
npm run check:flagsmith                                              # Flagsmith Cloud
FLAGSMITH_API_URL=http://localhost:8000/api/v1 npm run check:flagsmith  # self-hosted
```

Expected: `OK    development/new_checkout: OFF (state id ...)`.
A `FAIL` line names the cause: a missing environment key, a wrong admin key or a flag that
does not exist in that environment.

## Layer 5: the full demo

With the Docker stack up (see the README) and `new_checkout` turned **ON** in Flagsmith:

```bash
docker compose logs -f flagguard   # terminal 1: the decisions
npm run simulate                   # terminal 2: 20 checkouts/s, bug at 20 s
```

Open the shop on port 3000 and watch all three. Expected sequence:

| Time  | Where               | What happens                                           |
| ----- | ------------------- | ------------------------------------------------------ |
| 20 s  | simulator           | `bug injected into the new checkout`                   |
| 20 s+ | shop page           | the new path's error rate climbs; classic stays at 0%  |
| ~25 s | FlagGuard log       | `breach 1/3`, then `2/3`                               |
| ~35 s | FlagGuard log       | `[act] disabled development/new_checkout in Flagsmith` |
| ~35 s | Flagsmith dashboard | the flag is OFF, with nobody touching it               |
| ~35 s | Discord             | one alert with the error rates and what to do          |
| ~45 s | simulator           | the `flag` column reads `OFF`; the new path goes quiet |

```bash
cat data/audit.jsonl | tail -1   # the permanent record of that kill
```

### Resetting between runs

```bash
curl -X POST localhost:3000/admin/bug -H 'Content-Type: application/json' -d '{"on":false}'
curl -X POST localhost:3000/admin/reset-stats -H 'Content-Type: application/json' -d '{}'
docker compose restart flagguard    # clears its "already killed" memory
```

Then turn `new_checkout` back ON in Flagsmith.

## Layer 6: scenario tests

These check the judgement, not the plumbing. They are what make FlagGuard safe to leave running.

### A shared outage must NOT disable the flag

```bash
npm run simulate -- --scope all --bug-at 20
```

Both checkouts now fail equally, as if the database were down.

Expected: **no kill**. FlagGuard compares the new path against the old one, so a failure that
hits both cancels out (`80% - 80% = 0 points`). Disabling the flag would not help, because the
classic path is just as broken. The FlagGuard log stays quiet and the flag stays ON.

This is the test most kill switches fail: they watch one error rate, fire, and make a bad
night worse.

### Too little traffic must NOT trigger a kill

```bash
npm run simulate -- --rps 1 --seconds 60 --bug-at 10
```

Expected: no kill. Under `min_requests: 50` in the window, the verdict is `insufficient_data`,
however bad the errors look. One failure out of three requests is noise, not evidence.

### A brief blip must NOT trigger a kill

Click **Break new checkout** on the shop page, then **Fix it** about five seconds later.

Expected: at most `breach 1/3` in the log, then silence. A kill needs three breaching checks
in a row.

### Dry run must change nothing

Set `dry_run: true` in `flagguard.yml` (or `flagguard.docker.yml`), restart, and run the demo.

Expected: `[dry run] would disable ...` in the log and an informational alert, with the flag
still ON in Flagsmith. This is the default for new users, so they can watch before trusting it.

### FlagGuard being down must NOT break the shop

```bash
docker compose stop flagguard
```

Keep clicking **Buy now**. Expected: checkout still works normally. The shop logs
`[flagguard] report failed (shop keeps working)`. FlagGuard is a safety layer, never a
dependency (fail-open).

```bash
docker compose start flagguard
```

### Flagsmith being unreachable must be reported, not hidden

```bash
docker compose stop flagsmith
```

Expected: FlagGuard retries with backoff, then logs `[act] FAILED to disable ...`, sends one
critical alert telling a human to switch the flag off by hand, and writes the failure to the
audit log. It then tries again after the next three breaches rather than giving up.

```bash
docker compose start flagsmith
```

---

## Known limitations

- An error thrown in one guard but caused by another flag's code is blamed on the wrong flag.
  The alert lists the other flags that were on, so a human can spot it.
- Code that is not behind a flag cannot be protected: there is nothing to switch off.
- Silent bugs (wrong prices, corrupted data) and slow degradations are not detected.
- A flag FlagGuard disabled is skipped until a human turns it back on, which it checks for on
  every pass. While the flag is off there are no log lines about it, because there is nothing
  to guard.
- Windows are in memory, so a restart loses up to 60 s of counts. The audit log is on disk.
- A single instance only: running several copies would need shared state such as Redis.
