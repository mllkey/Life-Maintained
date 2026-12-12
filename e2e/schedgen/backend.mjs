#!/usr/bin/env node
// Backend helpers for the harness.
//   backend.mjs pick <n>                 n vehicles with no generated schedule anywhere (cache miss)
//   backend.mjs cached <year> <make> <model>   that vehicle if its schedule is in the AI cache, else one that is
//   backend.mjs cleanup <accounts.jsonl> delete the test accounts and their RevenueCat customers
import fs from "node:fs";
import path from "node:path";
import { HERE, loadEnv, loadRevenueCatKey, admin, cacheRows, findUserIdByEmail } from "./lib.mjs";

const [cmd, ...rest] = process.argv.slice(2);
const env = loadEnv();

async function neverGenerated(v) {
  if ((await cacheRows(env, v)).length > 0) return false;
  const owned = await admin(env, `/rest/v1/vehicles?select=id&year=eq.${v.year}&make=ilike.${encodeURIComponent(v.make)}&model=ilike.${encodeURIComponent(v.model)}&limit=1`);
  if (!owned.ok) throw new Error(`vehicles read failed: ${owned.status}`);
  return (await owned.json()).length === 0;
}

// Case B wants a cache hit. The same vehicle as case A is one only if A's generation took the
// AI path (the template fallback writes no cache row); otherwise use a plain gas car that the
// cache already holds under the newest rules version.
async function cached(v) {
  if ((await cacheRows(env, v)).length > 0) return { ...v, same: true };
  const res = await admin(env, `/rest/v1/ai_schedule_cache?select=cache_key,created_at&cache_key=like.${encodeURIComponent("v2|*|car|gas|mileage|unknown|r*")}&order=created_at.desc&limit=20`);
  if (!res.ok) throw new Error(`ai_schedule_cache read failed: ${res.status}`);
  const title = (s) => s.replace(/(^|[\s-])([a-z])/g, (_, a, b) => a + b.toUpperCase());
  for (const row of await res.json()) {
    const [, year, make, model] = row.cache_key.split("|");
    if (/^\d{4}$/.test(year) && /^[a-z]+$/.test(make) && /^[a-z0-9]+$/.test(model)) return { year: Number(year), make: title(make), model: title(model), same: false };
  }
  return { ...v, same: true };
}

async function pick(n) {
  const pool = JSON.parse(fs.readFileSync(path.join(HERE, "vehicles.json"), "utf8"));
  const candidates = [];
  for (const entry of pool) for (const year of entry.years) candidates.push({ year, make: entry.make, model: entry.model });
  // Spread picks across the pool so two picks are different models.
  candidates.sort((a, b) => (a.year * 7919 + a.model.length * 104729) % 9973 - (b.year * 7919 + b.model.length * 104729) % 9973);
  const picked = [];
  for (const c of candidates) {
    if (picked.some((p) => p.model === c.model)) continue;
    if (await neverGenerated(c)) picked.push(c);
    if (picked.length === n) break;
  }
  if (picked.length < n) throw new Error(`only ${picked.length} never-generated vehicles left in vehicles.json; add more`);
  process.stdout.write(JSON.stringify(picked) + "\n");
}

async function signIn(email, password) {
  const res = await fetch(`${env.url}/auth/v1/token?grant_type=password`, {
    method: "POST",
    headers: { apikey: env.anon, "Content-Type": "application/json" },
    body: JSON.stringify({ email, password }),
    signal: AbortSignal.timeout(15000),
  });
  if (!res.ok) return null;
  return (await res.json()).access_token ?? null;
}

async function deleteRevenueCatCustomer(rcKey, appUserId) {
  if (!rcKey) return "skipped (no key in .secrets)";
  const res = await fetch(`https://api.revenuecat.com/v1/subscribers/${encodeURIComponent(appUserId)}`, {
    method: "DELETE",
    headers: { Authorization: `Bearer ${rcKey}` },
    signal: AbortSignal.timeout(15000),
  });
  if (res.status === 404) return "not found";
  return res.ok ? "deleted" : `failed (${res.status})`;
}

// delete-account removes the auth user and relies on cascades for the rest. vehicles rows have
// been seen to survive it (first run of this harness), so sweep the test user's own rows.
async function sweepVehicles(userId) {
  if (!/^[0-9a-f-]{36}$/.test(userId)) return "skipped (not a user id)";
  if ((await admin(env, `/auth/v1/admin/users/${userId}`)).status !== 404) return "skipped (user still exists)";
  const res = await admin(env, `/rest/v1/vehicles?user_id=eq.${userId}`, { method: "DELETE", headers: { Prefer: "return=representation" } });
  return res.ok ? `${(await res.json()).length} left behind by delete-account, now deleted` : `failed (${res.status})`;
}

async function cleanup(file) {
  const rcKey = loadRevenueCatKey();
  const byEmail = new Map();
  if (fs.existsSync(file)) {
    for (const l of fs.readFileSync(file, "utf8").split("\n").filter(Boolean)) {
      const row = JSON.parse(l);
      byEmail.set(row.email, { ...(byEmail.get(row.email) ?? {}), ...row });
    }
  }
  const lines = [...byEmail.values()];
  const results = [];
  for (const acct of lines) {
    const r = { case: acct.case, email: acct.email, userId: null, account: "not found", revenuecat: {} };
    try {
      r.userId = await findUserIdByEmail(env, acct.email);
      if (r.userId) {
        // The app's own deletion path: delete-account purges data, the auth user and the RC customer.
        try {
          const jwt = await signIn(acct.email, acct.password);
          if (!jwt) r.account = "sign-in failed";
          else {
            const res = await fetch(`${env.url}/functions/v1/delete-account`, {
              method: "POST",
              headers: { apikey: env.anon, Authorization: `Bearer ${jwt}`, "Content-Type": "application/json" },
              body: "{}",
              signal: AbortSignal.timeout(60000),
            });
            const body = await res.json().catch(() => ({}));
            r.account = res.ok && body.success ? "deleted" : `delete-account failed (${res.status})`;
          }
        } catch (err) {
          r.account = `delete-account error (${String(err?.message ?? err)})`;
        }
        // Judge by what is there now: a call that timed out here may still have gone through.
        const still = await findUserIdByEmail(env, acct.email);
        if (r.account === "deleted" && still) r.account = "delete reported success but the user still exists";
        else if (r.account !== "deleted" && !still) r.account = `deleted (the call itself reported: ${r.account})`;
      }
      // Belt and braces: DELETE is idempotent; never GET (a v1 GET creates the customer).
      const uid = r.userId ?? acct.userId ?? null; // acct.userId: recorded during the run, for accounts already gone
      const ids = new Set([uid, acct.rcAppUserId].filter(Boolean));
      for (const id of ids) r.revenuecat[id] = await deleteRevenueCatCustomer(rcKey, id);
      if (uid) r.vehicles = await sweepVehicles(uid);
    } catch (err) {
      r.error = String(err?.message ?? err);
    }
    results.push(r);
  }
  process.stdout.write(JSON.stringify(results, null, 1) + "\n");
  const bad = results.filter((r) => r.error || (r.userId && !r.account.startsWith("deleted")) || /^failed/.test(r.vehicles ?? ""));
  process.exit(bad.length ? 1 : 0);
}

if (cmd === "pick") await pick(Number(rest[0] ?? 2));
else if (cmd === "cached") process.stdout.write(JSON.stringify(await cached({ year: Number(rest[0]), make: rest[1], model: rest[2] })) + "\n");
else if (cmd === "cleanup") await cleanup(rest[0]);
else { process.stderr.write("usage: backend.mjs pick <n> | cached <year> <make> <model> | cleanup <accounts.jsonl>\n"); process.exit(2); }
