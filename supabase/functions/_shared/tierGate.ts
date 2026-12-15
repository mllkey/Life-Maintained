// Premium gate for AI edge functions. Mirrors lib/subscription.ts hasActivePremium
// truth table on the server. Throws PremiumGateError (status 403) if the caller
// is not on an active paid tier and not in an unexpired trial.
//
// NOTE: A null subscription_expires_at on a paid tier is treated as NOT premium.
// This matches lib/subscription.ts hasActivePremium and the reserve_receipt_scan
// RPC. There is no lifetime tier in this product — every paid tier carries an
// expiration that the RevenueCat webhook keeps current.
//
// Must be called with the admin (service-role) supabase client so RLS does
// not block the profiles read.

import type { SupabaseClient } from "npm:@supabase/supabase-js@2.98.0";

export class PremiumGateError extends Error {
  status = 403;
  constructor(message = "This feature requires a paid subscription.") {
    super(message);
    this.name = "PremiumGateError";
  }
}

const PAID_TIERS = ["personal", "pro", "business"];

// Authority mode (entitlement cutover, Stage 4D). One server-owned value decides which source this
// gate reads, fetched on every call and never cached:
//   LEGACY  the profile columns, exactly the check below (unchanged, including its 403 answers);
//   GRANTS  the computed grant entitlement of the verified user id, read through the
//           service-role-only database function.
// A fault of the authority itself (the mode cannot be read or is not one of the two values, or in
// the grants mode the entitlement read fails or returns something unusable) is retryable: the same
// error class is thrown with status 503, so every handler that already returns this error's own
// status answers 503 with no handler change. It is never answered 403 and never falls back to the
// legacy columns.
type AuthorityMode = "LEGACY" | "GRANTS";

const UNVERIFIED_MESSAGE = "Could not verify your subscription. Please try again.";

function authorityUnavailable(detail: string): PremiumGateError {
  console.error("[premium-check] authority unavailable:", detail);
  const err = new PremiumGateError(UNVERIFIED_MESSAGE);
  err.status = 503;
  return err;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && Array.isArray(value) === false;
}

function thrownText(e: unknown): string {
  return e instanceof Error ? e.message : "exception";
}

async function readAuthorityMode(adminClient: SupabaseClient): Promise<AuthorityMode> {
  let value: unknown;
  try {
    const res = await adminClient.rpc("entitlement_authority_mode");
    if (res.error) throw authorityUnavailable(`mode read failed: ${res.error.message}`);
    value = res.data;
  } catch (e) {
    if (e instanceof PremiumGateError) throw e;
    throw authorityUnavailable(`mode read threw: ${thrownText(e)}`);
  }
  if (value === "LEGACY" || value === "GRANTS") return value;
  throw authorityUnavailable("mode value not recognized");
}

// Grants mode: allowed for a paid grant of any tier or a running trial (the same access the legacy
// check gives), 403 for a verified free result, 503 for anything that is not a coherent result.
async function requireGrantAccess(adminClient: SupabaseClient, userId: string): Promise<void> {
  let state: unknown;
  try {
    const res = await adminClient.rpc("entitlement_for", { p_user_id: userId });
    if (res.error) throw authorityUnavailable(`entitlement read failed: ${res.error.message}`);
    state = res.data;
  } catch (e) {
    if (e instanceof PremiumGateError) throw e;
    throw authorityUnavailable(`entitlement read threw: ${thrownText(e)}`);
  }
  if (!isRecord(state)) throw authorityUnavailable("entitlement result is not an object");

  const kind = state.kind;
  const access = state.personal_or_above;
  if (typeof access !== "boolean") throw authorityUnavailable("entitlement result has no access flag");

  if (kind === "paid") {
    const tier = state.effective_tier;
    if (typeof tier !== "string" || PAID_TIERS.includes(tier) === false || access === false) {
      throw authorityUnavailable("inconsistent paid entitlement result");
    }
    return;
  }
  if (kind === "trial") {
    if (access === false) throw authorityUnavailable("inconsistent trial entitlement result");
    return;
  }
  if (kind === "free") {
    if (access) throw authorityUnavailable("inconsistent free entitlement result");
    throw new PremiumGateError();
  }
  throw authorityUnavailable("entitlement kind not recognized");
}

export async function requirePaidTier(
  adminClient: SupabaseClient,
  userId: string,
): Promise<void> {
  const mode = await readAuthorityMode(adminClient);
  if (mode === "GRANTS") {
    await requireGrantAccess(adminClient, userId);
    return;
  }

  const { data, error } = await adminClient
    .from("profiles")
    .select("subscription_tier, trial_expires_at, subscription_expires_at")
    .eq("user_id", userId)
    .maybeSingle();

  if (error || !data) {
    console.error("[premium-check] profile lookup failed:", error?.message ?? "no row");
    throw new PremiumGateError("Could not verify your subscription. Please try again.");
  }

  const now = Date.now();
  const tier = (data.subscription_tier ?? "").toString();
  const trialMs = data.trial_expires_at
    ? new Date(data.trial_expires_at as string).getTime()
    : 0;
  const subMs = data.subscription_expires_at
    ? new Date(data.subscription_expires_at as string).getTime()
    : 0;

  if (tier === "trial" && trialMs > now) return;
  if (PAID_TIERS.includes(tier) && subMs > now) return;

  throw new PremiumGateError();
}
