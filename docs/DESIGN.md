# Design decisions

FlagGuard was designed by working through eight problems in the order data flows through the
system, testing each option against failure scenarios rather than picking the obvious one.

## The central decision

A kill switch that watches one error rate fires during any outage, including ones that have
nothing to do with the new code. FlagGuard instead compares the **flag-on** path against the
**flag-off** path it replaced:

```
kill when   error_rate(on) - error_rate(off) > threshold
```

A database outage, a slow network or a failing third party hits both paths equally, so the
difference is near zero and nothing is disabled. A bug in the new code hits only one path, so
the difference is large. This single choice is what makes FlagGuard safe to leave running.

## The eight decisions

| #   | Problem                        | Decision                                                                                                                                | The scenario that decided it                                                                                                                                                    |
| --- | ------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | How does an app report errors? | Count in memory, send one batched report per flag every 5 s in the background, 500 ms timeout. Fail open if FlagGuard is down.          | Waiting on FlagGuard would slow users. One call per error floods the network during an outage. Fail-closed would turn every FlagGuard restart into an outage.                   |
| 2   | Which flag gets the blame?     | The developer wraps flagged code in `guard()`. Compare the on path against the off path.                                                | Blaming every active flag kills innocent features. A shared outage breaks old and new code equally, so the comparison cancels it out.                                           |
| 3   | How do we count recent errors? | A 60 s sliding window: 12 buckets of 5 s in a ring buffer.                                                                              | A running total buries a new bug under hours of healthy data. A window that resets on the minute is blind just after each reset.                                                |
| 4   | When is it bad enough to act?  | At least 50 requests, more than 5 points worse than the baseline, above a 2% floor, on 3 checks in a row.                               | Three requests with one failure looks like 33% but is noise. One bad five-second burst should not disable a feature.                                                            |
| 5   | How do we disable it safely?   | Send "set to off", never "toggle". Retry with exponential backoff, retryable errors only.                                               | If a timeout hides a success, repeating "set to off" is harmless; repeating a toggle would switch the bug back on. A wrong API key will never fix itself, so it is not retried. |
| 6   | How do we tell people?         | One alert per incident, plus an append-only audit log. Repeated failure alerts are limited to one per flag every 5 minutes.             | An alert every five seconds trains people to ignore alerts. The audit log records every event, including ones whose alert was suppressed.                                       |
| 7   | What if FlagGuard fails?       | Windows in memory (losing 60 s is acceptable), kill history on disk, token-bucket rate limiting with 429.                               | Adding Redis to protect 60 s of counts is not worth the operational cost. A flooding client must not be able to exhaust FlagGuard's memory.                                     |
| 8   | What stops forged reports?     | A limited ingest key for apps, strict input validation, an allow-list of guarded flags, and the Flagsmith admin key only on the server. | Putting the admin key in applications hands out a master key to protect a small door. Least privilege: an app that only reports errors gets a key that only reports errors.     |

## Trade-offs accepted

- **Up to 5 s before FlagGuard sees an error**, because reports are batched. Worth it to keep
  the application's request path free of network calls.
- **Up to 60 s of counts lost on restart**, because windows are in memory. The window refills,
  and the audit log on disk keeps the history that matters.
- **About 15 s before a kill**, because three consecutive breaching checks are required. Fewer
  false alarms is worth a slightly slower response.
- **Up to 10 s before an app sees the flag change**, because flag reads are cached. Checking
  Flagsmith per request would be slow and would exhaust the free plan's request quota.

## What tests found that the design missed

- A flag rolled out to 100% has **no baseline** at all, because nothing runs the old path.
  Added a fallback absolute limit for that case.
- The 2% floor never triggers with the default thresholds, since passing the 5-point gap
  already implies a rate above 5%. It only matters for teams that set a stricter gap.
- After disabling a flag, FlagGuard treated it as handled forever, so a flag a human
  re-enabled was never guarded again, silently. It now checks the flag's state on each pass
  and resumes guarding once the flag is on again.

## Known limitations

- An error thrown inside one flag's guard but caused by another flag's code is blamed on the
  wrong flag. The alert lists the other flags that were on, so a human can spot it.
- Code that is not behind a flag cannot be protected: there is nothing to switch off.
- Silent failures (wrong prices, corrupted data) and slow degradations are not detected.
- `dry_run` is global rather than per-flag, so a new flag cannot be watched in dry run while
  other flags are guarded for real.
- The window size is fixed at 60 s and is not configurable per flag.
- The rate limit is per client IP, not per flag, so an application guarding roughly 50 or more
  flags from one host could hit it.
- A single instance only. Running several copies would need shared state such as Redis,
  because each copy would see only part of the reports.
