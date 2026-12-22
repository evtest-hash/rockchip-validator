#!/usr/bin/env bash
# Run the Linux service on loopback against a private, simulated MASKROM board.
set -euo pipefail
exe=$1
tmp=$(mktemp -d)
pid=
cleanup() {
    if [ "$?" -ne 0 ]; then tail -15 "$tmp/server.log" >&2; fi
    for job in $(jobs -pr); do kill "$job" 2>/dev/null || true; done
    if [ -n "$pid" ]; then kill "$pid" 2>/dev/null || true; wait "$pid" || true; fi
    rm -rf "$tmp"
}
trap cleanup EXIT

export STATE_DIRECTORY="$tmp/state" RKVAL_TOOLS_DIR="$tmp/tools" RKVAL_WEB_ROOT="$tmp/web"
export RKVAL_HOST=127.0.0.1 RKVAL_PORT=$((20000 + RANDOM))
base="http://$RKVAL_HOST:$RKVAL_PORT"
mkdir -p "$RKVAL_TOOLS_DIR" "$RKVAL_WEB_ROOT"
echo 'static page' > "$RKVAL_WEB_ROOT/index.html"
ln -s /bin/false "$RKVAL_TOOLS_DIR/adb"
ln -s /bin/false "$RKVAL_TOOLS_DIR/rockchip-flash-tool-cli"
cat > "$RKVAL_TOOLS_DIR/RockchipDDRTestUtilityCLI" <<'TOOL'
#!/bin/sh
case "$1" in
    --list) echo '{"devices":[{"deviceID":"005-1.2-2207-350A-NA","pid":"0x350a"}]}' ;;
    --detect)
        echo "$4" >> "$STATE_DIRECTORY/detected"
        while [ -f "$STATE_DIRECTORY/pause" ]; do sleep .1; done
        sleep 1
        echo '{"pass":true,"serial":"1234123412341234","cpuid":"c0ffee01","detect":{"type":"LPDDR4","capacityMB":2048}}' ;;
    --solder) echo '{"pass":true,"solder":{"pass":true}}' ;;
    --eyescan) echo '{"pass":true,"eyescan":{"pass":true,"completed":true}}' ;;
    *) exit 1 ;;
esac
TOOL
chmod +x "$RKVAL_TOOLS_DIR/RockchipDDRTestUtilityCLI"

launch() {
    "$exe" >> "$tmp/server.log" 2>&1 &
    pid=$!
    for i in {1..100}; do
        if curl -fs "$base/" | grep -q 'static page'; then return; fi
        sleep .1
    done
    cat "$tmp/server.log" >&2
    exit 1
}

connect_observers() {
    rm -f "$tmp/a" "$tmp/b"
    curl -fsSN --max-time "$1" "$base/api/events" > "$tmp/a" &
    client=$!
    curl -fsSN --max-time "$1" "$base/api/events" > "$tmp/b" &
    other=$!
    for i in {1..50}; do
        if [ -s "$tmp/a" ] && [ -s "$tmp/b" ]; then break; fi
        sleep .1
    done
    grep -q '^data:' "$tmp/a"
    grep -q '^data:' "$tmp/b"
}

submit() {
    curl -sS -o "$tmp/reply" -w '%{http_code}' -H 'Content-Type: application/json' \
        -d '{"requestID":"'"$1"'","deviceIDs":["005-1.2-2207-350A-NA"],"selection":{"model":"AZ07","flow":"ddr","picked":[],"burninPhases":["A","B","C"],"scale":{"burninSeconds":60,"cycles":5,"emmcTargetN":1}}}' \
        "$base/api/batches"
}

first=$(cat /proc/sys/kernel/random/uuid)
second=$(cat /proc/sys/kernel/random/uuid)
launch
curl -fsS "$base/api/devices" | grep -F '005-1.2-2207-350A-NA'
curl -fsS "$base/api/draft" > "$tmp/draft"
grep -q '"model":"AZ08"' "$tmp/draft"
curl -fsS -H 'Content-Type: application/json' -d '{"model":"AZ07","flow":"emmc","refresh":false}' \
    "$base/api/draft" > "$tmp/draft"
grep -q '"E05"' "$tmp/draft"
grep -Fq '005-1.2-2207-350A-NA' "$tmp/draft"
connect_observers 120
touch "$STATE_DIRECTORY/pause"
test "$(submit "$first")" = 202
test "$(submit "$first")" = 202
test "$(submit "$second")" = 409
kill "$client" || true
wait "$client" || true

# A live folder exists during detection, but its contents are not a finished archive.
for i in {1..100}; do
    if [ -s "$STATE_DIRECTORY/detected" ]; then break; fi
    sleep .1
done
active=$(curl -fsS "$base/api/state" | sed -nE 's/.*"id":"([[:xdigit:]-]{36})".*/\1/p')
test -n "$active"
curl -fsS "$base/api/state" | grep -q '"tabStatus":"等待设备'
curl -fsS "$base/api/boards/$active" | grep -q '"hasFolder":false'
test "$(curl -s -o /dev/null -w '%{http_code}' "$base/api/runs/$active/archive")" = 404
rm "$STATE_DIRECTORY/pause"

# The batch must finish after its submitter and one of its observers have gone.
for i in {1..90}; do
    if curl -fsS "$base/api/requests/$first" | grep -q '"status":"finished"'; then break; fi
    sleep 1
done
curl -fsS "$base/api/state" | grep -q '"isFinished":true'
for i in {1..50}; do
    if grep -q '"isFinished":true' "$tmp/b"; then break; fi
    sleep .1
done
grep -q '"isFinished":true' "$tmp/b"
curl -fsS "$base/api/state" | grep -q '"tabStatus":"验证完成"'
kill "$other" || true
wait "$other" || true
test "$(wc -l < "$STATE_DIRECTORY/detected")" = 1
curl -fsS "$base/api/history" > "$tmp/history"
run=$(sed -n 's/.*"id":"\([^"]*\)".*/\1/p' "$tmp/history")
test "$run" = "$active"
curl -fsS "$base/api/boards/$run" > "$tmp/detail"
grep -q '"T03"' "$tmp/detail"
grep -q '"hasFolder":true' "$tmp/detail"
curl -fsS "$base/api/runs/$run" | grep -q '"passed"'
report=$(find "$STATE_DIRECTORY" -name '*-报告.md' -print -quit)
curl -fsS "$base/api/runs/$run/report" | cmp - "$report"
board=$(dirname "$report")
name=$(basename -- "$report" -报告.md).tar.gz
logs="$board/logs/T01"
mkdir -p "$logs" "$board/logs/T99"
echo measured > "$logs/test.log"
echo manifest > "$logs/MANIFEST.md"
echo private > "$board/logs/T99/test.log"
echo private > "$board/other.md"
ln -s "$tmp/server.log" "$logs/elsewhere"
curl -fsS "$base/api/runs/$run/logs" | grep -q test.log
curl -fsS "$base/api/runs/$run/logs/T01/test.log" | grep -q measured
test "$(curl -s -o /dev/null -w '%{http_code}' "$base/api/runs/$run/logs/T01/elsewhere")" = 404

mkdir -p "$STATE_DIRECTORY/images"
echo private > "$STATE_DIRECTORY/images/fw.img"
for endpoint in "api/archive" "api/runs/$run/archive"; do
    curl -fsS "$base/$endpoint" -D "$tmp/headers" -o "$tmp/export.tar.gz"
    expected=$name
    if [ "$endpoint" = api/archive ]; then expected=rockchip-validator.tar.gz; fi
    grep -Fiq "content-disposition: attachment; filename=$expected" "$tmp/headers"
    tar -tzf "$tmp/export.tar.gz" > "$tmp/files"
    test "$(wc -l < "$tmp/files")" = 4
    grep -q '/run.json$' "$tmp/files"
    grep -q '/logs/T01/test.log$' "$tmp/files"
    grep -q '/logs/T01/MANIFEST.md$' "$tmp/files"
    if grep -Eq 'elsewhere|/images/|fw.img|.requests/' "$tmp/files"; then exit 1; fi
    tar -xOzf "$tmp/export.tar.gz" --wildcards '*-报告.md' | cmp - "$report"
    tar -xOzf "$tmp/export.tar.gz" --wildcards '*/run.json' | cmp - "$board/run.json"
    tar -xOzf "$tmp/export.tar.gz" --wildcards '*/logs/T01/test.log' | cmp - "$logs/test.log"
done

# Another board in the same batch has a record and logs but no report.
sibling="$(dirname "$board")/005-1.3-2207-350A-NA"
otherRun=$(cat /proc/sys/kernel/random/uuid)
mkdir -p "$sibling/logs/T01"
sed "s/$run/$otherRun/g; s/1234123412341234/abcdabcdabcdabcd/g; s/005-1\.2/005-1.3/g" \
    "$board/run.json" > "$sibling/run.json"
echo sibling > "$sibling/logs/T01/test.log"
echo private > "$sibling/other.md"
curl -fsS "$base/api/runs/$otherRun/archive" -D "$tmp/headers" -o "$tmp/no-report.tar.gz"
grep -Fiq "content-disposition: attachment; filename=${name%1234123412341234.tar.gz}abcdabcdabcdabcd.tar.gz" "$tmp/headers"
test "$(tar -tzf "$tmp/no-report.tar.gz" | wc -l)" = 2
tar -xOzf "$tmp/no-report.tar.gz" --wildcards '*/run.json' | cmp - "$sibling/run.json"
tar -xOzf "$tmp/no-report.tar.gz" --wildcards '*/logs/T01/test.log' | cmp - "$sibling/logs/T01/test.log"

# Crash an active run, then restart with exactly the same state directory.
test "$(submit "$second")" = 202
for i in {1..100}; do
    if curl -fsS "$base/api/requests/$second" | grep -q '"status":"running"'; then break; fi
    sleep .1
done
curl -fsS "$base/api/requests/$second" | grep -q '"status":"running"'
kill -KILL "$pid"
wait "$pid" 2>/dev/null || true
pid=
launch
curl -fsS "$base/api/requests/$second" | grep -q '"status":"interrupted"'
curl -fsS "$base/api/state" | grep -q '"tabStatus":"已中断"'
grep -q '"status":"interrupted"' "$STATE_DIRECTORY/.requests/${second^^}.json"
test "$(submit "$second")" = 202
grep -q '"status":"interrupted"' "$tmp/reply"
test "$(submit "$first")" = 202
grep -q '"status":"finished"' "$tmp/reply"
curl -fsS "$base/api/state" | grep -q '"batches":\[\]'
curl -fsS "$base/api/runs/$run/report" | cmp - "$report"

# SIGTERM must finish both open SSE responses without waiting for a heartbeat.
connect_observers 10
kill -0 "$client" "$other"
kill -TERM "$pid"
for i in {1..20}; do
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep .05
done
if kill -0 "$pid" 2>/dev/null; then
    echo "Server failed to exit within one second with SSE clients connected" >&2
    kill -KILL "$pid" 2>/dev/null || true
    exit 1
fi
wait "$pid"
pid=
wait "$client"
wait "$other"
launch
curl -fsS "$base/api/runs/$run/report" | cmp - "$report"
echo "Server smoke tests passed"
