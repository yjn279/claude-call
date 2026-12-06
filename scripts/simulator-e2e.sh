#!/bin/bash
# シミュレーターの Watch アプリと Mac 用クライアントで、本番の中継を相手に通話を通しで確かめる。
# 前提は README の「開発」節。各段の PASS / FAIL を出し、1 つでも FAIL なら終了コード 1。
set -u
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SIM_NAME="${SIM_NAME:-claude-call-watch}"
CONFIG_DIR="$HOME/.config/claude-call"
RELAY_LOG="$HOME/Library/Logs/claude-call/relay.log"
WORK="$(mktemp -d)"
DERIVED="$ROOT/.build/simulator-e2e"
failed=0
SESSION_PID=""; UDID=""; BUNDLE_ID=""

pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; failed=1; }
stage() { # stage <名前> <コマンド...>。出力は $WORK/<名前>.log へ。
  local name="$1"; shift
  if "$@" >"$WORK/$name.log" 2>&1; then pass "$name"; else fail "$name（$WORK/$name.log）"; tail -15 "$WORK/$name.log" | sed 's/^/      /'; return 1; fi
}

# device.json は、テスト中にシミュレーターの偽のトークンで上書きされる。元に戻す（元が無ければ消す）。
if [ -e "$CONFIG_DIR/device.json" ]; then cp -p "$CONFIG_DIR/device.json" "$WORK/device.json.orig"; fi
cleanup() {
  [ -n "$SESSION_PID" ] && { touch "$WORK/stop"; wait "$SESSION_PID" 2>/dev/null; }
  xcrun simctl terminate "$UDID" "$BUNDLE_ID" >/dev/null 2>&1
  if [ -e "$WORK/device.json.orig" ]; then cp -p "$WORK/device.json.orig" "$CONFIG_DIR/device.json"; else rm -f "$CONFIG_DIR/device.json"; fi
  [ "${SIM_WAS_BOOTED:-1}" = 0 ] && xcrun simctl shutdown "$UDID" >/dev/null 2>&1
  rm -rf "$WORK"
  [ "$failed" = 0 ] && echo "全段 PASS" || echo "FAIL あり"
  exit "$failed"
}
trap cleanup EXIT

xcconfig() { sed -n "s/^$1 *= *//p" "$ROOT/Watch/Local.xcconfig" | head -1; }

# --- 前提 ---
[ -f "$ROOT/Watch/Local.xcconfig" ] || { fail "前提: Watch/Local.xcconfig がありません"; exit 1; }
HOST="$(xcconfig CLAUDE_CALL_HOST)"; TOKEN="$(xcconfig CLAUDE_CALL_TOKEN)"; BUNDLE_ID="$(xcconfig PRODUCT_BUNDLE_IDENTIFIER)"
UDID="$(xcrun simctl list devices -j | python3 -c "import json,sys; print(next((d['udid'] for r in json.load(sys.stdin)['devices'].values() for d in r if d['name']=='$SIM_NAME'),''))")"
[ -n "$UDID" ] || { fail "前提: シミュレーター $SIM_NAME がありません"; exit 1; }
[ "$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $TOKEN" "https://$HOST/sessions")" = 200 ] \
  || { fail "前提: 中継へ https://$HOST/sessions でつながりません（中継とトンネルを起動してください）"; exit 1; }
pass "前提（中継、Local.xcconfig、シミュレーター $SIM_NAME）"

# --- シミュレーターの起動、ビルド、インストール ---
SIM_WAS_BOOTED=0
xcrun simctl list devices | grep "$UDID" | grep -q Booted && SIM_WAS_BOOTED=1
stage シミュレーターの起動 xcrun simctl bootstatus "$UDID" -b || exit 1
stage ビルド xcodebuild -project "$ROOT/Watch/ClaudeCall.xcodeproj" -scheme ClaudeCall \
  -destination "platform=watchOS Simulator,id=$UDID" -derivedDataPath "$DERIVED" build-for-testing || exit 1
stage インストール xcrun simctl install "$UDID" "$DERIVED/Build/Products/Debug-watchsimulator/ClaudeCall.app" || exit 1

# --- テスト用 claude ---
python3 "$ROOT/scripts/test-session.py" "$WORK/stop" >"$WORK/session.out" 2>&1 &
SESSION_PID=$!
for _ in $(seq 60); do grep -q '^ready' "$WORK/session.out" && break; sleep 1; done
PROJECT="$(sed -n 's/^ready .*\/\(cc-e2e-[^/]*\)$/\1/p' "$WORK/session.out")"
[ -n "$PROJECT" ] || { fail "テスト用 claude の起動"; cat "$WORK/session.out"; exit 1; }
for _ in $(seq 30); do
  curl -s -H "Authorization: Bearer $TOKEN" "https://$HOST/sessions" | grep -q "$PROJECT" && break; sleep 1
done
curl -s -H "Authorization: Bearer $TOKEN" "https://$HOST/sessions" | grep -q "$PROJECT" \
  && pass "テスト用 claude の起動（$PROJECT）" || { fail "テスト用 claude が中継の一覧に出ません"; exit 1; }

# --- UI テスト ---
TEST_RUNNER_CC_E2E_PROJECT="$PROJECT" TEST_RUNNER_CC_E2E_RELAY_LOG="$RELAY_LOG" \
  stage UIテスト xcodebuild -project "$ROOT/Watch/ClaudeCall.xcodeproj" -scheme ClaudeCall \
  -destination "platform=watchOS Simulator,id=$UDID" -derivedDataPath "$DERIVED" test-without-building

grep -E "Executed [0-9]+ tests" "$WORK/UIテスト.log" | tail -1 | sed 's/^/      /'

# --- Mac 用クライアント ---
swiftc -O "$ROOT/scripts/wsclient.swift" -o "$WORK/wsclient" >"$WORK/swiftc.log" 2>&1 || { fail "クライアントのビルド"; cat "$WORK/swiftc.log"; exit 1; }
export CC_HOST="$HOST" CC_TOKEN="$TOKEN"
stage 音声なしの切断 "$WORK/wsclient" hangup "$PROJECT"
sleep 1
if tail -5 "$RELAY_LOG" | grep -q "通話終了: $PROJECT"; then pass "音声なしの切断で通話が終わる"; else fail "音声なしの切断で通話が終わる"; fi
say -v Kyoko -o "$WORK/q.aiff" "こんにちは。一足す一は、いくつですか。短く答えてください。"
afconvert -f WAVE -d LEI16@16000 -c 1 "$WORK/q.aiff" "$WORK/q.wav"
stage 音声の往復 "$WORK/wsclient" talk "$PROJECT" "$WORK/q.wav"
sed 's/^/      /' "$WORK/音声の往復.log"
