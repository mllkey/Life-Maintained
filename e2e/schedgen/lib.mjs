// Shared helpers for the schedule-generation simulator harness.
// Reads credentials from the repo's git-ignored .env and .secrets/; never prints them.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const HERE = path.dirname(fileURLToPath(import.meta.url));
export const REPO = path.resolve(HERE, "..", "..");

export function loadEnv() {
  const file = path.join(REPO, ".env");
  const env = {};
  for (const line of fs.readFileSync(file, "utf8").split("\n")) {
    const m = /^([A-Z0-9_]+)=(.*)$/.exec(line.trim());
    if (m) env[m[1]] = m[2].trim().replace(/^["']|["']$/g, "");
  }
  const url = env.EXPO_PUBLIC_SUPABASE_URL;
  const anon = env.EXPO_PUBLIC_SUPABASE_ANON_KEY;
  const service = env.SUPABASE_SERVICE_ROLE_KEY;
  if (!url || !anon || !service) {
    throw new Error(".env must define EXPO_PUBLIC_SUPABASE_URL, EXPO_PUBLIC_SUPABASE_ANON_KEY and SUPABASE_SERVICE_ROLE_KEY");
  }
  return { url: url.replace(/\/$/, ""), anon, service, host: new URL(url).host };
}

export function loadRevenueCatKey() {
  const file = path.join(REPO, ".secrets", "revenuecat-secret-key.txt");
  if (!fs.existsSync(file)) return null;
  const m = /sk_[A-Za-z0-9]+/.exec(fs.readFileSync(file, "utf8"));
  return m ? m[0] : null;
}

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/** Service-role request against the project (PostgREST or GoTrue admin). */
export async function admin(env, pathAndQuery, init = {}) {
  const res = await fetch(env.url + pathAndQuery, {
    ...init,
    headers: {
      apikey: env.service,
      Authorization: `Bearer ${env.service}`,
      "Content-Type": "application/json",
      ...(init.headers ?? {}),
    },
    signal: init.signal ?? AbortSignal.timeout(15000),
  });
  return res;
}

export async function findUserIdByEmail(env, email) {
  const res = await admin(env, `/auth/v1/admin/users?filter=${encodeURIComponent(email)}&per_page=50`);
  if (!res.ok) throw new Error(`admin users lookup failed: ${res.status}`);
  const body = await res.json();
  const users = Array.isArray(body) ? body : body.users ?? [];
  const hit = users.find((u) => (u.email ?? "").toLowerCase() === email.toLowerCase());
  return hit ? hit.id : null;
}

/** Exact row count through PostgREST (HEAD + Prefer: count=exact). */
export async function countRows(env, table, filter) {
  const res = await admin(env, `/rest/v1/${table}?select=id&${filter}`, {
    method: "HEAD",
    headers: { Prefer: "count=exact" },
  });
  if (!res.ok) throw new Error(`${table} count failed: ${res.status}`);
  const range = res.headers.get("content-range") ?? "";
  const total = Number(range.split("/")[1]);
  return Number.isFinite(total) ? total : 0;
}

/** ai_schedule_cache rows for a vehicle. Keys are "v2|year|make|model|category|fuel|tracking|..." lower-cased. */
export async function cacheRows(env, v) {
  const prefix = `v2|${v.year}|${v.make}|${v.model}|`.toLowerCase();
  const res = await admin(env, `/rest/v1/ai_schedule_cache?select=cache_key,created_at&cache_key=like.${encodeURIComponent(prefix + "*")}&order=created_at.desc&limit=5`);
  if (!res.ok) throw new Error(`ai_schedule_cache read failed: ${res.status}`);
  return res.json();
}

export function parseArgs(argv) {
  const out = { _: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a.startsWith("--")) {
      const next = argv[i + 1];
      if (next === undefined || next.startsWith("--")) out[a.slice(2)] = true;
      else { out[a.slice(2)] = next; i++; }
    } else out._.push(a);
  }
  return out;
}
