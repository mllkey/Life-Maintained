-- Entitlement model, Stage 4D (Revision 10.1, decisions L6 and L7): atomic promo redemption for the
-- grants mode, with the grant's start taken from the database clock.
--
-- Why SQL: the edge function redeems a code with several separate calls (use counter, redemption
-- row, legacy profile write, then the grant). In the grants mode the legacy profile write is not
-- authoritative, so a failure or an interruption between those calls could answer success for a
-- promo that grants nothing, and the grant started at the edge function's clock, which can run
-- ahead of this database. One function, one transaction: validate, count the use, record the
-- redemption, issue its grant (whose row trigger projects the legacy cache), verify, return.
-- Either all of it commits or none of it does.
--
-- Additive only. No existing function, table, policy, privilege or default privilege is changed;
-- the Stage 1 policy and writers are called as they are. The new functions do nothing unless the
-- authority mode is the grants mode, so installing them while the mode is LEGACY changes nothing.

-- ---------------------------------------------------------------------------------------------
-- 1. The redemption. Lock order: the caller's profile row first (serializes this user's
-- redemptions, every cache refresh of this user and the mode switch, which takes the table lock),
-- then the code row (serializes the use counter). The mode is read after the profile lock is held,
-- so it is the committed mode for the whole transaction.
--
-- Result: jsonb with a status. Only 'redeemed' has written anything new; every other status is a
-- refusal that leaves the code, its counter and the caller's entitlement as they were:
--   redeemed | already_used | expired | usage_limit | invalid_config | lower_tier | not_found
--   | no_profile | mode_not_grants
-- The checks run in the order the edge function has always applied them.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION entitlement.redeem_promo_code(
  p_user_id uuid,
  p_promo_code_id uuid,
  p_actor text DEFAULT 'apply-promo-code')
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_locked   boolean;
  v_mode     text;
  v_code     record;
  v_prior    uuid;
  v_state    entitlement.state;
  v_rank_now integer;
  v_rank_new integer;
  v_red      record;
  v_cache    record;
  v_clock    timestamptz;
BEGIN
  IF p_user_id IS NULL OR p_promo_code_id IS NULL OR p_actor IS NULL OR btrim(p_actor) = '' THEN
    RAISE EXCEPTION 'promo redemption: user, code and actor are required' USING ERRCODE = '22023';
  END IF;

  SELECT true INTO v_locked
    FROM public.profiles p
   WHERE p.user_id = p_user_id
     FOR UPDATE;
  IF v_locked IS NULL THEN
    RETURN jsonb_build_object('status', 'no_profile');
  END IF;

  SELECT min(a.mode) INTO v_mode FROM entitlement.authority a HAVING count(*) = 1;
  IF v_mode IS DISTINCT FROM 'GRANTS' THEN
    RETURN jsonb_build_object('status', 'mode_not_grants');
  END IF;

  SELECT c.id, c.tier, c.duration_days, c.max_uses, c.current_uses, c.expires_at
    INTO v_code
    FROM public.promo_codes c
   WHERE c.id = p_promo_code_id
     FOR UPDATE;
  IF v_code.id IS NULL THEN
    RETURN jsonb_build_object('status', 'not_found');
  END IF;

  SELECT r.id INTO v_prior
    FROM public.promo_redemptions r
   WHERE r.promo_code_id = v_code.id AND r.user_id = p_user_id;

  -- A redemption this caller already holds (for example one recorded before the cutover whose
  -- grant was never issued) gets its grant now. Idempotent per redemption. It never turns a refusal
  -- into a success, so a failure here is contained and the refusal below is still returned.
  IF v_prior IS NOT NULL THEN
    BEGIN
      PERFORM entitlement.issue_promo_grant(v_prior, p_actor);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'promo redemption: grant of an earlier redemption not issued (%: %)', SQLSTATE, SQLERRM;
    END;
  END IF;

  IF v_code.expires_at IS NOT NULL AND v_code.expires_at < now() THEN
    RETURN jsonb_build_object('status', 'expired');
  END IF;
  IF v_code.current_uses >= COALESCE(v_code.max_uses, 999999) THEN
    RETURN jsonb_build_object('status', 'usage_limit');
  END IF;
  IF v_code.tier IS NULL OR v_code.tier NOT IN ('personal', 'pro', 'business')
     OR v_code.duration_days IS NULL OR v_code.duration_days <= 0 THEN
    RETURN jsonb_build_object('status', 'invalid_config');
  END IF;
  IF v_prior IS NOT NULL THEN
    RETURN jsonb_build_object('status', 'already_used');
  END IF;

  -- A code never replaces a higher tier the caller holds right now (grant truth at this instant).
  v_state := entitlement.compute(p_user_id, clock_timestamp());
  v_rank_now := CASE WHEN v_state.kind = 'paid'
                     THEN CASE v_state.effective_tier WHEN 'business' THEN 3 WHEN 'pro' THEN 2 WHEN 'personal' THEN 1 ELSE 0 END
                     ELSE 0 END;
  v_rank_new := CASE v_code.tier WHEN 'business' THEN 3 WHEN 'pro' THEN 2 ELSE 1 END;
  IF v_rank_new < v_rank_now THEN
    RETURN jsonb_build_object('status', 'lower_tier', 'current_tier', v_state.effective_tier);
  END IF;

  UPDATE public.promo_codes c
     SET current_uses = c.current_uses + 1
   WHERE c.id = v_code.id;

  -- redeemed_at is this transaction's database time, never a caller's clock: the grant starts at
  -- redeemed_at, so it is valid for every reader from the moment this transaction commits.
  INSERT INTO public.promo_redemptions (promo_code_id, user_id, redeemed_at)
  VALUES (v_code.id, p_user_id, now())
  RETURNING id, redeemed_at INTO v_red;

  -- The existing writer: one grant per redemption plus its audit row. Its row trigger refreshes
  -- the legacy cache of this user in this same transaction.
  PERFORM entitlement.issue_promo_grant(v_red.id, p_actor);

  -- Nothing is reported as redeemed unless the grant is live now and the cache shows it.
  v_clock := clock_timestamp();
  v_state := entitlement.compute(p_user_id, v_clock);
  SELECT p.subscription_tier, p.subscription_expires_at INTO v_cache
    FROM public.profiles p
   WHERE p.user_id = p_user_id;
  IF v_state.kind IS DISTINCT FROM 'paid'
     OR (CASE v_state.effective_tier WHEN 'business' THEN 3 WHEN 'pro' THEN 2 WHEN 'personal' THEN 1 ELSE 0 END) < v_rank_new
     OR NOT EXISTS (
          SELECT 1 FROM entitlement.grants g
           WHERE g.user_id = p_user_id AND g.source = 'promo' AND g.external_ref = v_red.id::text
             AND g.revoked_at IS NULL AND g.starts_at <= v_clock AND g.expires_at > v_clock)
     OR v_cache.subscription_tier IS DISTINCT FROM v_state.effective_tier
     OR v_cache.subscription_expires_at IS DISTINCT FROM v_state.expires_at THEN
    RAISE EXCEPTION 'promo redemption: the grant or its cache projection is not effective (nothing committed)' USING ERRCODE = 'P0001';
  END IF;

  RETURN jsonb_build_object(
    'status', 'redeemed',
    'tier', v_code.tier,
    'duration_days', v_code.duration_days,
    'redemption_id', v_red.id,
    'redeemed_at', v_red.redeemed_at,
    'effective_tier', v_state.effective_tier,
    'expires_at', v_state.expires_at);
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- 2. Service-role-only public shim (the Stage 2A wrapper pattern): the private schema stays
-- unexposed. SECURITY INVOKER, so it cannot widen access beyond the private function's grantees.
-- ---------------------------------------------------------------------------------------------
CREATE FUNCTION public.redeem_promo_code(
  p_user_id uuid,
  p_promo_code_id uuid,
  p_actor text DEFAULT 'apply-promo-code')
RETURNS jsonb
LANGUAGE sql
SET search_path = ''
AS $$
  SELECT entitlement.redeem_promo_code(p_user_id, p_promo_code_id, p_actor);
$$;

-- ---------------------------------------------------------------------------------------------
-- 3. Privileges (Stage 0 F.3). Explicit on both exact signatures; the public-schema default ACL
-- would otherwise give anon and authenticated EXECUTE on the shim.
-- ---------------------------------------------------------------------------------------------
REVOKE ALL ON FUNCTION entitlement.redeem_promo_code(uuid, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION entitlement.redeem_promo_code(uuid, uuid, text) TO service_role;
REVOKE ALL ON FUNCTION public.redeem_promo_code(uuid, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.redeem_promo_code(uuid, uuid, text) TO service_role;

-- ---------------------------------------------------------------------------------------------
-- 4. Post-conditions. Any failure aborts the whole file.
-- ---------------------------------------------------------------------------------------------
DO $$
BEGIN
  IF has_function_privilege('anon', 'public.redeem_promo_code(uuid, uuid, text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public.redeem_promo_code(uuid, uuid, text)', 'EXECUTE')
     OR has_function_privilege('public', 'public.redeem_promo_code(uuid, uuid, text)', 'EXECUTE')
     OR has_function_privilege('anon', 'entitlement.redeem_promo_code(uuid, uuid, text)', 'EXECUTE')
     OR has_function_privilege('authenticated', 'entitlement.redeem_promo_code(uuid, uuid, text)', 'EXECUTE')
     OR has_function_privilege('public', 'entitlement.redeem_promo_code(uuid, uuid, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'stage 4D: a client role can execute the promo redemption';
  END IF;
  IF NOT has_function_privilege('service_role', 'public.redeem_promo_code(uuid, uuid, text)', 'EXECUTE')
     OR NOT has_function_privilege('service_role', 'entitlement.redeem_promo_code(uuid, uuid, text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'stage 4D: service_role cannot execute the promo redemption';
  END IF;
END;
$$;
