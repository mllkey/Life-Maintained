#!/usr/bin/env node
// Per-case control daemon. Maestro flows call it over localhost (runScript -> http.get):
//   /mark?name=X   record a wall-clock event; "pre_submit" starts the screenshot loop,
//                  the screen recording and the database watcher
//   /foreground    case D: bring the backgrounded app back (simctl launch on a running app)
//   /block /allow  case C: cut / restore the simulator's tunnel to the Supabase host
//   /proxied       case C: has the app's Supabase traffic been seen on the tunnel?
//   /proxy.pac     PAC file routing only the Supabase host through this process
//   /stop          stop recorders, write events.json, exit
// It is also the pass-through CONNECT proxy that the PAC points at.
import http from "node:http";
import net from "node:net";
import fs from "node:fs";
import path from "node:path";
import { spawn } from "node:child_process";
import { loadEnv, admin, cacheRows, countRows, findUserIdByEmail, parseArgs, sleep } from "./lib.mjs";

const args = parseArgs(process.argv.slice(2));
const CASE = String(args.case ?? "X");
const OUT = String(args.out);
const UDID = String(args.udid);
const PORT = Number(args.port ?? 4599);
const EMAIL = String(args.email);
const APP_ID = String(args["app-id"] ?? "com.lifemaintained.app");
const BLOCK_ON_MOUNT = args["block-on-mount"] === true;
const VEHICLE = { year: String(args.year ?? ""), make: String(args.make ?? ""), model: String(args.model ?? "") };
const FRAME_INTERVAL_MS = 500; // two screenshots a second; the spec floor is one

const env = loadEnv();
const framesDir = path.join(OUT, "frames");
fs.mkdirSync(framesDir, { recursive: true });

const events = [];
const frames = [];
let recording = false;
let video = null;
let videoStartedAt = null;
let watching = false;
let blocked = false;
let supabaseConnects = 0;
let cacheBefore = null; // the vehicle's ai_schedule_cache rows just before submit
const tunnels = new Set();

function event(name, extra = {}) {
  const e = { name, t: Date.now(), ...extra };
  events.push(e);
  process.stdout.write(`[control ${CASE}] ${name} ${JSON.stringify(extra)}\n`);
  return e;
}

function run(cmd, cmdArgs) {
  return new Promise((resolve) => {
    const p = spawn(cmd, cmdArgs, { stdio: "ignore" });
    p.on("close", (code) => resolve(code));
    p.on("error", () => resolve(-1));
  });
}

async function screenshotLoop() {
  while (recording) {
    const t0 = Date.now();
    const file = `f_${t0}.png`;
    const code = await run("xcrun", ["simctl", "io", UDID, "screenshot", "--type=png", path.join(framesDir, file)]);
    const t1 = Date.now();
    if (code === 0) frames.push({ file, t0, t1 });
    await sleep(Math.max(0, FRAME_INTERVAL_MS - (t1 - t0)));
  }
}

function startVideo() {
  const file = path.join(OUT, "scene.mp4");
  video = spawn("xcrun", ["simctl", "io", UDID, "recordVideo", "--codec=h264", "--force", file], { stdio: ["ignore", "ignore", "pipe"] });
  video.stderr.on("data", (d) => {
    if (videoStartedAt === null && /Recording started/i.test(String(d))) {
      videoStartedAt = Date.now();
      event("video_started");
    }
  });
}

function stopVideo() {
  return new Promise((resolve) => {
    if (!video || video.exitCode !== null) return resolve();
    video.on("close", () => resolve());
    video.kill("SIGINT");
    setTimeout(resolve, 8000);
  });
}

// Watches the database from the host (direct, never through the tunnel):
// the vehicle row marks the scene mounting, the first task row marks the plan landing.
async function watchDatabase() {
  watching = true;
  let userId = null;
  let vehicleId = null;
  let landed = false;
  while (watching) {
    try {
      if (!userId) {
        userId = await findUserIdByEmail(env, EMAIL);
        if (userId) event("user_found", { userId });
      } else if (!vehicleId) {
        const res = await admin(env, `/rest/v1/vehicles?select=id,created_at&user_id=eq.${userId}&order=created_at.desc&limit=1`);
        const rows = res.ok ? await res.json() : [];
        if (rows.length > 0) {
          vehicleId = rows[0].id;
          event("vehicle_row", { vehicleId, createdAt: rows[0].created_at });
          if (BLOCK_ON_MOUNT) setTimeout(() => setBlocked(true), 250);
        }
      } else if (!landed) {
        const count = await countRows(env, "user_vehicle_maintenance_tasks", `vehicle_id=eq.${vehicleId}`);
        if (count > 0) {
          landed = true;
          const res = await admin(env, `/rest/v1/user_vehicle_maintenance_tasks?select=created_at&vehicle_id=eq.${vehicleId}&order=created_at.asc&limit=1`);
          const rows = res.ok ? await res.json() : [];
          // AI and cache rows carry no template id; the template fallback's rows all do.
          const templateRows = await countRows(env, "user_vehicle_maintenance_tasks", `vehicle_id=eq.${vehicleId}&template_id=not.is.null`);
          event("plan_landed", { count, templateRows, firstRowCreatedAt: rows[0]?.created_at ?? null });
        }
      }
    } catch (err) {
      event("watch_error", { message: String(err?.message ?? err) });
    }
    await sleep(landed ? 1000 : 150);
  }
}

function setBlocked(next) {
  blocked = next;
  if (next) {
    for (const s of tunnels) s.destroy();
    tunnels.clear();
  }
  event(next ? "blocked" : "unblocked");
}

const pac = `function FindProxyForURL(url, host) {
  if (host === "${env.host}") return "PROXY 127.0.0.1:${PORT}";
  return "DIRECT";
}
`;

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, `http://127.0.0.1:${PORT}`);
  const send = (code, body, type = "application/json") => {
    res.writeHead(code, { "Content-Type": type });
    res.end(typeof body === "string" ? body : JSON.stringify(body));
  };
  if (url.pathname === "/health") return send(200, { ok: true });
  if (url.pathname === "/proxy.pac") return send(200, pac, "application/x-ns-proxy-autoconfig");
  if (url.pathname === "/proxied") return send(200, { proxied: supabaseConnects > 0, connects: supabaseConnects });
  if (url.pathname === "/block") { setBlocked(true); return send(200, { blocked }); }
  if (url.pathname === "/allow") { setBlocked(false); return send(200, { blocked }); }
  if (url.pathname === "/foreground") {
    const code = await run("xcrun", ["simctl", "launch", UDID, APP_ID]);
    event("foregrounded", { code });
    return send(200, { ok: code === 0 });
  }
  if (url.pathname === "/mark") {
    const name = url.searchParams.get("name") ?? "mark";
    event(name);
    if (name === "pre_submit" && !recording) {
      cacheBefore = await cacheRows(env, VEHICLE).catch(() => null);
      recording = true;
      startVideo();
      screenshotLoop();
      watchDatabase();
    }
    return send(200, { ok: true });
  }
  if (url.pathname === "/stop") {
    recording = false;
    watching = false;
    await stopVideo();
    await sleep(FRAME_INTERVAL_MS + 600);
    const cacheAfter = await cacheRows(env, VEHICLE).catch(() => null);
    fs.writeFileSync(path.join(OUT, "events.json"), JSON.stringify({ case: CASE, email: EMAIL, events, frames, videoStartedAt, supabaseConnects, cacheBefore, cacheAfter }, null, 1));
    send(200, { ok: true, frames: frames.length });
    setTimeout(() => process.exit(0), 100);
    return;
  }
  send(404, { error: "unknown" });
});

server.on("connect", (req, client, head) => {
  const [host, portStr] = String(req.url).split(":");
  if (host === env.host && ++supabaseConnects === 1) event("supabase_via_tunnel");
  if (blocked) { client.destroy(); return; }
  const upstream = net.connect(Number(portStr) || 443, host, () => {
    client.write("HTTP/1.1 200 Connection Established\r\n\r\n");
    if (head && head.length) upstream.write(head);
    upstream.pipe(client);
    client.pipe(upstream);
  });
  tunnels.add(client);
  tunnels.add(upstream);
  const drop = () => { client.destroy(); upstream.destroy(); tunnels.delete(client); tunnels.delete(upstream); };
  client.on("error", drop); upstream.on("error", drop);
  client.on("close", drop); upstream.on("close", drop);
});

server.listen(PORT, "127.0.0.1", () => event("control_ready", { port: PORT, blockOnMount: BLOCK_ON_MOUNT }));
