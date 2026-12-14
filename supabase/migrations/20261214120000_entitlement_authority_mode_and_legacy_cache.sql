-- Entitlement model, Stage 4B (Revision 9): one reversible authority mode, write-through of the
-- legacy profile cache, the next-transition queue, the instrumented sweep and its 20-second job.
-- Source of truth: Stage 0 report F.1/F.3/F.5, the Stage 1 policy functions (unchanged here) and the
-- Stage 4A decision log (4A-D1 .. 4A-D15) in the Revision 9 report.
--
-- Safe while the mode is LEGACY, which is how this file leaves it:
--   * no profile row is written by applying this file (the queue column is added empty);
--   * the two legacy cache columns, subscription_tier and subscription_expires_at, are written by
--     the new code ONLY while the mode is the grants mode; in LEGACY mode the new triggers and the
--     sweep maintain nothing but the queue column and their own instrumentation;
--   * in LEGACY mode a failure inside that maintenance is downgraded to a warning and never fails
--     the statement that fired it.
-- The Stage 1 policy (compute, the writers, the wrappers) is not modified. No privilege, policy or
-- column of an existing table is changed except: one nullable column and one partial index on
-- public.profiles, four instrumentation columns on entitlement.sweep_runs, and the body of the
-- dormant Stage 1 sweep.

-- Fail fast instead of queueing behind a long transaction. Transaction-local; the function form is
-- used because the migration runner sends the statements of this file as one implicit transaction.
SELECT set_config('lock_timeout', '10s', true);

-- ---------------------------------------------------------------------------------------------
-- 1. Authority mode: one row, default LEGACY (4A-D1). Changed only by set_authority_mode below.
-- ---------------------------------------------------------------------------------------------
CREATE TABLE entitlement.authority (
  singleton  boolean PRIMARY KEY DEFAULT true,
  mode       text NOT NULL DEFAULT 'LEGACY',
  changed_at timestamptz NOT NULL DEFAULT now(),
  changed_by text NOT NULL DEFAULT 'migration',
  CONSTRAINT authority_single_row CHECK (singleton),
  CONSTRAINT authority_mode_known CHECK (mode IN ('LEGACY', 'GRANTS'))
);
INSERT INTO entitlement.authority (singleton) VALUES (true);

-- Append-only record of every mode switch, with the before/after legacy values of every profile
-- the switch transaction changed (the recoverable original values of 4A.3).
CREATE TABLE entitlement.authority_log (
  id               bigserial PRIMARY KEY,
  occurred_at      timestamptz NOT NULL DEFAULT now(),
  from_mode        text NOT NULL,
  to_mode          text NOT NULL,
  actor            text NOT NULL,
  reason           text NOT NULL,
  profiles_total   integer NOT NULL,
  profiles_changed integer NOT NULL,
  changes          jsonb NOT NULL
);

ALTER TABLE entitlement.authority     ENABLE ROW LEVEL SECURITY;
ALTER TABLE entitlement.authority_log ENABLE ROW LEVEL SECURITY;

CREATE FUNCTION entitlement.authority_guard()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND current_setting('entitlement.authority_switch', true) = 'on' THEN
    RETURN NEW;
  END IF;
  RAISE EXCEPTION 'entitlement.authority changes only through set_authority_mode (% rejected)', TG_OP USING ERRCODE = '55000';
END;
$$;
CREATE TRIGGER authority_guard
  BEFORE INSERT OR UPDATE OR DELETE ON entitlement.authority
  FOR EACH ROW EXECUTE FUNCTION entitlement.authority_guard();
CREATE TRIGGER authority_no_truncate
  BEFORE TRUNCATE ON entitlement.authority
  FOR EACH STATEMENT EXECUTE FUNCTION entitlement.authority_guard();
CREATE TRIGGER authority_log_immutable
  BEFORE UPDATE OR DELETE ON entitlement.authority_log
  FOR EACH ROW EXECUTE FUNCTION entitlement.events_immutable();

-- Read side. Raises when the mode cannot be read as exactly one known value, so the caller sees an
-- error (retryable) instead of a guessed mode.
CREATE FUNCTION entitlement.authority_mode()
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_rows integer;
  v_mode text;
BEGIN
  SELECT count(*), min(a.mode) INTO v_rows, v_mode FROM entitlement.authority a;
  IF v_rows IS DISTINCT FROM 1 OR v_mode IS NULL OR v_mode NOT IN ('LEGACY', 'GRANTS') THEN
    RAISE EXCEPTION 'entitlement authority mode is unreadable' USING ERRCODE = 'P0001';
  END IF;
  RETURN v_mode;
END;
$$;

-- Service-role-only public shim (same pattern as the Stage 2A writer wrappers): the private schema
-- stays unexposed, the edge gate reads the mode through this function on every paid request.
CREATE FUNCTION public.entitlement_authority_mode()
RETURNS text
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
  SELECT entitlement.authority_mode();
$$;

-- ---------------------------------------------------------------------------------------------
-- 2. Queue column (Stage 0 F.1 name) and its partial index. Nullable, no default: catalog-only.
-- ---------------------------------------------------------------------------------------------
ALTER TABLE public.profiles ADD COLUMN entitlement_next_transition_at timestamptz;
CREATE INDEX profiles_entitlement_next_transition_at_idx
  ON public.profiles (entitlement_next_transition_at)
  WHERE entitlement_next_transition_at IS NOT NULL;

-- ---------------------------------------------------------------------------------------------
-- 3. Sweep instrumentation (4A.6): mode of the run, skipped (locked) rows, failed rows, first error.
-- ---------------------------------------------------------------------------------------------
ALTER TABLE entitlement.sweep_runs
  ADD COLUMN authority_mode text,
  ADD COLUMN rows_skipped   integer NOT NULL DEFAULT 0,
  ADD COLUMN rows_failed    integer NOT NULL DEFAULT 0,
  ADD COLUMN error          text;

-- ---------------------------------------------------------------------------------------------
-- 4. The single cache writer (4A.5). Order matters: the profile row is locked FIRST, the clock and
-- the mode are read AFTER the lock is held. Two refreshes of one user are therefore serialized, the
-- later one always computes with a later clock, and it sees the committed mode.
-- p_now NULL = the lock-time clock (every production path). An explicit clock is for replay at or
-- before the present only; a future clock is refused.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION entitlement.refresh_profile_cache(
  p_user_id uuid,
  p_now timestamptz DEFAULT NULL,
  p_skip_locked boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_found         boolean;
  v_old_tier      text;
  v_old_exp       timestamptz;
  v_old_next      timestamptz;
  v_clock         timestamptz;
  v_now           timestamptz;
  v_authoritative boolean;
  v_state         entitlement.state;
  v_tier          text;
  v_exp           timestamptz;
  v_cache_changed boolean;
  v_queue_changed boolean;
BEGIN
  IF p_user_id IS NULL THEN
    RAISE EXCEPTION 'refresh_profile_cache: user id is required' USING ERRCODE = '22023';
  END IF;

  IF p_skip_locked THEN
    SELECT true, p.subscription_tier, p.subscription_expires_at, p.entitlement_next_transition_at
      INTO v_found, v_old_tier, v_old_exp, v_old_next
      FROM public.profiles p
     WHERE p.user_id = p_user_id
       FOR UPDATE SKIP LOCKED;
    IF v_found IS NULL THEN
      IF EXISTS (SELECT 1 FROM public.profiles p WHERE p.user_id = p_user_id) THEN
        RETURN jsonb_build_object('status', 'locked');
      END IF;
      RETURN jsonb_build_object('status', 'missing');
    END IF;
  ELSE
    SELECT true, p.subscription_tier, p.subscription_expires_at, p.entitlement_next_transition_at
      INTO v_found, v_old_tier, v_old_exp, v_old_next
      FROM public.profiles p
     WHERE p.user_id = p_user_id
       FOR UPDATE;
    IF v_found IS NULL THEN
      RETURN jsonb_build_object('status', 'missing');
    END IF;
  END IF;

  v_clock := clock_timestamp();
  IF p_now IS NOT NULL AND p_now > v_clock + interval '1 second' THEN
    RAISE EXCEPTION 'refresh_profile_cache: a future clock is not accepted' USING ERRCODE = '22023';
  END IF;
  v_now := COALESCE(p_now, v_clock);

  SELECT (a.mode = 'GRANTS') INTO v_authoritative FROM entitlement.authority a;
  v_authoritative := COALESCE(v_authoritative, false);

  v_state := entitlement.compute(p_user_id, v_now);
  v_tier  := CASE v_state.kind WHEN 'paid' THEN v_state.effective_tier WHEN 'trial' THEN 'trial' ELSE 'free' END;
  v_exp   := CASE WHEN v_state.kind = 'paid' THEN v_state.expires_at ELSE NULL END;

  v_queue_changed := v_old_next IS DISTINCT FROM v_state.next_transition_at;
  v_cache_changed := v_authoritative
                     AND (v_old_tier IS DISTINCT FROM v_tier OR v_old_exp IS DISTINCT FROM v_exp);

  IF v_cache_changed OR v_queue_changed THEN
    -- Marks the write below as the cache writer's own, so the profile trigger does not re-enter.
    PERFORM set_config('entitlement.cache_writer', 'on', true);
    IF v_cache_changed THEN
      UPDATE public.profiles p
         SET subscription_tier = v_tier,
             subscription_expires_at = v_exp,
             entitlement_next_transition_at = v_state.next_transition_at
       WHERE p.user_id = p_user_id;
    ELSE
      UPDATE public.profiles p
         SET entitlement_next_transition_at = v_state.next_transition_at
       WHERE p.user_id = p_user_id;
    END IF;
    PERFORM set_config('entitlement.cache_writer', 'off', true);
  END IF;

  RETURN jsonb_build_object(
    'status', 'refreshed',
    'authoritative', v_authoritative,
    'cache_changed', v_cache_changed,
    'queue_changed', v_queue_changed,
    'old', jsonb_build_object(
      'subscription_tier', v_old_tier,
      'subscription_expires_at', v_old_exp,
      'next_transition_at', v_old_next),
    'new', jsonb_build_object(
      'kind', v_state.kind,
      'subscription_tier', v_tier,
      'subscription_expires_at', v_exp,
      'next_transition_at', v_state.next_transition_at));
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- 5. Write-through on grant mutations: every writer of entitlement.grants (RC snapshot, transfer on
-- both owners, promo, manual, revoke, reactivate) refreshes its user inside the same transaction.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION entitlement.grants_cache_sync()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  BEGIN
    IF TG_OP <> 'INSERT' THEN
      PERFORM entitlement.refresh_profile_cache(OLD.user_id);
    END IF;
    IF TG_OP = 'INSERT' OR (TG_OP = 'UPDATE' AND NEW.user_id IS DISTINCT FROM OLD.user_id) THEN
      PERFORM entitlement.refresh_profile_cache(NEW.user_id);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    -- 4A-D6. Authoritative mode: the grant and its cache commit together or not at all.
    -- Otherwise the legacy columns are not ours to protect and the grant write must not fail.
    IF COALESCE((SELECT a.mode = 'GRANTS' FROM entitlement.authority a), false) THEN
      RAISE;
    END IF;
    RAISE WARNING 'entitlement queue maintenance skipped after a grant change (%: %)', SQLSTATE, SQLERRM;
  END;
  RETURN NULL;
END;
$$;
CREATE TRIGGER grants_cache_sync
  AFTER INSERT OR UPDATE OR DELETE ON entitlement.grants
  FOR EACH ROW EXECUTE FUNCTION entitlement.grants_cache_sync();

-- ---------------------------------------------------------------------------------------------
-- 6. Profile side: a new profile, a change of the trial inputs, or a write to the cache columns by
-- anything other than the cache writer. Column-scoped, so ordinary profile updates never fire it.
-- In the authoritative mode a foreign write to the two cache columns is undone first (4A-D5), so
-- the projection is computed from the tier text the cache writer last wrote, never from a value a
-- legacy writer or a client put there. The cache writer's own update is recognized by its marker
-- and returns at once: the trigger runs once per foreign statement and never re-enters.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION entitlement.profile_cache_sync()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF current_setting('entitlement.cache_writer', true) = 'on' THEN
    RETURN NULL;
  END IF;
  BEGIN
    IF TG_OP = 'UPDATE'
       AND (NEW.subscription_tier IS DISTINCT FROM OLD.subscription_tier
            OR NEW.subscription_expires_at IS DISTINCT FROM OLD.subscription_expires_at)
       AND COALESCE((SELECT a.mode = 'GRANTS' FROM entitlement.authority a), false) THEN
      PERFORM set_config('entitlement.cache_writer', 'on', true);
      UPDATE public.profiles p
         SET subscription_tier = OLD.subscription_tier,
             subscription_expires_at = OLD.subscription_expires_at
       WHERE p.user_id = NEW.user_id;
      PERFORM set_config('entitlement.cache_writer', 'off', true);
    END IF;
    PERFORM entitlement.refresh_profile_cache(NEW.user_id);
  EXCEPTION WHEN OTHERS THEN
    -- 4A-D6. A signup is never failed by cache maintenance; an update fails only in the
    -- authoritative mode, where a half-applied cache would be worse than a retry.
    IF TG_OP = 'UPDATE' AND COALESCE((SELECT a.mode = 'GRANTS' FROM entitlement.authority a), false) THEN
      RAISE;
    END IF;
    RAISE WARNING 'entitlement cache maintenance skipped for a profile change (%: %)', SQLSTATE, SQLERRM;
  END;
  RETURN NULL;
END;
$$;
CREATE TRIGGER profiles_entitlement_cache_sync
  AFTER INSERT OR UPDATE OF subscription_tier, subscription_expires_at, trial_expires_at, entitlement_next_transition_at
  ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION entitlement.profile_cache_sync();

-- ---------------------------------------------------------------------------------------------
-- 7. Sweep (replaces the dormant Stage 1 body; same signature and return type). Handles time-only
-- transitions: up to 500 due profiles per run through the partial index, oldest first, each in its
-- own subtransaction, a row locked by a concurrent writer skipped (that writer refreshes it
-- itself). One audit row per handled profile; the run records what it saw.
-- The scheduled call passes no clock: due rows are chosen and refreshed with the real clock. An
-- explicit clock (replay) is honoured at or before the present only.
-- max_lag_seconds = end of the run minus the oldest transition instant it handled (replay: the
-- supplied clock minus that instant), i.e. measured from the transition, not from the run start.
-- ---------------------------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION entitlement.sweep(p_now timestamptz DEFAULT now())
RETURNS entitlement.sweep_runs
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  c_batch   CONSTANT integer := 500;
  v_clock   timestamptz := clock_timestamp();
  v_live    boolean;
  v_cutoff  timestamptz;
  v_mode    text;
  v_run     entitlement.sweep_runs%ROWTYPE;
  v_row     record;
  v_res     jsonb;
  v_due     integer := 0;
  v_updated integer := 0;
  v_skipped integer := 0;
  v_failed  integer := 0;
  v_error   text := NULL;
  v_oldest  timestamptz := NULL;
  v_end     timestamptz;
BEGIN
  IF p_now IS NULL THEN
    RAISE EXCEPTION 'sweep: a clock is required' USING ERRCODE = '22023';
  END IF;
  IF p_now > v_clock + interval '1 second' THEN
    RAISE EXCEPTION 'sweep: a future clock is not accepted' USING ERRCODE = '22023';
  END IF;
  v_live   := (p_now = transaction_timestamp());
  v_cutoff := CASE WHEN v_live THEN v_clock ELSE p_now END;

  SELECT a.mode INTO v_mode FROM entitlement.authority a;

  INSERT INTO entitlement.sweep_runs (scheduled_for, started_at, authority_mode)
  VALUES (p_now, v_clock, v_mode)
  RETURNING * INTO v_run;

  FOR v_row IN
    SELECT p.user_id, p.entitlement_next_transition_at AS due_at
      FROM public.profiles p
     WHERE p.entitlement_next_transition_at IS NOT NULL
       AND p.entitlement_next_transition_at <= v_cutoff
     ORDER BY p.entitlement_next_transition_at
     LIMIT c_batch
  LOOP
    v_due := v_due + 1;
    BEGIN
      v_res := entitlement.refresh_profile_cache(v_row.user_id, CASE WHEN v_live THEN NULL ELSE p_now END, true);
      IF v_res->>'status' = 'refreshed' THEN
        v_updated := v_updated + 1;
        v_oldest  := LEAST(COALESCE(v_oldest, v_row.due_at), v_row.due_at);
        PERFORM entitlement.log_event(v_row.user_id, NULL, 'sweep_transition', 'sweep', v_run.run_id::text,
          v_res->'old',
          (v_res->'new') || jsonb_build_object('applied', v_res->'cache_changed', 'authoritative', v_res->'authoritative', 'due_at', v_row.due_at),
          CASE WHEN (v_res->>'authoritative')::boolean THEN 'time_transition' ELSE 'time_transition_shadow' END);
      ELSE
        v_skipped := v_skipped + 1;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_failed := v_failed + 1;
      v_error  := COALESCE(v_error, SQLSTATE || ' ' || SQLERRM);
    END;
  END LOOP;

  v_end := clock_timestamp();
  UPDATE entitlement.sweep_runs r
     SET finished_at = v_end,
         rows_due = v_due,
         rows_updated = v_updated,
         rows_skipped = v_skipped,
         rows_failed = v_failed,
         error = v_error,
         max_lag_seconds = CASE WHEN v_oldest IS NULL THEN NULL
                                ELSE EXTRACT(EPOCH FROM ((CASE WHEN v_live THEN v_end ELSE p_now END) - v_oldest)) END
   WHERE r.run_id = v_run.run_id
  RETURNING * INTO v_run;

  -- Bounded instrumentation (4A-D10): about once an hour, drop run records older than 14 days,
  -- here and in the scheduler's own log for this job. Never fails the run.
  IF v_live AND v_run.run_id % 180 = 0 THEN
    BEGIN
      DELETE FROM entitlement.sweep_runs r WHERE r.started_at < v_clock - interval '14 days';
      DELETE FROM cron.job_run_details d
       WHERE d.end_time < v_clock - interval '14 days'
         AND d.jobid IN (SELECT j.jobid FROM cron.job j WHERE j.jobname = 'entitlement-sweep');
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;
  END IF;

  RETURN v_run;
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- 8. The one switch (4A.2, 4A.3). Owner only. One transaction: table lock on profiles (no profile
-- write and no row lock can interleave), mode row locked, mode written, every profile re-projected,
-- one audit row with the before/after legacy values of every profile it changed.
--   LEGACY -> grants mode: the mode is written first, then every profile is projected (this also
--     initializes the queue for profiles that never had a grant write since the column was added).
--   grants mode -> LEGACY: every profile is projected one last time, then the mode is written, so
--     the legacy columns hold the grant truth as of the switch and nothing stale is replayed.
-- It never touches a grant, an audit event of a grant, or revenuecat_customer_id.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION entitlement.set_authority_mode(p_mode text, p_actor text, p_reason text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_from    text;
  v_row     record;
  v_res     jsonb;
  v_total   integer := 0;
  v_changed integer := 0;
  v_changes jsonb := '[]'::jsonb;
  v_log_id  bigint;
BEGIN
  IF p_mode IS NULL OR p_mode NOT IN ('LEGACY', 'GRANTS') THEN
    RAISE EXCEPTION 'set_authority_mode: unknown mode %', p_mode USING ERRCODE = '22023';
  END IF;
  IF p_actor IS NULL OR btrim(p_actor) = '' OR p_reason IS NULL OR btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'set_authority_mode: actor and reason are required' USING ERRCODE = '22023';
  END IF;

  PERFORM set_config('lock_timeout', '5s', true);
  LOCK TABLE public.profiles IN EXCLUSIVE MODE;

  SELECT a.mode INTO v_from FROM entitlement.authority a FOR UPDATE;
  IF v_from IS NULL THEN
    RAISE EXCEPTION 'set_authority_mode: the authority row is missing' USING ERRCODE = 'P0001';
  END IF;
  IF v_from = p_mode THEN
    RETURN jsonb_build_object('changed', false, 'mode', v_from);
  END IF;

  IF p_mode = 'GRANTS' THEN
    PERFORM set_config('entitlement.authority_switch', 'on', true);
    UPDATE entitlement.authority a SET mode = p_mode, changed_at = clock_timestamp(), changed_by = p_actor;
    PERFORM set_config('entitlement.authority_switch', 'off', true);
  END IF;

  FOR v_row IN SELECT p.user_id FROM public.profiles p ORDER BY p.user_id LOOP
    v_total := v_total + 1;
    v_res := entitlement.refresh_profile_cache(v_row.user_id);
    IF (v_res->>'cache_changed')::boolean THEN
      v_changed := v_changed + 1;
      v_changes := v_changes || jsonb_build_array(jsonb_build_object(
        'user_id', v_row.user_id, 'before', v_res->'old', 'after', v_res->'new'));
    END IF;
  END LOOP;

  IF p_mode = 'LEGACY' THEN
    PERFORM set_config('entitlement.authority_switch', 'on', true);
    UPDATE entitlement.authority a SET mode = p_mode, changed_at = clock_timestamp(), changed_by = p_actor;
    PERFORM set_config('entitlement.authority_switch', 'off', true);
  END IF;

  INSERT INTO entitlement.authority_log (from_mode, to_mode, actor, reason, profiles_total, profiles_changed, changes)
  VALUES (v_from, p_mode, p_actor, p_reason, v_total, v_changed, v_changes)
  RETURNING id INTO v_log_id;

  RETURN jsonb_build_object('changed', true, 'from', v_from, 'mode', p_mode, 'log_id', v_log_id,
    'profiles_total', v_total, 'profiles_changed', v_changed);
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- 9. Observable report for the scheduler (4A.6). Read-only. Owner only.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION entitlement.sweep_health(p_window interval DEFAULT interval '10 minutes')
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_clock       timestamptz := clock_timestamp();
  v_runs        integer;
  v_failed_rows integer;
  v_error_runs  integer;
  v_last_start  timestamptz;
  v_max_gap     numeric;
  v_max_lag     numeric;
  v_overdue     integer;
  v_depth       integer;
  v_next_due    timestamptz;
  v_jobs        integer := NULL;
  v_active      boolean := NULL;
  v_schedule    text := NULL;
  v_cron_failed integer := NULL;
  v_last_age    numeric;
BEGIN
  SELECT count(*), COALESCE(sum(r.rows_failed), 0), count(*) FILTER (WHERE r.error IS NOT NULL OR r.finished_at IS NULL),
         max(r.max_lag_seconds)
    INTO v_runs, v_failed_rows, v_error_runs, v_max_lag
    FROM entitlement.sweep_runs r
   WHERE r.started_at >= v_clock - p_window;

  SELECT max(r.started_at) INTO v_last_start FROM entitlement.sweep_runs r;

  SELECT max(g.gap) INTO v_max_gap
    FROM (SELECT EXTRACT(EPOCH FROM (r.started_at - lag(r.started_at) OVER (ORDER BY r.started_at))) AS gap
            FROM entitlement.sweep_runs r
           WHERE r.started_at >= v_clock - p_window) g;

  SELECT count(*) FILTER (WHERE p.entitlement_next_transition_at <= v_clock - interval '60 seconds'),
         count(*), min(p.entitlement_next_transition_at)
    INTO v_overdue, v_depth, v_next_due
    FROM public.profiles p
   WHERE p.entitlement_next_transition_at IS NOT NULL;

  BEGIN
    SELECT count(*), bool_and(j.active), min(j.schedule)
      INTO v_jobs, v_active, v_schedule
      FROM cron.job j
     WHERE j.jobname = 'entitlement-sweep';
    SELECT count(*) INTO v_cron_failed
      FROM cron.job_run_details d
     WHERE d.start_time >= v_clock - p_window
       AND d.status = 'failed'
       AND d.jobid IN (SELECT j.jobid FROM cron.job j WHERE j.jobname = 'entitlement-sweep');
  EXCEPTION WHEN OTHERS THEN
    v_jobs := NULL;
  END;

  v_last_age := EXTRACT(EPOCH FROM (v_clock - v_last_start));

  RETURN jsonb_build_object(
    'at', v_clock,
    'mode', (SELECT a.mode FROM entitlement.authority a),
    'window_seconds', EXTRACT(EPOCH FROM p_window),
    'job_count', v_jobs,
    'job_active', v_active,
    'job_schedule', v_schedule,
    'scheduler_failed_runs', v_cron_failed,
    'runs', v_runs,
    'runs_with_error', v_error_runs,
    'rows_failed', v_failed_rows,
    'last_run_age_seconds', v_last_age,
    'max_gap_seconds', v_max_gap,
    'max_lag_seconds', v_max_lag,
    'queue_depth', v_depth,
    'next_due', v_next_due,
    'overdue_over_60s', v_overdue,
    'healthy', (COALESCE(v_jobs, 0) = 1 AND COALESCE(v_active, false)
                AND v_last_age IS NOT NULL AND v_last_age <= 60
                AND COALESCE(v_max_lag, 0) <= 60
                AND v_overdue = 0 AND v_failed_rows = 0 AND v_error_runs = 0
                AND COALESCE(v_cron_failed, 0) = 0));
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- 10. Privileges (Stage 0 F.3, 4A-D11). The new tables and their sequence carry no app-role
-- privilege; the internal functions are owner only; the mode reader is service_role only.
-- The Stage 1 privileges of entitlement.sweep(timestamptz) are left as they are.
-- ---------------------------------------------------------------------------------------------
REVOKE ALL ON TABLE entitlement.authority FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON TABLE entitlement.authority_log FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON SEQUENCE entitlement.authority_log_id_seq FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION entitlement.authority_guard() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION entitlement.refresh_profile_cache(uuid, timestamptz, boolean) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION entitlement.grants_cache_sync() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION entitlement.profile_cache_sync() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION entitlement.set_authority_mode(text, text, text) FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION entitlement.sweep_health(interval) FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION entitlement.authority_mode() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION entitlement.authority_mode() TO service_role;
REVOKE ALL ON FUNCTION public.entitlement_authority_mode() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.entitlement_authority_mode() TO service_role;

-- ---------------------------------------------------------------------------------------------
-- 11. Scheduler (R9.4, 4A-D10): the extension and exactly one named 20-second job. Scheduling by
-- name replaces a job of the same name, so it cannot be duplicated. Other jobs are not touched.
-- ---------------------------------------------------------------------------------------------
CREATE EXTENSION IF NOT EXISTS pg_cron WITH SCHEMA pg_catalog;
SELECT cron.schedule('entitlement-sweep', '20 seconds', 'SELECT entitlement.sweep()');

-- ---------------------------------------------------------------------------------------------
-- 12. Post-conditions. Any failure aborts the whole file.
-- ---------------------------------------------------------------------------------------------
DO $$
DECLARE
  v_jobs integer;
BEGIN
  IF entitlement.authority_mode() <> 'LEGACY' THEN
    RAISE EXCEPTION 'stage 4B: the mode must be LEGACY after installation';
  END IF;
  IF EXISTS (SELECT 1 FROM public.profiles p WHERE p.entitlement_next_transition_at IS NOT NULL) THEN
    RAISE EXCEPTION 'stage 4B: installation must not write any profile row';
  END IF;
  SELECT count(*) INTO v_jobs
    FROM cron.job j
   WHERE j.jobname = 'entitlement-sweep' AND j.schedule = '20 seconds' AND j.active
     AND j.command = 'SELECT entitlement.sweep()' AND j.database = current_database();
  IF v_jobs <> 1 OR (SELECT count(*) FROM cron.job j WHERE j.jobname = 'entitlement-sweep') <> 1 THEN
    RAISE EXCEPTION 'stage 4B: expected exactly one entitlement-sweep job, found %', v_jobs;
  END IF;
  IF has_schema_privilege('anon', 'cron', 'USAGE') OR has_schema_privilege('authenticated', 'cron', 'USAGE')
     OR has_schema_privilege('service_role', 'cron', 'USAGE') THEN
    RAISE EXCEPTION 'stage 4B: schema cron must not be usable by an app role';
  END IF;
  IF has_function_privilege('anon', 'public.entitlement_authority_mode()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.entitlement_authority_mode()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'entitlement.set_authority_mode(text, text, text)', 'EXECUTE')
     OR has_function_privilege('service_role', 'entitlement.set_authority_mode(text, text, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'stage 4B: an app role holds a privilege it must not have';
  END IF;
END;
$$;
