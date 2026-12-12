#!/usr/bin/env sh
# Confirmation guard: fake claude + fake HA call. Held, yes runs, no/expiry drops, safe runs direct.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
svc=$here/../../container/services/voice/answerer.py
d=$(mktemp -d); trap 'rm -rf "$d"' EXIT
export VOICE_DIR=$d VOICE_ONCE=1 VOICE_CLAUDE=$here/fake-claude-ha HA_CALLS=$d/calls
mkdir -p "$d/requests"; touch "$d/enabled" "$d/calls"
UNLOCK='{"domain":"lock","action":"unlock","data":{"entity_id":"lock.front_door"}}'
say() { # id device text
	printf '%s' "{\"id\":\"$1\",\"device\":\"$2\",\"text\":$(python3 -c 'import json,sys;print(json.dumps(sys.argv[1]))' "$3"),\"ts\":1}" >"$d/requests/$1.json"
	python3 -I "$svc"
}
ans() { python3 -c "import json;print(json.load(open('$d/answers/$1.json'))['text'])"; }
calls() { wc -l <"$d/calls" | tr -d ' '; }
ck() { [ "$1" = "$2" ] || { echo "FAIL $3: got '$1' want '$2'"; exit 1; }; }

say a1 v "call $UNLOCK"; ck "$(ans a1)" "Confirm: unlock lock.front_door (lock)?" held; ck "$(calls)" 0 held-no-call
say a2 v "yes"; ck "$(ans a2)" done yes; ck "$(calls)" 1 yes-ran
say a3 v "call $UNLOCK"; say a4 v "no"; ck "$(ans a4)" "Okay, cancelled." no; ck "$(calls)" 1 no-dropped
say a5 v "yes"; ck "$(calls)" 1 yes-after-no
say a6 v "call $UNLOCK"; say a7 w "yes"; ck "$(calls)" 1 other-device
say a8 v "call $UNLOCK"
python3 - "$d" <<'PY'
import json,sys;p=sys.argv[1]+"/pending.json";j=json.load(open(p));j["exp"]=0;json.dump(j,open(p,"w"))
PY
say a9 v "yes"; ck "$(calls)" 1 expired
say b1 v 'call {"domain":"light","action":"turn_on","data":{"entity_id":"light.desk"}}'; ck "$(ans b1)" done direct; ck "$(calls)" 2 direct-ran
say b2 v 'call {"domain":"cover","action":"open_cover","data":{"entity_id":"cover.garage_door"}}'; ck "$(ans b2)" "Confirm: open cover cover.garage_door (cover)?" garage
echo "lock.*" >"$d/risky"; say b3 v 'call {"domain":"lock","action":"lock","data":{"entity_id":"lock.back"}}'; ck "$(calls)" 2 custom-list
grep -q "confirm denied" "$d/answerer.log" && grep -q "confirm expired" "$d/answerer.log" && grep -q "confirm granted" "$d/answerer.log" || { echo "FAIL log"; exit 1; }
echo "confirm: ok"
