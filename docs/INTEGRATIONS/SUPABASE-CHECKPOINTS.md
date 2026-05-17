# SWE-AF × Supabase Checkpoints

This integration replaces SWE-AF's local `.artifacts/` checkpoint store with
Supabase, so that builds running on stateless GitHub Actions runners can:

1. **Survive the 6-hour runner cap** — checkpoints written mid-build are
   available to a resume workflow on a fresh runner.
2. **Stream state to Ariel in real time** — chat/MCP queries `public.swe_af_*`
   and gets live build progress without grepping CI logs.
3. **Enforce cost server-side** — `swe_af_enforce_cost_cap()` auto-quarantines
   any build crossing the $10/task ceiling (COST V2, Apr26+May17).

> **No Hetzner.** This integration exists because we chose **GHA + Supabase
> only** — see memory rule #13 (DEFAULT INFRA, May17 reinforced). If you find
> yourself reaching for a persistent VM, re-read that rule first.

## Architecture

```
chat / MCP
   │
   │  SELECT public.swe_af_dispatch('owner/repo','Goal text','ariel-chat');
   ▼
public.swe_af_dispatch()
   │
   │  extensions.http  POST /repos/breverdbidder/SWE-AF/dispatches
   ▼
.github/workflows/swe-af-build.yml         (ubuntu-latest, ~5h cap)
   │
   │  docker compose up -d
   │     ├─ agentfield/control-plane:latest   (port 8080)
   │     └─ swe-agent (this repo)             (port 8003)
   │
   │  POST localhost:8080/api/v1/execute/async/swe-planner.build
   ▼
swe_af.execution.coding_loop._save_artifact()
   │
   │  fs:  ./.artifacts/coding-loop/<iter>/<stage>.json   (unchanged)
   │  net: PostgREST POST  /rest/v1/swe_af_checkpoints    (new — fail-silent)
   ▼
public.swe_af_checkpoints
```

## Required environment

The workflow injects these into the swe-agent container via `.env`:

| Variable | Source | Purpose |
|---|---|---|
| `SWE_AF_CHECKPOINT_BACKEND` | hard-coded `supabase` in workflow | feature flag |
| `SWE_AF_SUPABASE_URL` | `secrets.SUPABASE_URL` | PostgREST base URL |
| `SWE_AF_SUPABASE_SERVICE_KEY` | `secrets.SUPABASE_SERVICE_ROLE_KEY` | RLS bypass for writes |
| `SWE_AF_BUILD_ID` | `swe_af_dispatch()` return value, threaded through `client_payload` | FK to `swe_af_builds` |
| `CLAUDE_CODE_OAUTH_TOKEN` | `secrets.CLAUDE_CODE_OAUTH_TOKEN` | Max plan auth (NEVER `sk-ant-*`) |
| `EVEREST_GH_PAT` | `secrets.EVEREST_GH_PAT` | for PR-opening + cross-repo checkout |

Backend is **off by default**. If the flag is unset, `_save_artifact` writes
only to `.artifacts/` and the import is a no-op — drop-in safe for upstream
sync.

## Triggering a build from chat

```sql
SELECT public.swe_af_dispatch(
  p_target_repo  := 'breverdbidder/zonewise-web',
  p_goal         := 'Add a "Recent searches" sidebar that persists in localStorage',
  p_requested_by := 'ariel-chat',
  p_runtime      := 'claude_code',
  p_models_config := '{"default":"claude-sonnet-4-5","coder":"claude-opus-4-7","qa":"claude-haiku-4-5"}'::jsonb
);
```

Returns the `build_id` (uuid). The function:

1. Enforces the R3 cap (≤10 concurrent open builds per memory rule #6).
2. Inserts the `swe_af_builds` row.
3. Reads `everest_gh_pat` from `vault.decrypted_secrets`.
4. Fires `extensions.http POST /repos/breverdbidder/SWE-AF/dispatches` with a
   `swe-af-build` event and the build_id in `client_payload`.
5. Flips status to `running`.

## Reading state

```sql
-- Most recent build
SELECT * FROM public.swe_af_dashboard LIMIT 1;

-- Checkpoints for a specific build, in order
SELECT iteration_id, stage_name, created_at, payload->'success' AS ok
  FROM public.swe_af_checkpoints
 WHERE build_id = '<uuid>'
 ORDER BY created_at;

-- Issues that are currently blocked
SELECT i.* FROM public.swe_af_issues i
  JOIN public.swe_af_builds b ON b.id = i.build_id
 WHERE b.status = 'running' AND i.status = 'blocked';
```

## Cost enforcement

`public.swe_af_enforce_cost_cap()` runs `BEFORE UPDATE ON public.swe_af_builds`.
If `cost_usd > 10` and the build is still active, status is flipped to
`quarantined` and a `[COST_CAP]` note is appended. This matches the Apr26+May17
COST V2 rule: pre-flight + auto-quarantine, never ask Ariel.

To raise the cap for a specific class of build, branch the function — do **not**
disable the trigger.

## Failure semantics

* `mirror_artifact()` is wrapped in `try/except: pass`. A dead Supabase, a 4xx
  from PostgREST, or a missing env var must never block a build.
* If the workflow times out (5h cap inside a 5h30m runner cap), the final
  `if: always()` step still PATCHes `swe_af_builds` to `failed` so Ariel sees
  state in chat without having to dig in Actions logs.
* The build's `.artifacts/` directory is uploaded as a GHA artifact for 30 days
  — local FS remains the source of truth for forensic deep-dives.

## Sync from upstream

The patch to `swe_af/execution/coding_loop.py:_save_artifact` is purely
additive: the new `try/import/mirror/except` block sits after the existing
JSON-to-disk write and before `return path`. Conflicts during `git pull
upstream/main` should be trivial — re-apply the same five lines.

## What's NOT in this integration

* No DAG-replanner state mirror (replanner already has its own log directory).
* No matrix fan-out (a single ubuntu runner runs the full build). Matrix
  fan-out across the DAG is a v2 design — gated on the first end-to-end pass.
* No long-running browser sessions. Multi-day builds remain out of scope for
  GHA + Supabase per memory rule #13 carve-out.

## Related Everest patterns

* **EXTREPS** (memory #26) — same intake/evaluations/dashboard shape, same
  RLS posture.
* **summit_chat_dispatch** (memory #23) — same vault-PAT-to-GitHub-API pattern.
* **EG14 + K1-K4** (memory #22) — every build should pass EG14 before its PR
  is marked complete; that gate runs in the existing `eg14-summit-398.yml`
  workflow on the target repo, not here.
