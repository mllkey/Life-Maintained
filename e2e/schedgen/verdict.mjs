#!/usr/bin/env node
// Turns one case's recording into a verdict.
//   verdict.mjs --case A --dir <caseDir> --flow-rc 0 --year 1998 --make Chevrolet --model Prizm [--control <caseA dir>]
//   verdict.mjs --summary <outDir>
// Inputs written by run.sh: events.json (control.mjs), video.json + shots.json (analyze).
import fs from "node:fs";
import path from "node:path";
import { spawnSync } from "node:child_process";
import { HERE, parseArgs } from "./lib.mjs";

const a = parseArgs(process.argv.slice(2));

if (a.summary) {
  const out = String(a.summary);
  let failed = false;
  for (const c of ["A", "B", "C", "D", "E"]) {
    const f = path.join(out, c, "result.json");
    if (!fs.existsSync(f)) continue;
    const r = JSON.parse(fs.readFileSync(f, "utf8"));
    if (r.verdict !== "PASS") failed = true;
    console.log(`\n${c}: ${r.verdict}   proof: ${r.proof ?? "none"}`);
    for (const k of r.checks) console.log(`   ${k.pass === true ? "ok  " : k.pass === false ? "FAIL" : "n/v "} ${k.name}: ${k.detail}`);
  }
  process.exit(failed ? 1 : 0);
}

const CASE = String(a.case);
const DIR = String(a.dir);
const FLOW_RC = Number(a["flow-rc"] ?? 1);
const VEHICLE = { year: String(a.year), make: String(a.make), model: String(a.model) };
const load = (name, dir = DIR) => {
  const f = path.join(dir, name);
  return fs.existsSync(f) ? JSON.parse(fs.readFileSync(f, "utf8")) : null;
};
const events = load("events.json");
const video = load("video.json");
const shots = load("shots.json");
const checks = [];
const metrics = {};
const check = (name, pass, detail) => checks.push({ name, pass, detail: String(detail) });
const sec = (n) => (n == null ? "n/a" : `${n.toFixed(1)}s`);

// ── Reading a frame ─────────────────────────────────────────────────────────
function classify(ocr) {
  const text = ocr.join(" ");
  if (/Couldn.?t build your schedule/i.test(text)) return "failure";
  if (/is covered/i.test(text) && !/Factory manual/i.test(text)) return "reveal";
  if (/Building your schedule|Waiting for your/i.test(text)) return "fallback";
  if (/items written to your plan/i.test(text)) return "beat3";
  if (/Tailoring it to your vehicle/i.test(text)) return "beat2";
  if (/Reading your .*service/i.test(text)) return "beat1";
  if (/Factory manual|Seasonal intervals|Mileage \+ wear/i.test(text)) return "fade"; // scene up, status line mid-crossfade
  if (/Tell us about your vehicle/i.test(text)) return "form";
  return "other";
}
const SCENE = new Set(["beat1", "beat2", "beat3", "fade"]);
const filled = (rgb) => rgb[0] > 150 && rgb[0] - rgb[2] > 70; // accent orange
const empty = (rgb) => Math.abs(rgb[0] - 72) < 35 && Math.abs(rgb[1] - 72) < 35 && Math.abs(rgb[2] - 74) < 35; // Colors.border
function label(frames) {
  let current = "other";
  let text = "";
  for (const f of frames) {
    if (f.ocr) { current = classify(f.ocr); text = f.ocr.join(" "); }
    f.label = current;
    f.text = text;
    f.pattern = f.seg.every((s) => filled(s) || empty(s)) ? f.seg.map((s) => (filled(s) ? "1" : "0")).join("") : null;
  }
  return frames;
}
const first = (frames, pred, from = -Infinity) => frames.find((f) => f.t >= from && pred(f)) ?? null;

function finish(verdictOverride) {
  const anyFail = checks.some((k) => k.pass === false);
  const verdict = verdictOverride ?? (anyFail ? "FAIL" : "PASS");
  const result = { case: CASE, verdict, vehicle: VEHICLE, metrics, checks, proof: metrics.proof ?? null };
  fs.writeFileSync(path.join(DIR, "result.json"), JSON.stringify(result, null, 1));
  console.log(`[verdict ${CASE}] ${verdict}`);
  for (const k of checks) console.log(`   ${k.pass === true ? "ok  " : k.pass === false ? "FAIL" : "n/v "} ${k.name}: ${k.detail}`);
  process.exit(0);
}

if (!events || !video || video.frames.length === 0) {
  check("recording", false, "no events.json or scene video: the flow ended before the scene was recorded");
  check("maestro flow", FLOW_RC === 0, `exit ${FLOW_RC}`);
  finish(CASE === "C" && events && events.supabaseConnects === 0 ? "NOT_VERIFIABLE" : "FAIL");
}

const frames = label(video.frames);
const ev = (name) => events.events.find((e) => e.name === name) ?? null;
const videoStart = events.videoStartedAt ?? ev("pre_submit")?.t ?? 0;
const wall = (t) => videoStart + t * 1000;       // video seconds -> epoch ms
const vt = (ms) => (ms - videoStart) / 1000;     // epoch ms -> video seconds

// Scene start: the first frame with segment 1 lit (every video frame is sampled), which is a
// few frames ahead of the first frame whose text OCR could read through the screen transition.
const sceneOcr = first(frames, (f) => SCENE.has(f.label));
const segLit = sceneOcr ? first(frames, (f) => f.pattern === "100", sceneOcr.t - 1.5) : null;
const sceneStart = segLit && Math.abs(segLit.t - sceneOcr.t) <= 1.5 ? segLit : sceneOcr;
// Last frame OCR itself read as beat 3: frames up to here are certainly still the scene
// (labels carry forward between OCR samples, so later "beat3" frames may already be the reveal).
const sceneEnd = [...frames].reverse().find((f) => f.ocr && classify(f.ocr) === "beat3") ?? null;
const beat1 = first(frames, (f) => f.label === "beat1");
const beat2 = first(frames, (f) => f.label === "beat2");
const beat3 = first(frames, (f) => f.label === "beat3");
const reveal = first(frames, (f) => f.label === "reveal");
const failure = first(frames, (f) => f.label === "failure");

function exportProof(seconds) {
  const out = path.join(DIR, "proof.png");
  const r = spawnSync(path.join(HERE, ".cache", "analyze"), ["export", path.join(DIR, "scene.mp4"), String(Math.max(0, seconds)), out]);
  return r.status === 0 ? out : null;
}
function shotProof(pred) {
  if (!shots) return null;
  const labelled = label(shots.frames);
  const hit = labelled.find(pred);
  if (!hit) return null;
  const out = path.join(DIR, "proof.png");
  fs.copyFileSync(path.join(DIR, "frames", hit.file), out);
  return out;
}

// ── Checks shared by every case that completes ──────────────────────────────
check("maestro flow", FLOW_RC === 0, FLOW_RC === 0 ? "all steps passed (includes: reveal within 90s, no skeleton, no spinner)" : `exit ${FLOW_RC}, see maestro.log`);

function beatsInOrder() {
  const ok = beat1 && beat2 && beat3 && beat1.t <= beat2.t && beat2.t <= beat3.t;
  check("three beats in order", !!ok, `beat1 ${sec(beat1?.t)}, beat2 ${sec(beat2?.t)}, beat3 ${sec(beat3?.t)} (video time)`);
  const named = frames.find((f) => f.label === "beat1" && [VEHICLE.year, VEHICLE.make, VEHICLE.model].every((w) => f.text.toLowerCase().includes(w.toLowerCase())));
  check("beat 1 names the vehicle", !!named, named ? `"${/Reading your.*?(intervals|service)/i.exec(named.text)?.[0] ?? named.text.slice(0, 80)}"` : `no beat-1 frame contains ${VEHICLE.year} ${VEHICLE.make} ${VEHICLE.model}`);
  const b2 = frames.find((f) => f.label === "beat2");
  check("beat 2 line", !!b2, b2 ? `"${/Tailoring it to your vehicle('s mileage)?/i.exec(b2.text)?.[0]}" (vehicles carry no city; the city line belongs to the home vertical)` : "beat 2 never read");
}

function segments() {
  const scene = frames.filter((f) => ["beat1", "beat2", "beat3"].includes(f.label) && f.pattern);
  const seq = [];
  for (const f of scene) if (seq[seq.length - 1] !== f.pattern) seq.push(f.pattern);
  const order = ["100", "110", "111"];
  let idx = -1;
  const ordered = seq.length > 0 && seq.every((p) => { const i = order.indexOf(p); if (i < idx || i === -1) return false; idx = i; return true; }) && seq.includes("110") && seq.includes("111");
  check("segments fill in order", ordered, `sequence ${seq.join(" -> ") || "none read"} (needs 110 on its own before 111)`);
  const seg2 = first(frames, (f) => SCENE.has(f.label) && f.pattern && f.pattern[1] === "1");
  const seg3 = first(frames, (f) => SCENE.has(f.label) && f.pattern && f.pattern[2] === "1");
  metrics.segment2At = seg2?.t ?? null;
  metrics.segment3At = seg3?.t ?? null;
  const early = seg3 && beat3 ? seg3.t < beat3.t - 0.6 : true;
  check("segment 3 fills with beat 3, not before", !!seg3 && !early, `segment 3 at ${sec(seg3?.t)}, beat 3 text at ${sec(beat3?.t)}`);
  const landed = ev("plan_landed");
  const landedMs = landed?.firstRowCreatedAt ? Date.parse(landed.firstRowCreatedAt) : landed?.t ?? null;
  if (!seg3 || landedMs == null) check("segment 3 only after the plan lands", seg3 ? null : false, landedMs == null ? "the database watcher did not see the plan land" : "segment 3 never filled");
  else {
    const delta = (wall(seg3.t) - landedMs) / 1000;
    metrics.segment3AfterPlanSeconds = delta;
    check("segment 3 only after the plan lands", delta >= 0, `first task row ${landed.firstRowCreatedAt ?? "(poll time)"}; segment 3 filled ${delta.toFixed(1)}s later (${landed.count} rows)`);
  }
}

function completion() {
  const elapsed = sceneStart && reveal ? reveal.t - sceneStart.t : null;
  metrics.elapsedSeconds = elapsed;
  // Segments flip on the beat itself and are sampled on every frame; OCR runs at 6 fps.
  const at = (segAt, beat) => (sceneStart && (segAt ?? beat?.t) != null ? (segAt ?? beat.t) - sceneStart.t : null);
  metrics.beat2AfterStart = at(metrics.segment2At, beat2);
  metrics.beat3AfterStart = at(metrics.segment3At, beat3);
  check("scene to reveal", elapsed != null, elapsed != null ? `${elapsed.toFixed(1)}s from first scene frame to first reveal frame (beat 2 at ${sec(metrics.beat2AfterStart)}, beat 3 at ${sec(metrics.beat3AfterStart)})` : "reveal never reached on video");
  const fallback = frames.find((f) => f.label === "fallback");
  const cards = reveal ? first(frames, (f) => f.label === "reveal" && /First up/i.test(f.text), reveal.t) : null;
  check("reveal shows cards, no skeleton", !!reveal && !fallback && !!cards && cards.t - reveal.t <= 1.5, fallback ? `fallback copy on screen at ${sec(fallback.t)}` : cards ? `"First up" ${(cards.t - reveal.t).toFixed(1)}s after the reveal's first frame; no "Building your schedule" frame` : "no reveal frame with First up");
  return elapsed;
}

function noFailureScreen() {
  check("no failure screen", !failure, failure ? `failure screen at ${sec(failure.t)}` : "never shown");
}

// Where the plan came from, read from the database rather than assumed.
function source() {
  const landed = ev("plan_landed");
  const before = events.cacheBefore;
  if (!landed || landed.templateRows == null || before == null) {
    metrics.source = "unknown";
    if (CASE === "B") check("cache hit", null, "not determined: the database watcher did not see the plan land");
    return;
  }
  metrics.source = landed.templateRows > 0 ? "template fallback" : before.length > 0 ? "AI cache hit" : "AI, fresh";
  if (CASE === "E") return; // E reuses case A's vehicle, so a cache hit is fine there: recorded, not judged
  if (CASE === "B") {
    check("cache hit", metrics.source === "AI cache hit" ? true : null, metrics.source === "AI cache hit"
      ? `cache row ${before[0].cache_key} existed before submit; rows carry no template id`
      : `not exercised: the plan came from "${metrics.source}" (${before.length} cache rows before submit, ${landed.templateRows} of ${landed.count} rows from templates)`);
  } else {
    check("never generated before", before.length === 0, before.length === 0 ? "no cache row for this vehicle before submit" : `cache row ${before[0].cache_key} already existed`);
    check("generated by the AI path", metrics.source === "AI, fresh" ? true : null, metrics.source === "AI, fresh"
      ? `${landed.count} rows, none from templates; cache row written: ${(events.cacheAfter ?? []).length > 0}`
      : `no: "${metrics.source}" (${landed.templateRows} of ${landed.count} rows carry a template id, no cache row written), so the wait was short`);
  }
}

function haptic() {
  check("success haptic", null, "not verifiable: Release build, nothing in the app logs the haptic (by decision)");
}

function motion() {
  const scene = frames.filter((f) => f.label === "beat1" || f.label === "beat2");
  const diffs = scene.map((f) => f.stageDiff).sort((x, y) => x - y);
  metrics.stageMotionMedian = diffs.length ? diffs[Math.floor(diffs.length / 2)] : null;
  metrics.particlePixelsMax = sceneStart && sceneEnd ? Math.max(0, ...frames.filter((f) => f.t >= sceneStart.t + 0.5 && f.t <= sceneEnd.t).map((f) => f.white)) : null; // +0.5s: past the screen transition
  // Opacity of the status line through each beat change: white text, so its brightest pixel tracks opacity.
  const full = Math.max(1, ...frames.filter((f) => f.label === "beat1").map((f) => f.statusMax));
  const mid = (tb) => (tb == null ? [] : frames.filter((f) => f.t >= tb - 1.2 && f.t <= tb + 0.6 && f.statusMax > 0.2 * full && f.statusMax < 0.8 * full));
  metrics.crossfadeFrames12 = mid(beat2?.t).length;
  metrics.crossfadeFrames23 = mid(beat3?.t).length;
  metrics.crossfadeAt = mid(beat2?.t)[0]?.t ?? null;
}

// ── Per case ────────────────────────────────────────────────────────────────
if (CASE === "A" || CASE === "B" || CASE === "E") {
  source();
  beatsInOrder();
  segments();
  const elapsed = completion();
  noFailureScreen();
  motion();
  if (CASE === "B") {
    check("at least 4s on the scene", elapsed != null && elapsed >= 4, `scene on screen ${sec(elapsed)} before the reveal; beat 3 came ${sec(metrics.beat3AfterStart)} after the scene's first visible frame (the 4.0s floor counts from mount, which is ahead of the first visible frame by the screen transition)`);
  }
  if (CASE === "A") {
    const beforeBeat2 = beat2 ? Math.max(0, ...frames.filter((f) => f.t >= sceneStart.t + 0.5 && f.t < beat2.t - 0.5).map((f) => f.white)) : null;
    check("particles one-shot at beat 2 (control for case E)", metrics.particlePixelsMax >= 50 && beforeBeat2 === 0, `${beforeBeat2} near-white px before beat 2; `+ `${metrics.particlePixelsMax} near-white px in the stage at peak`);
  }
  if (CASE === "E") {
    const control = a.control ? load("result.json", String(a.control)) : null;
    check("status line crossfades", metrics.crossfadeFrames12 >= 2, `${metrics.crossfadeFrames12} partly-faded frames across beat 1->2, ${metrics.crossfadeFrames23} across beat 2->3`);
    check("no particles", metrics.particlePixelsMax <= 12, `${metrics.particlePixelsMax} near-white px in the stage at peak` + (control ? ` (case A, motion on: ${control.metrics.particlePixelsMax})` : ""));
    const still = metrics.stageMotionMedian != null && control?.metrics?.stageMotionMedian != null ? metrics.stageMotionMedian < control.metrics.stageMotionMedian * 0.25 : null;
    check("halo and orbit static", still, `median frame-to-frame change ${metrics.stageMotionMedian?.toFixed(3)}` + (control ? ` vs ${control.metrics.stageMotionMedian?.toFixed(3)} in case A` : " (no case A run to compare against)"));
  }
  haptic();
  metrics.proof = CASE === "E" && metrics.crossfadeAt != null
    ? exportProof(metrics.crossfadeAt)
    : shotProof((f) => f.label === "beat3" && f.pattern === "111") ?? (beat3 ? exportProof(beat3.t + 0.35) : null);
}

if (CASE === "C") {
  const blocked = ev("blocked");
  if (events.supabaseConnects === 0) {
    check("block method", null, "the app's Supabase traffic never went through the harness tunnel, so nothing could be cut");
    finish("NOT_VERIFIABLE");
  }
  check("Supabase host cut at scene mount", !!blocked, blocked ? `tunnel destroyed ${((blocked.t - (ev("vehicle_row")?.t ?? blocked.t)) / 1000).toFixed(2)}s after the vehicle row appeared` : "never blocked");
  const fail = blocked ? first(frames, (f) => f.label === "failure", vt(blocked.t)) : null;
  metrics.blockToFailureSeconds = fail && blocked ? fail.t - vt(blocked.t) : null;
  const revealBeforeFail = fail ? frames.find((f) => f.label === "reveal" && f.t < fail.t) : null;
  check("ends on the failure screen, not the animation", !!fail && !revealBeforeFail, fail ? `failure screen ${metrics.blockToFailureSeconds.toFixed(1)}s after the block; flow asserted Try again and no spinner` : "failure screen never appeared");
  const retry = ev("retry_tapped");
  const after = retry ? first(frames, (f) => f.label === "reveal", vt(retry.t)) : null;
  metrics.retryToRevealSeconds = after && retry ? after.t - vt(retry.t) : null;
  check("unblock, Try again, completes", !!after, after ? `reveal ${metrics.retryToRevealSeconds.toFixed(1)}s after Try again` : "no reveal after Try again");
  const second = retry ? frames.find((f) => f.label === "failure" && f.t > vt(retry.t) + 1) : null;
  check("no second failure", !second, second ? `failure again at ${sec(second.t)}` : "none");
  metrics.proof = shotProof((f) => f.label === "failure" && (!blocked || f.t >= blocked.t));
}

if (CASE === "D") {
  const home = ev("home_pressed");
  const back = ev("foregrounded");
  const atHome = home ? [...frames].reverse().find((f) => f.t <= vt(home.t) && SCENE.has(f.label)) : null;
  check("sent home during beat 1", !!home && atHome?.label === "beat1", home ? `last scene frame before Home showed ${atHome?.label ?? "nothing"}` : "Home was never pressed");
  // Screenshots, not the video: a still home screen gives the recorder no new frames to write.
  const away = home && back && shots ? label(shots.frames).filter((f) => f.t > home.t + 1500 && f.t < back.t).map((f) => f.label) : [];
  metrics.awaySeconds = home && back ? (back.t - home.t) / 1000 : null;
  check("app off screen for 20s", away.length >= 10 && away.every((l) => l === "other") && metrics.awaySeconds >= 19.5, `${sec(metrics.awaySeconds)} between Home and return; ${away.filter((l) => l !== "other").length} of ${away.length} screenshots in between showed the app`);
  const after = back ? first(frames, (f) => f.label === "reveal", vt(back.t)) : null;
  metrics.returnToRevealSeconds = after && back ? after.t - vt(back.t) : null;
  check("normal completion after return", !!after, after ? `reveal ${metrics.returnToRevealSeconds.toFixed(1)}s after returning` : "no reveal after returning");
  noFailureScreen();
  source();
  const b3 = back ? first(frames, (f) => f.label === "beat3", vt(back.t)) : null;
  check("beat 3 shown after return", !!b3, b3 ? `at ${sec(b3.t)}` : "not read");
  metrics.proof = shotProof((f) => f.label === "reveal" && (!back || f.t >= back.t));
}

// Case B is only proven by a real cache hit; a clean run without one did not test it.
finish(CASE === "B" && metrics.source !== "AI cache hit" && !checks.some((k) => k.pass === false) ? "NOT_VERIFIABLE" : undefined);
