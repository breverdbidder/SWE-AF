-- ============================================================================
-- SWE-AF Factory — Everest Capital USA edition
-- Migration: 20260517_swe_af_factory.sql
--
-- Replaces SWE-AF's local .artifacts/ checkpoint store with Supabase, so that
-- (a) builds survive the 6-hour GHA runner cap via checkpoint/resume,
-- (b) cost is enforced server-side ($10/task cap per COST V2 Apr26+May17),
-- (c) Ariel can read state from chat / Vault dashboards in real time, and
-- (d) the GHA runner is fully stateless — no persistent VM required.
--
-- This migration is idempotent: re-runnable on the same project without harm.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- Tables
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.swe_af_builds (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  target_repo     text NOT NULL,
  goal            text NOT NULL,
  status          text NOT NULL DEFAULT 'queued'
                  CHECK (status IN ('queued','running','completed','failed','quarantined','cancelled')),
  runtime         text NOT NULL DEFAULT 'claude_code',
  models_config   jsonb NOT NULL DEFAULT '{}'::jsonb,
  requested_by    text NOT NULL,
  requested_at    timestamptz NOT NULL DEFAULT now(),
  started_at      timestamptz,
  finished_at     timestamptz,
  cost_usd        numeric(10,4) NOT NULL DEFAULT 0,
  pr_url          text,
  dag_json        jsonb,
  gha_run_id      text,
  notes           text
);

CREATE INDEX IF NOT EXISTS idx_swe_af_builds_status        ON public.swe_af_builds(status);
CREATE INDEX IF NOT EXISTS idx_swe_af_builds_requested_at  ON public.swe_af_builds(requested_at DESC);

CREATE TABLE IF NOT EXISTS public.swe_af_issues (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  build_id        uuid NOT NULL REFERENCES public.swe_af_builds(id) ON DELETE CASCADE,
  issue_name      text NOT NULL,
  role            text NOT NULL,
  status          text NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending','running','approved','blocked','fixed','abandoned')),
  parents         jsonb NOT NULL DEFAULT '[]'::jsonb,
  hardness        text,
  retry_count     int  NOT NULL DEFAULT 0,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  UNIQUE (build_id, issue_name)
);

CREATE INDEX IF NOT EXISTS idx_swe_af_issues_build ON public.swe_af_issues(build_id);

CREATE TABLE IF NOT EXISTS public.swe_af_checkpoints (
  id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  build_id        uuid NOT NULL REFERENCES public.swe_af_builds(id) ON DELETE CASCADE,
  iteration_id    text NOT NULL,
  stage_name      text NOT NULL,
  payload         jsonb NOT NULL,
  created_at      timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_swe_af_checkpoints_build      ON public.swe_af_checkpoints(build_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_swe_af_checkpoints_iteration  ON public.swe_af_checkpoints(iteration_id);

-- ----------------------------------------------------------------------------
-- RLS — read for authenticated, writes only via service_role (which bypasses RLS)
-- ----------------------------------------------------------------------------

ALTER TABLE public.swe_af_builds       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.swe_af_issues       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.swe_af_checkpoints  ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS swe_af_builds_read       ON public.swe_af_builds;
DROP POLICY IF EXISTS swe_af_issues_read       ON public.swe_af_issues;
DROP POLICY IF EXISTS swe_af_checkpoints_read  ON public.swe_af_checkpoints;

CREATE POLICY swe_af_builds_read       ON public.swe_af_builds      FOR SELECT TO authenticated USING (true);
CREATE POLICY swe_af_issues_read       ON public.swe_af_issues      FOR SELECT TO authenticated USING (true);
CREATE POLICY swe_af_checkpoints_read  ON public.swe_af_checkpoints FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- Cost guard: auto-quarantine builds exceeding $10/task cap
-- (memory #18 COST V2 Apr26+May17 — pre-flight, auto-quarantine, NEVER ask)
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.swe_af_enforce_cost_cap()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF NEW.cost_usd > 10
     AND NEW.status NOT IN ('completed','failed','quarantined','cancelled') THEN
    NEW.status := 'quarantined';
    NEW.notes  := COALESCE(NEW.notes || E'\n','') ||
                  '[COST_CAP] Auto-quarantined at $' || NEW.cost_usd::text ||
                  ' (cap $10/task per COST V2 Apr26+May17)';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_swe_af_cost_cap ON public.swe_af_builds;
CREATE TRIGGER trg_swe_af_cost_cap
  BEFORE UPDATE ON public.swe_af_builds
  FOR EACH ROW EXECUTE FUNCTION public.swe_af_enforce_cost_cap();

-- ----------------------------------------------------------------------------
-- Dispatch: chat → MCP → swe_af_dispatch → GHA repository_dispatch
-- Mirrors the summit_chat_dispatch pattern (memory #23).
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.swe_af_dispatch(
  p_target_repo   text,
  p_goal          text,
  p_requested_by  text   DEFAULT 'ariel-chat',
  p_runtime       text   DEFAULT 'claude_code',
  p_models_config jsonb  DEFAULT '{}'::jsonb
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, extensions, vault
AS $$
DECLARE
  v_build_id uuid;
  v_token    text;
  v_response extensions.http_response;
BEGIN
  -- R3 cap: max 10 concurrent open builds (memory #6)
  IF (SELECT count(*) FROM public.swe_af_builds WHERE status IN ('queued','running')) >= 10 THEN
    RAISE EXCEPTION 'R3 cap: 10 open SWE-AF builds already running. Resolve first.';
  END IF;

  INSERT INTO public.swe_af_builds (target_repo, goal, requested_by, runtime, models_config)
  VALUES (p_target_repo, p_goal, p_requested_by, p_runtime, p_models_config)
  RETURNING id INTO v_build_id;

  SELECT decrypted_secret INTO v_token
    FROM vault.decrypted_secrets WHERE name = 'everest_gh_pat';

  IF v_token IS NULL THEN
    UPDATE public.swe_af_builds
       SET status='failed', notes='everest_gh_pat missing from vault'
     WHERE id = v_build_id;
    RAISE EXCEPTION 'everest_gh_pat not in vault';
  END IF;

  SELECT * INTO v_response FROM extensions.http((
    'POST',
    'https://api.github.com/repos/breverdbidder/SWE-AF/dispatches',
    ARRAY[
      extensions.http_header('Authorization',         'Bearer ' || v_token),
      extensions.http_header('Accept',                'application/vnd.github+json'),
      extensions.http_header('X-GitHub-Api-Version',  '2022-11-28'),
      extensions.http_header('User-Agent',            'everest-swe-af-dispatch')
    ],
    'application/json',
    json_build_object(
      'event_type', 'swe-af-build',
      'client_payload', json_build_object(
        'build_id',      v_build_id::text,
        'target_repo',   p_target_repo,
        'goal',          p_goal,
        'runtime',       p_runtime,
        'models_config', p_models_config
      )
    )::text
  )::extensions.http_request);

  IF v_response.status <> 204 THEN
    UPDATE public.swe_af_builds
       SET status='failed',
           notes='GHA dispatch failed: HTTP ' || v_response.status || ' ' ||
                 COALESCE(v_response.content,'')
     WHERE id = v_build_id;
    RAISE EXCEPTION 'GHA dispatch failed: % %', v_response.status, v_response.content;
  END IF;

  UPDATE public.swe_af_builds
     SET status='running', started_at=now()
   WHERE id = v_build_id;

  RETURN v_build_id;
END;
$$;

GRANT EXECUTE ON FUNCTION public.swe_af_dispatch(text,text,text,text,jsonb)
  TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- Dashboard view (read-only, indexed-friendly)
-- ----------------------------------------------------------------------------

CREATE OR REPLACE VIEW public.swe_af_dashboard AS
SELECT
  b.id,
  b.target_repo,
  b.goal,
  b.status,
  b.runtime,
  b.cost_usd,
  b.pr_url,
  b.requested_by,
  b.requested_at,
  b.started_at,
  b.finished_at,
  EXTRACT(EPOCH FROM (COALESCE(b.finished_at, now()) - b.started_at))::int AS duration_sec,
  (SELECT count(*) FROM public.swe_af_issues       i WHERE i.build_id = b.id) AS issue_count,
  (SELECT count(*) FROM public.swe_af_checkpoints  c WHERE c.build_id = b.id) AS checkpoint_count,
  b.gha_run_id,
  b.notes
FROM public.swe_af_builds b
ORDER BY b.requested_at DESC;

GRANT SELECT ON public.swe_af_dashboard TO authenticated, service_role;
