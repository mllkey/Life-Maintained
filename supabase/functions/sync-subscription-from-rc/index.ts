import { createClient } from "npm:@supabase/supabase-js@2.98.0";
import { decideEntitlement, describeGrantReconcile, reconcileRcGrants, type PaidTier } from "../_shared/entitlementDecision.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

type Tier = PaidTier | null;

type RcLookup =
  | { ok: true; body: unknown }
  | { ok: false; status: number };

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function entitlementIdsToTier(entitlementIds: string[]): Tier {
  if (entitlementIds.includes("business_access")) return "business";
  if (entitlementIds.includes("pro_access")) return "pro";
  if (entitlementIds.includes("personal_access")) return "personal";
  return null;
}

function objectRecord(value: unknown): Record<string, unknown> {
  return typeof value === "object" && value !== null ? value as Record<string, unknown> : {};
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });

  if (req.method !== "POST") {
    return jsonResponse({ error: "Method not allowed" }, 405);
  }

  const authHeader = req.headers.get("authorization") ?? "";
  const jwt = authHeader.startsWith("Bearer ") ? authHeader.slice(7) : "";
  if (!jwt) {
    return jsonResponse({ error: "Unauthorized" }, 401);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL") ?? "";
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "";
  const rcApiKey = Deno.env.get("REVENUECAT_REST_API_KEY") ?? "";

  if (!supabaseUrl || !serviceRoleKey || !rcApiKey) {
    console.error("[sync-rc] missing env vars");
    return jsonResponse({ error: "Server misconfigured" }, 500);
  }

  const supabaseAdmin = createClient(supabaseUrl, serviceRoleKey);

  const { data: userData, error: userErr } = await supabaseAdmin.auth.getUser(jwt);
  if (userErr || !userData?.user) {
    return jsonResponse({ error: "Unauthorized" }, 401);
  }

  const userId = userData.user.id;

  const { data: profile, error: profileErr } = await supabaseAdmin
    .from("profiles")
    .select("user_id, trial_expires_at, revenuecat_customer_id, subscription_tier, subscription_expires_at")
    .eq("user_id", userId)
    .maybeSingle();

  if (profileErr || !profile) {
    console.error("[sync-rc] profile lookup failed:", profileErr);
    return jsonResponse({ error: "Profile not found" }, 404);
  }

  async function fetchRevenueCatSubscriber(appUserId: string): Promise<RcLookup> {
    const rcUrl = `https://api.revenuecat.com/v1/subscribers/${encodeURIComponent(appUserId)}`;

    let rcResp: Response;
    try {
      rcResp = await fetch(rcUrl, {
        method: "GET",
        headers: {
          Authorization: `Bearer ${rcApiKey}`,
          "Content-Type": "application/json",
        },
      });
    } catch (e) {
      console.error("[sync-rc] RC fetch failed:", e);
      return { ok: false, status: 502 };
    }

    if (!rcResp.ok) {
      return { ok: false, status: rcResp.status };
    }

    try {
      return { ok: true, body: await rcResp.json() };
    } catch {
      return { ok: true, body: null };
    }
  }

  // Grants bridge (Revision 7, Stage 2B.7). The caller's verified JWT identity is the only RC
  // identity used: the watermark is taken, then RevenueCat is fetched for userId, then the
  // complete snapshot is applied to the grant model. The result is observed, not authoritative:
  // everything below still decides the legacy profile and the build-180 response from the same
  // RevenueCat response, and a failed grant write never changes that outcome.
  const grantReconcile = await reconcileRcGrants(
    {
      rpc: (fn: string, args: Record<string, unknown>) => supabaseAdmin.rpc(fn, args),
      fetchSubscriber: fetchRevenueCatSubscriber,
    },
    { userId, rcAppUserId: userId, actor: "sync-subscription-from-rc" },
  );
  if (grantReconcile.result.status === "failed") {
    console.error(`[sync-rc] grants reconcile for ${userId}: ${describeGrantReconcile(grantReconcile.result)}`);
    // Entitlement cutover, Stage 4D. While the mode is LEGACY a failed grant write changes
    // nothing below (the legacy profile is the authority). In the grants mode the grant write IS
    // the authority and the legacy write below would be replaced by the grant projection, so
    // answering with the legacy outcome would acknowledge a sync that did not happen: the caller
    // gets an existing retryable error instead. An unreadable mode is treated the same way.
    let authorityMode: unknown = null;
    try {
      const { data: modeValue, error: modeErr } = await supabaseAdmin.rpc("entitlement_authority_mode");
      if (modeErr) console.error(`[sync-rc] authority mode unreadable: ${modeErr.code} ${modeErr.message}`);
      else authorityMode = modeValue;
    } catch (e) {
      console.error("[sync-rc] authority mode unreadable:", e);
    }
    if (authorityMode !== "LEGACY") {
      return grantReconcile.result.code === "rc_unavailable"
        ? jsonResponse({ error: "RevenueCat lookup failed" }, 502)
        : jsonResponse({ error: "Update failed" }, 500);
    }
  } else {
    console.log(`[sync-rc] grants reconcile for ${userId}: ${describeGrantReconcile(grantReconcile.result)}`);
  }
  // Additive response field; build 180 reads only tier, expiresAt and action.
  const shadow = grantReconcile.result.status === "applied"
    ? { status: "applied", ...grantReconcile.result.shadow }
    : { status: "failed", code: grantReconcile.result.code };

  // The ONE RevenueCat lookup of this request, made under the JWT-verified user id. Entitlement
  // cutover, Stage 4D: there is no second lookup under the customer id stored on the profile. That
  // column is client-writable and can name another customer (an alias), so it is never used to
  // decide whose RevenueCat state is read.
  const rcLookup = grantReconcile.lookup;

  if (!rcLookup.ok && rcLookup.status !== 404) {
    console.error("[sync-rc] RC returned", rcLookup.status);
    return jsonResponse({ error: "RevenueCat lookup failed" }, 502);
  }

  const rcBody = rcLookup.ok ? rcLookup.body : null;
  const subscriber = objectRecord(objectRecord(rcBody).subscriber);
  const entitlements = objectRecord(subscriber.entitlements);

  const now = Date.now();
  const activeEntIds: string[] = [];
  let latestExpiresAt: string | null = null;
  let expiredEntitlement = false;

  for (const [entitlementId, rawEntitlement] of Object.entries(entitlements)) {
    const entitlement = objectRecord(rawEntitlement);
    const expiresIso = typeof entitlement.expires_date === "string" ? entitlement.expires_date : null;

    if (!expiresIso) {
      activeEntIds.push(entitlementId);
      continue;
    }

    const expiresMs = new Date(expiresIso).getTime();
    if (!Number.isNaN(expiresMs) && expiresMs > now) {
      activeEntIds.push(entitlementId);
      if (!latestExpiresAt || expiresMs > new Date(latestExpiresAt).getTime()) {
        latestExpiresAt = expiresIso;
      }
    } else if (!Number.isNaN(expiresMs)) {
      expiredEntitlement = true;
    }
  }

  const tier = entitlementIdsToTier(activeEntIds);

  // One rule for pull (here) and push (revenuecat-webhook): RC may upgrade or
  // refresh, but never downgrades a locally-granted entitlement that is still
  // valid. See _shared/entitlementDecision.ts.
  const decision = decideEntitlement(
    {
      subscription_tier: typeof profile.subscription_tier === "string" ? profile.subscription_tier : null,
      subscription_expires_at: typeof profile.subscription_expires_at === "string" ? profile.subscription_expires_at : null,
      revenuecat_customer_id: typeof profile.revenuecat_customer_id === "string" ? profile.revenuecat_customer_id : null,
      trial_expires_at: typeof profile.trial_expires_at === "string" ? profile.trial_expires_at : null,
    },
    { tier, expiresAt: latestExpiresAt, expiredEntitlement },
    now,
  );

  if (decision.action === "untouched") {
    return jsonResponse({ tier: null, expiresAt: null, action: decision.reason === "trial" ? "skipped_trial" : "skipped_local_grant", reason: decision.reason, shadow });
  }

  if (decision.action === "downgrade") {
    const { error: downgradeErr } = await supabaseAdmin
      .from("profiles")
      .update({ subscription_tier: "free", subscription_expires_at: null })
      .eq("user_id", userId);

    if (downgradeErr) {
      console.error("[sync-rc] downgrade write failed:", downgradeErr);
      return jsonResponse({ error: "Update failed" }, 500);
    }

    return jsonResponse({ tier: "free", expiresAt: null, action: "downgraded", reason: decision.reason, shadow });
  }

  const { error: upgradeErr } = await supabaseAdmin
    .from("profiles")
    .update({
      subscription_tier: decision.tier,
      subscription_expires_at: decision.expiresAt,
      revenuecat_customer_id: userId,
    })
    .eq("user_id", userId);

  if (upgradeErr) {
    console.error("[sync-rc] upgrade write failed:", upgradeErr);
    return jsonResponse({ error: "Update failed" }, 500);
  }

  return jsonResponse({ tier: decision.tier, expiresAt: decision.expiresAt, action: "synced", shadow });
});
