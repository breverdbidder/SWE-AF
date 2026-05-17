"""Mirror SWE-AF coding-loop artifacts to Supabase.

This module is opt-in. Default SWE-AF behavior (write JSON to ``.artifacts/``)
is unchanged unless the environment selects the Supabase backend.

Activation
----------
Set ``SWE_AF_CHECKPOINT_BACKEND=supabase`` and provide:

  SWE_AF_SUPABASE_URL          e.g. https://abc.supabase.co
  SWE_AF_SUPABASE_SERVICE_KEY  PostgREST service-role JWT
  SWE_AF_BUILD_ID              uuid of the parent ``swe_af_builds`` row

Design constraints
------------------
* **Stdlib only** — no new dependencies; ``urllib`` keeps Docker image lean.
* **Fail-silent** — checkpoint mirroring MUST NEVER block a build. A 5xx from
  Supabase, a dead connection, or a missing env var are all swallowed.
* **Idempotent at the row level** — PostgREST POST inserts a new row each call;
  callers should treat ``id`` as ephemeral and use ``(build_id, iteration_id,
  stage_name)`` for dedup in queries.
* **Cred hygiene** — the service key is read from the environment per request
  and never logged. Per Everest CRED_HYGIENE (memory #25).
"""
from __future__ import annotations

import json
import os
import urllib.error
import urllib.request
from typing import Any, Mapping


_BACKEND_ENV = "SWE_AF_CHECKPOINT_BACKEND"
_URL_ENV = "SWE_AF_SUPABASE_URL"
_KEY_ENV = "SWE_AF_SUPABASE_SERVICE_KEY"
_BUILD_ENV = "SWE_AF_BUILD_ID"
_TIMEOUT_SECONDS = 10


def _enabled() -> bool:
    return os.getenv(_BACKEND_ENV, "").strip().lower() == "supabase"


def mirror_artifact(
    *,
    iteration_id: str,
    stage: str,
    payload: Mapping[str, Any],
    build_id: str | None = None,
) -> None:
    """POST a coding-loop artifact to ``public.swe_af_checkpoints``.

    Parameters mirror ``swe_af.execution.coding_loop._save_artifact``:
        iteration_id: per-issue iteration identifier
        stage:        coder | qa | review | synthesis (free-form, captured verbatim)
        payload:      JSON-serializable result dict
        build_id:     explicit override; otherwise read from SWE_AF_BUILD_ID env

    Returns:
        None. Failures are logged to stderr only when ``SWE_AF_DEBUG`` is set.
    """
    if not _enabled():
        return

    url = os.environ.get(_URL_ENV)
    key = os.environ.get(_KEY_ENV)
    bid = build_id or os.environ.get(_BUILD_ENV)
    if not (url and key and bid):
        return

    try:
        body = json.dumps(
            {
                "build_id": bid,
                "iteration_id": iteration_id,
                "stage_name": stage,
                "payload": dict(payload),
            },
            default=str,
        ).encode("utf-8")
    except (TypeError, ValueError):
        return  # payload not serializable — never block the build

    req = urllib.request.Request(
        url.rstrip("/") + "/rest/v1/swe_af_checkpoints",
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "apikey": key,
            "Authorization": "Bearer " + key,
            "Prefer": "return=minimal",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=_TIMEOUT_SECONDS) as _resp:
            return
    except (urllib.error.URLError, urllib.error.HTTPError, TimeoutError, OSError):
        if os.getenv("SWE_AF_DEBUG"):
            import sys
            import traceback

            print("[supabase_checkpoint] mirror failed", file=sys.stderr)
            traceback.print_exc()
        return


__all__ = ["mirror_artifact"]
