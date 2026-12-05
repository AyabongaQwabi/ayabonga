# Qwabi Track — Supabase backend

Postgres schema, Row Level Security, and the SECURITY DEFINER RPCs that are the
system's source of truth.

## Trust model

- **Owners** authenticate with Supabase Auth and read their own rows via RLS.
- **Phones** authenticate to the device RPCs with a per-device token (hashed in
  `private.device_secrets`), because the Kotlin service has no user session.
- Every secret lives in the `private` schema, unreachable by any client role.
- No table has an RLS write policy; all writes go through the RPCs.

## Reporting model (always-on, consent-gated)

Each enrolled phone reports its own position continuously to **its own owner**,
like a find-my service. Abuse protection is structural, not storage-gating:

- a phone is enrolled only with a recorded `consent_version`, and runs a permanent
  foreground-service notification while reporting;
- a fix is readable only by the device's owner (RLS);
- the community relay resolves a beacon to an owner **only while that owner has
  declared the phone lost**, and never records who relayed a fix.

Retention is tiered — routine fixes expire in 7 days, fixes taken while lost in 30 —
and `purge_expired()` (hourly via pg_cron when available) enforces it.

## Apply

```bash
supabase start            # local stack, applies migrations/
# or against a remote project:
supabase db push
```

## Test (no Docker needed)

`tests/run.sh` spins up a throwaway local Postgres, applies the migration, and runs
behavioural + privacy assertions, including the beacon token vector shared with the
app and Node.

```bash
supabase/tests/run.sh     # prints: ALL BACKEND TESTS PASSED
```

Requires a local `postgresql@17` install (Homebrew). It never touches your real
database.
