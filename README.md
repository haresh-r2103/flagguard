# FlagGuard

**An automatic kill switch for [Flagsmith](https://github.com/Flagsmith/flagsmith) feature flags.**
When the code behind a flag starts failing more than the code it replaced, FlagGuard turns the
flag off in Flagsmith and tells your team — in about 15 seconds, at 2 a.m., with nobody awake.

Built for the WeMakeDevs Flagsmith hackathon, **Track 3: Build on Open Source Flagsmith**.

## The problem

Feature flags let you ship new code dark and turn it on when you are ready. But when the new
code breaks in production, a human still has to notice, work out which flag, and switch it off.
Overnight that can take hours, and every user in those hours hits the broken path.

## The idea that makes it safe

Most automatic kill switches watch a single error rate. That is why teams turn them off: they
fire during a database outage, disable a healthy feature, and make a bad night worse.

FlagGuard compares the **flag-on** path against the **flag-off** path it replaced:

```
disable the flag when   error_rate(on) − error_rate(off) > threshold
```

| What happened          | ON  | OFF | Difference | FlagGuard        |
| ---------------------- | --- | --- | ---------- | ---------------- |
| A bug in the new code  | 80% | 1%  | 79 points  | disables it      |
| The database goes down | 80% | 80% | 0 points   | **does nothing** |

Anything that breaks old and new code equally cancels out. The second row is the case worth
testing, and there is a command below that demonstrates it.

## Try it: one command

Requires Docker and Node.js 20+.

```bash
git clone https://github.com/haresh-r2103/flagguard.git && cd flagguard
docker compose up -d
```

That starts Postgres, **self-hosted Flagsmith**, FlagGuard and a demo shop.

1. Open <http://localhost:8000/signup> and create the first account.
2. Create a project, then a feature named `new_checkout`, left disabled.
3. Copy your keys into `.env` (see `.env.example`):

   ```bash
   cp .env.example .env
   openssl rand -hex 24                      # use this as FLAGGUARD_INGEST_KEY
   # FLAGSMITH_ADMIN_API_KEY     — Organisation Settings → API Keys
   # FLAGSMITH_ENVIRONMENT_KEYS  — development=<client-side key from Environment → SDK Keys>
   # FLAGSMITH_SERVER_KEY        — ser.<server-side key from the same page>
   ```

4. Apply them and confirm the connection:

   ```bash
   docker compose up -d --force-recreate flagguard demo-shop
   FLAGSMITH_API_URL=http://localhost:8000/api/v1 npm run check:flagsmith
   ```

   Expect `OK    development/new_checkout: OFF`. This command only reads; it changes nothing.

5. Turn `new_checkout` **ON** in the dashboard, open <http://localhost:3000>, and run:

   ```bash
   npm install
   npm run simulate                   # 20 checkouts/s; a bug hits the new checkout at 20 s
   ```

Watch `docker compose logs -f flagguard`. FlagGuard counts three breaching checks, disables the
flag in Flagsmith, and the shop moves every shopper back to the working checkout. The traffic
is simulated.

Then the counter-test, which is the point of the whole design:

```bash
npm run simulate -- --scope all    # the database goes down: BOTH checkouts fail
```

FlagGuard stays silent and the flag stays on, because disabling it would help nobody.

Three keys rather than one is deliberate: only the organisation key can change a flag, and it
exists in exactly one place — the FlagGuard container. Applications get a key that can only
send reports.

## How Flagsmith is used

Flagsmith is not a dependency bolted on the side; the flag **is** the safety mechanism.

| Flagsmith feature                                            | What FlagGuard does with it                                                        |
| ------------------------------------------------------------ | ---------------------------------------------------------------------------------- |
| Self-hosted Flagsmith (`docker-compose.yml`)                 | The whole stack runs from this repo; no cloud account needed                       |
| Admin API `GET /environments/{key}/featurestates/`           | Finds a flag's environment-default state and whether it is on                      |
| Admin API `PATCH .../featurestates/{id}/` → `enabled: false` | Disables the flag — the kill itself                                                |
| Admin API `PATCH /api/__future__/.../features/{id}/`         | Fallback for environments with feature versioning, which refuse the older endpoint |
| Flags API `GET /flags/` with `X-Environment-Key`             | The demo shop reads flag state, cached and polled every 10 s                       |
| Environments                                                 | Every window, streak and kill is tracked per `(environment, flag)`                 |

FlagGuard also re-reads a flag's state on every pass, so when a human fixes the bug and turns
the flag back on, it resumes guarding within 5 seconds.

## How it works

```
 Your app                          FlagGuard                        Flagsmith
 ┌──────────────────┐              ┌─────────────────────┐          ┌──────────────┐
 │ guard('flag',    │  POST        │ sliding window      │  PATCH   │ flag → off   │
 │   isOn, fn)      │─ /v1/report ─│  12 × 5 s buckets   │─────────▶│              │
 │                  │  every 5 s   │ ↓                   │          └──────────────┘
 │ counts in memory │              │ kill rule           │          ┌──────────────┐
 │ never waits      │              │  sample · baseline  │─────────▶│ Discord      │
 └──────────────────┘              │  floor · 3 in a row │          │ audit.jsonl  │
                                   └─────────────────────┘          └──────────────┘
```

1. `guard()` runs your code and counts the outcome against the on or off path, in memory.
2. Every 5 s the SDK sends one batched report per flag, in the background, with a 500 ms timeout.
3. FlagGuard adds it to a 60-second sliding window (12 buckets of 5 s in a ring buffer).
4. Every 5 s it evaluates each guarded flag: enough traffic, worse than baseline, above the
   floor, breaching three checks in a row.
5. It sets the flag off in Flagsmith (retrying with backoff), sends one alert, and appends an
   audit record.

| Package              | Role                                                      | Network? |
| -------------------- | --------------------------------------------------------- | -------- |
| `packages/core`      | Sliding windows and the kill rule. Pure functions.        | no       |
| `packages/server`    | Report API, check loop, Flagsmith actions, alerts, audit. | yes      |
| `packages/sdk`       | `guard()` for apps, batched background reporting.         | yes      |
| `examples/demo-shop` | A shop whose new checkout can be broken on demand.        | yes      |

The core imports nothing from the server or the SDK, so its tests need no network and no
Flagsmith account, and a new input or output is a new adapter rather than a change to the logic.

## Configuration

`flagguard.yml` decides which flags are guarded and how sensitive each one is. Flags not listed
here are refused, so a leaked ingest key cannot affect a flag you never asked FlagGuard to watch.

```yaml
dry_run: true # watch and alert, but change nothing. The default.

defaults:
  min_requests: 50 # do not judge until the new path has this many requests in the window
  max_diff_points: 5 # disable when it is this many points worse than the old path
  min_error_rate_percent: 2 # ...and above this rate
  max_error_rate_without_baseline_percent: 25 # for flags at 100% rollout, with no baseline
  consecutive_breaches: 3 # ...on this many checks in a row (about 15 s)

flags:
  # Payments: low traffic, high stakes — react fast, tolerate more false alarms
  new_checkout:
    environments: [development, production]
    min_requests: 20
    consecutive_breaches: 2

  # Search ranking: huge traffic, cosmetic — be slow and sure
  new_search:
    environments: [production]
    min_requests: 500
    max_diff_points: 10
    consecutive_breaches: 5
```

Every flag gets its own window, streak and alert state, so one failing feature never affects
another. A payment flag and a search-ranking flag deserve different sensitivity, which is why
the thresholds are per flag.

FlagGuard starts in **dry run** and will not change anything until you set `dry_run: false`.
It refuses to start if the ingest key is missing or weak, or if acting is enabled without the
keys it would need.

## Using the SDK

```ts
import { FlagGuardClient } from '@flagguard/sdk';

const fg = new FlagGuardClient({
  url: 'http://localhost:4000',
  ingestKey: process.env.FLAGGUARD_INGEST_KEY!,
  environment: 'production',
});

const isOn = flags.isFeatureEnabled('new_checkout'); // from the Flagsmith SDK

await fg.guard('new_checkout', isOn, () => (isOn ? newCheckout(order) : oldCheckout(order)));
```

`guard()` runs your function, counts the outcome, and re-throws any error unchanged, so your
own fallbacks and error pages behave exactly as before. It never waits on the network, and if
FlagGuard is unreachable the application carries on as if FlagGuard did not exist.

Any language can report directly over HTTP:

```http
POST /v1/report
Authorization: Bearer <FLAGGUARD_INGEST_KEY>

{ "flag": "new_checkout", "environment": "production",
  "window_start": "2026-11-29T10:00:25Z",
  "on":  { "requests": 500, "errors": 400 },
  "off": { "requests": 500, "errors": 5 } }
```

| Status | Meaning                                                      |
| ------ | ------------------------------------------------------------ |
| 202    | Accepted                                                     |
| 400    | Invalid report (bad JSON, missing fields, errors > requests) |
| 401    | Missing or wrong ingest key                                  |
| 404    | Flag not listed in `flagguard.yml`                           |
| 413    | Body over 10 kB                                              |
| 422    | `window_start` outside the 60 s window                       |
| 429    | Rate limited; see `Retry-After`                              |

`GET /health` returns `{ "status": "ok", "dry_run": true, "flags_tracked": 1 }`.

## Development and testing

```bash
npm install
npm run check          # typecheck + formatting + 74 tests. What CI runs.
npm run dev:server     # FlagGuard on :4000
npm run dev:shop       # the demo shop on :3000
```

The tests replay every failure scenario behind the design: a shared outage, three requests at
3 a.m., a flag at 100% rollout with no baseline, late reports, floods, forged keys and a
Flagsmith that stays down.

[docs/TESTING.md](docs/TESTING.md) covers all six layers, including the scenario tests that
show FlagGuard deliberately doing nothing.

## Design and limitations

[docs/DESIGN.md](docs/DESIGN.md) records the eight design decisions, the failure scenario that
settled each one, the trade-offs accepted, what the tests found that the design had missed, and
the known limitations. [docs/architecture.md](docs/architecture.md) covers the structure.

Worth knowing up front:

- An error thrown in one flag's guard but caused by another flag's code is blamed on the wrong
  flag. The alert lists the other flags that were on.
- Code not behind a flag cannot be protected, and silent failures such as wrong prices are not
  detected.
- `dry_run` is global rather than per flag, and the 60 s window is not yet configurable.
- A single instance only; running several copies would need shared state such as Redis.

## License

MIT
