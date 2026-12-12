#!/usr/bin/env sh
# Unit test with a fake claude; with REAL=1 also one real question (no Home Assistant action).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
svc=$here/../../container/services/voice/answerer.py
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
export VOICE_DIR=$d VOICE_ONCE=1 VOICE_CLAUDE=$here/fake-claude
mkdir -p "$d/requests"
echo '{"id":"a1","device":"v","text":"hello there","ts":1}' >"$d/requests/a1.json"
python3 -I "$svc"
[ ! -e "$d/answers/a1.json" ] || { echo "FAIL: answered while disabled"; exit 1; }
touch "$d/enabled"
python3 -I "$svc"
python3 -c "
import json,sys;a=json.load(open('$d/answers/a1.json'))
assert a['text']=='You said **hello there**' and a['speak']=='You said hello there',a"
grep -q '^[0-9: -]* a1 [0-9]* ok$' "$d/answerer.log" && ! grep -q hello "$d/answerer.log" || { echo "FAIL: log"; exit 1; }
echo "fake: ok"
if [ "${REAL:-}" = 1 ]; then
	unset VOICE_CLAUDE; rm -f "$d/answers/"*
	echo '{"id":"r1","device":"v","text":"what time is it","ts":1}' >"$d/requests/r1.json"
	python3 -I "$svc"
	cat "$d/answers/r1.json"; echo; tail -1 "$d/answerer.log"
fi
