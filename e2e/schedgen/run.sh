#!/bin/bash
# Onboarding schedule-generation scene: simulator test harness.
# Cases A-E are the device checklist in LifeMaintained-SchedGen-Stage1-result.txt, section 8.
#
#   e2e/schedgen/run.sh                          latest finished EAS "simulator" build, all five cases
#   e2e/schedgen/run.sh --build new              start a cloud simulator build first, then run
#   e2e/schedgen/run.sh --build <eas-build-id>   a specific build
#   e2e/schedgen/run.sh --build path/to/App.app  a local .app
#   e2e/schedgen/run.sh --cases A,C              a subset
#   e2e/schedgen/run.sh --keep-accounts          leave the test accounts in place
#
# Needs: Xcode, node, eas (logged in), maestro + a JDK, the repo's .env and .secrets/.
# Writes evidence to ~/Desktop/LifeMaintained-SchedGen-Sim/<case>/ (override with SCHEDGEN_OUT).
# Case C sets a proxy auto-config URL on the active network service for the length of that
# case only, so that just the Supabase host goes through the harness tunnel. No sudo.
set -uo pipefail
export LANG=en_US.UTF-8
export MAESTRO_CLI_NO_ANALYTICS=1
export MAESTRO_CLI_ANALYSIS_NOTIFICATION_DISABLED=true

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../.." && pwd)"
CACHE="$HERE/.cache"
OUT="${SCHEDGEN_OUT:-$HOME/Desktop/LifeMaintained-SchedGen-Sim}"
APP_ID="com.lifemaintained.app"
DEVICE_NAME="SchedGen iPhone 15 Pro"
DEVICE_TYPE="com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro"
PORT=4599
CTRL="http://127.0.0.1:$PORT"
MIN_FREE_MB=1500

BUILD="latest"
CASES="A,B,D,E,C" # C last: it changes a Mac network setting, and the first sign-up after that can fail
KEEP_ACCOUNTS=0
while [ $# -gt 0 ]; do
  case "$1" in
    --build) BUILD="$2"; shift 2 ;;
    --cases) CASES="$2"; shift 2 ;;
    --keep-accounts) KEEP_ACCOUNTS=1; shift ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

die() { echo "schedgen: $*" >&2; exit 1; }
say() { printf '\n== %s\n' "$*"; }

UDID=""
CTRL_PID=""
PAC_SERVICE=""
PAC_PREV_URL=""
PAC_PREV_ON=0
REDUCE_MOTION_ON=0

pac_on() {
  local dev
  dev="$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')"
  PAC_SERVICE="$(networksetup -listnetworkserviceorder | awk -v d="$dev" '
    /^\([0-9]+\) /{name=$0; sub(/^\([0-9]+\) /,"",name)}
    index($0, "Device: " d ")") {print name; exit}')"
  [ -n "$PAC_SERVICE" ] || return 1
  PAC_PREV_URL="$(networksetup -getautoproxyurl "$PAC_SERVICE" | awk '/^URL:/{print $2}')"
  networksetup -getautoproxyurl "$PAC_SERVICE" | grep -q "Enabled: Yes" && PAC_PREV_ON=1 || PAC_PREV_ON=0
  networksetup -setautoproxyurl "$PAC_SERVICE" "$CTRL/proxy.pac" || { PAC_SERVICE=""; return 1; }
}

pac_off() {
  [ -n "$PAC_SERVICE" ] || return 0
  # Put the stored URL back as well as the on/off state (a blank URL if there was none:
  # networksetup refuses an empty one), so the harness URL is not left behind in the setting.
  local prev="$PAC_PREV_URL"
  if [ -z "$prev" ] || [ "$prev" = "(null)" ]; then prev=" "; PAC_PREV_ON=0; fi
  networksetup -setautoproxyurl "$PAC_SERVICE" "$prev"
  [ "$PAC_PREV_ON" = 1 ] || networksetup -setautoproxystate "$PAC_SERVICE" off
  PAC_SERVICE=""
}

reduce_motion() { # true | false
  xcrun simctl spawn "$UDID" defaults write com.apple.Accessibility ReduceMotionEnabled -bool "$1"
  xcrun simctl spawn "$UDID" notifyutil -p com.apple.accessibility.cache.reduce.motion >/dev/null 2>&1 || true
  [ "$1" = true ] && REDUCE_MOTION_ON=1 || REDUCE_MOTION_ON=0
}

cleanup_on_exit() {
  pac_off
  [ "$REDUCE_MOTION_ON" = 1 ] && [ -n "$UDID" ] && reduce_motion false
  [ -n "$CTRL_PID" ] && kill "$CTRL_PID" 2>/dev/null
  return 0
}
trap cleanup_on_exit EXIT

# ── Preflight ────────────────────────────────────────────────────────────────
if ! java -version >/dev/null 2>&1; then
  [ -d /opt/homebrew/opt/openjdk ] && export JAVA_HOME=/opt/homebrew/opt/openjdk
fi
for tool in xcrun node maestro curl; do command -v "$tool" >/dev/null || die "$tool is not installed"; done
[ -f "$REPO/.env" ] || die "$REPO/.env is missing"
free_mb="$(df -m "$HOME" | awk 'NR==2{print $4}')"
[ "$free_mb" -ge "$MIN_FREE_MB" ] || die "only ${free_mb} MB free; the suite needs about ${MIN_FREE_MB} MB (simulator, app, recordings)"
mkdir -p "$CACHE" "$OUT"

# ── App ──────────────────────────────────────────────────────────────────────
say "Resolving the simulator build ($BUILD)"
if [ -d "$BUILD" ] && [ "${BUILD%.app}" != "$BUILD" ]; then
  APP="$BUILD"
else
  command -v eas >/dev/null || die "eas is not installed"
  if [ "$BUILD" = new ]; then
    (cd "$REPO" && eas build --profile simulator --platform ios --non-interactive --wait) || die "cloud build failed"
    BUILD=latest
  fi
  if [ "$BUILD" = latest ]; then
    build_json="$(cd "$REPO" && eas build:list --platform ios --build-profile simulator --status finished --limit 1 --json --non-interactive 2>"$CACHE/eas.err" </dev/null)"
  else
    build_json="[$(cd "$REPO" && eas build:view "$BUILD" --json 2>"$CACHE/eas.err" </dev/null)]"
  fi
  read -r BUILD_ID BUILD_URL BUILD_COMMIT <<EOF
$(printf '%s' "$build_json" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let b;try{b=JSON.parse(s)[0]}catch{};if(!b||!b.artifacts)return;console.log(b.id,b.artifacts.applicationArchiveUrl||b.artifacts.buildUrl,(b.gitCommitHash||"unknown").slice(0,7))})')
EOF
  if [ -z "${BUILD_ID:-}" ]; then
    tail -5 "$CACHE/eas.err" >&2
    die "no finished simulator build found (eas output above); run with --build new"
  fi
  build_dir="$CACHE/build-$BUILD_ID"
  APP="$(find "$build_dir" -maxdepth 2 -name '*.app' -type d 2>/dev/null | head -1)"
  if [ -z "$APP" ]; then
    mkdir -p "$build_dir"
    curl -fsSL "$BUILD_URL" -o "$build_dir/app.tar.gz" || die "download failed"
    tar -xzf "$build_dir/app.tar.gz" -C "$build_dir" && rm -f "$build_dir/app.tar.gz"
    APP="$(find "$build_dir" -maxdepth 2 -name '*.app' -type d | head -1)"
  fi
  echo "build $BUILD_ID (commit $BUILD_COMMIT)"
fi
[ -d "$APP" ] || die "no .app found"
echo "app: $APP"

# ── Simulator ────────────────────────────────────────────────────────────────
say "Simulator"
UDID="$(xcrun simctl list devices | grep -F "$DEVICE_NAME (" | grep -oE '[0-9A-F-]{36}' | head -1)"
if [ -z "$UDID" ]; then
  runtime="$(xcrun simctl list runtimes | grep -E '^iOS' | tail -1 | grep -oE 'com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]+')"
  UDID="$(xcrun simctl create "$DEVICE_NAME" "$DEVICE_TYPE" "$runtime")" || die "could not create the simulator"
fi
xcrun simctl boot "$UDID" 2>/dev/null
xcrun simctl bootstatus "$UDID" -b >/dev/null || die "simulator did not boot"
xcrun simctl install "$UDID" "$APP" || die "install failed"
echo "$DEVICE_NAME $UDID, $(xcrun simctl list devices | grep -B40 -F "$UDID" | grep -E '^-- ' | tail -1 | tr -d '-' | xargs)"

# ── Analyzer ─────────────────────────────────────────────────────────────────
if [ ! -x "$CACHE/analyze" ] || [ "$HERE/analyze.swift" -nt "$CACHE/analyze" ]; then
  swiftc -O -parse-as-library "$HERE/analyze.swift" -o "$CACHE/analyze" || die "analyzer did not compile"
fi

# ── Vehicles: two that have never been generated (A/B/C/E share the first, D takes the second)
pick_vehicles() {
  local picked
  picked="$(node "$HERE/backend.mjs" pick 2)" || return 1
  read -r V1_YEAR V1_MAKE V1_MODEL V2_YEAR V2_MAKE V2_MODEL <<EOF
$(printf '%s' "$picked" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const v=JSON.parse(s);console.log(v.map(x=>[x.year,x.make,x.model].join(" ")).join(" "))})')
EOF
  echo "A/B/C/E: $V1_YEAR $V1_MAKE $V1_MODEL    D: $V2_YEAR $V2_MAKE $V2_MODEL"
}
say "Vehicles"
pick_vehicles || die "could not pick never-generated vehicles"

RUN_ID="$(date +%m%d%H%M%S)"
ACCOUNTS="$OUT/accounts.jsonl"

run_case() { # <case> [email suffix for a second attempt]
  local c="$1" lc dir year make model same email password flow_rc extra=""
  lc="$(printf '%s' "$c" | tr 'A-Z' 'a-z')"
  dir="$OUT/$c"
  mkdir -p "$dir/frames"
  find "$dir/frames" -maxdepth 1 -name 'f_*.png' -delete
  rm -rf "$dir/maestro"
  rm -f "$dir/scene.mp4" "$dir/events.json" "$dir/video.json" "$dir/shots.json" "$dir/result.json" "$dir/proof.png" "$dir/maestro.log" "$dir/control.log"

  if [ "$c" = D ]; then year="$V2_YEAR"; make="$V2_MAKE"; model="$V2_MODEL"
  else year="$V1_YEAR"; make="$V1_MAKE"; model="$V1_MODEL"; fi
  if [ "$c" = B ]; then
    # A cache hit: the same vehicle when case A cached it, else one the cache already holds.
    read -r year make model same <<EOF
$(node "$HERE/backend.mjs" cached "$year" "$make" "$model" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const v=JSON.parse(s);console.log(v.year,v.make,v.model,v.same)})')
EOF
    [ "$same" = true ] || echo "case B: $V1_YEAR $V1_MAKE $V1_MODEL has no cache row, using $year $make $model, which does"
  fi
  email="schedgen-$lc-$RUN_ID${2:-}@example.com"
  password="Sg$(openssl rand -hex 6)A9x"
  printf '{"case":"%s","email":"%s","password":"%s"}\n' "$c" "$email" "$password" >> "$ACCOUNTS"

  say "Case $c: $year $make $model ($email)"
  [ "$c" = E ] && reduce_motion true
  [ "$c" = C ] && extra="--block-on-mount"
  # shellcheck disable=SC2086
  node "$HERE/control.mjs" --case "$c" --out "$dir" --udid "$UDID" --port "$PORT" --email "$email" --app-id "$APP_ID" --year "$year" --make "$make" --model "$model" $extra > "$dir/control.log" 2>&1 &
  CTRL_PID=$!
  for _ in $(seq 1 50); do curl -fsS "$CTRL/health" >/dev/null 2>&1 && break; sleep 0.1; done
  if [ "$c" = C ]; then pac_on || echo "could not set the proxy auto-config; case C will be reported as not verifiable"; sleep 2; fi

  maestro --device "$UDID" test "$HERE/flows/case-$lc.yaml" \
    -e APP_ID="$APP_ID" -e CTRL="$CTRL" -e EMAIL="$email" -e PASSWORD="$password" \
    -e YEAR="$year" -e MAKE="$make" -e MODEL="$model" \
    -e MILEAGE=84000 --debug-output "$dir/maestro" --flatten-debug-output > "$dir/maestro.log" 2>&1
  flow_rc=$?
  echo "maestro exit $flow_rc"
  sleep 2
  curl -fsS "$CTRL/stop" >/dev/null 2>&1 || kill "$CTRL_PID" 2>/dev/null
  wait "$CTRL_PID" 2>/dev/null
  CTRL_PID=""
  if [ "$c" = C ]; then pac_off; sleep 5; fi
  # The simulator's full system log is 10 MB+ a case and nothing here reads it.
  find "$dir/maestro" -name 'device-simulator.log' -delete 2>/dev/null
  [ "$c" = E ] && reduce_motion false

  # What cleanup needs beyond the email: the user id the watcher saw, and RevenueCat's app user
  # id as the app stored it. The stored id is taken only once this case's own sign-up was seen;
  # before that the container can still hold the id of whoever used this simulator last.
  local data plist rc_id="" signed_up="" user_id=""
  if [ -f "$dir/events.json" ]; then
    read -r signed_up user_id <<EOF
$(node -e 'const ev=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8")).events;console.log(ev.some((x)=>x.name==="signed_up")?"yes":"no",ev.find((x)=>x.name==="user_found")?.userId??"")' "$dir/events.json")
EOF
  fi
  if [ "$signed_up" = yes ]; then
    data="$(xcrun simctl get_app_container "$UDID" "$APP_ID" data 2>/dev/null)"
    for plist in "$data/Library/Preferences/com.revenuecat.user_defaults.plist" "$data/Library/Preferences/$APP_ID.plist"; do
      [ -z "$rc_id" ] && [ -f "$plist" ] && rc_id="$(/usr/libexec/PlistBuddy -c 'Print :com.revenuecat.userdefaults.appUserID.new' "$plist" 2>/dev/null)"
    done
  fi
  [ -n "$rc_id" ] && printf '{"case":"%s","email":"%s","rcAppUserId":"%s"}\n' "$c" "$email" "$rc_id" >> "$ACCOUNTS"
  [ -n "$user_id" ] && printf '{"case":"%s","email":"%s","userId":"%s"}\n' "$c" "$email" "$user_id" >> "$ACCOUNTS"

  if [ -f "$dir/scene.mp4" ]; then
    "$CACHE/analyze" video "$dir/scene.mp4" "$HERE/geometry.json" "$dir/video.json" 6
    "$CACHE/analyze" frames "$dir/frames" "$HERE/geometry.json" "$dir/shots.json"
  fi
  node "$HERE/verdict.mjs" --case "$c" --dir "$dir" --flow-rc "$flow_rc" --year "$year" --make "$make" --model "$model" --control "$OUT/A"
}

only_flow_failed() { # <result.json>
  node -e 'const r=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.exit(r.checks.some((k)=>k.pass===false&&k.name!=="maestro flow"&&k.name!=="recording")?1:0)' "$1" 2>/dev/null
}

for c in $(printf '%s' "$CASES" | tr ',' ' '); do
  case "$c" in A|B|C|D|E) ;; *) die "unknown case $c" ;; esac
  run_case "$c"
  # Maestro's own simulator driver can die mid-flow (seen once, on an accessibility snapshot
  # taken across a screen change). That says nothing about the app, so the case gets one more
  # go with a fresh account, and fresh never-generated vehicles in case the first go used one.
  # Only when nothing but the flow itself (or the missing recording) failed: a failure the
  # recording did show stands.
  if grep -qs "DeviceUnreachableException" "$OUT/$c/maestro/maestro.log" && only_flow_failed "$OUT/$c/result.json"; then
    say "Case $c: Maestro lost its simulator driver mid-flow; running the case once more"
    pick_vehicles || echo "could not pick fresh vehicles; reusing the current ones"
    run_case "$c" r
  fi
done

# ── Accounts ─────────────────────────────────────────────────────────────────
CLEANUP_BAD=0
if [ "$KEEP_ACCOUNTS" = 0 ] && [ -f "$ACCOUNTS" ]; then
  say "Deleting test accounts and their RevenueCat customers"
  if node "$HERE/backend.mjs" cleanup "$ACCOUNTS" | tee "$OUT/cleanup.json"; then
    rm -f "$ACCOUNTS"
  else
    CLEANUP_BAD=1
    echo "cleanup incomplete; $ACCOUNTS kept so it can be re-run: node e2e/schedgen/backend.mjs cleanup \"$ACCOUNTS\""
  fi
fi

say "Summary ($OUT)"
node "$HERE/verdict.mjs" --summary "$OUT"
summary_rc=$?
[ "$CLEANUP_BAD" = 0 ] || { echo "test accounts were not all deleted (see above)"; exit 1; }
exit "$summary_rc"
