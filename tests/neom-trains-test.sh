#!/bin/sh
# neom-trains: item states derived from the tracker and the tasks (landed > working > lost >
# failed > queued), and `migrate` (dry run changes nothing).
# Run: sh tests/neom-trains-test.sh
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
d=$(mktemp -d)
trap 'rm -rf "$d"' EXIT
mkdir -p "$d/r" "$d/claude/.services/manager"
export HOME="$d" NEOMOON_TRACKER_JSON="$d/t.json" NEOMOON_TASKS_DIR="$d/r"
tf="$d/claude/.services/manager/trains.json"
fail() { echo "FAIL: $*"; exit 1; }
cat >"$d/t.json" <<'EOF'
[{"id":901,"state":"DOING","title":"Lost one","milestone":"R9","tags":["agent"]},
 {"id":902,"state":"DONE","title":"Landed one","milestone":"R9","tags":[]},
 {"id":903,"state":"DOING","title":"Running one","milestone":"R9","tags":[]},
 {"id":904,"state":"TODO","title":"Failed one","milestone":"R9","tags":[]},
 {"id":905,"state":"TODO","title":"Queued one","milestone":"R9","tags":[]},
 {"id":906,"state":"DONE","title":"Landed beats running","milestone":"R9","tags":[]}]
EOF
echo '{"id":"a","kind":"agent","state":"lost","item":901,"started":1}' >"$d/r/a.json"
echo '{"id":"b","kind":"agent","state":"running","item":903,"started":1}' >"$d/r/b.json"
echo '{"id":"c","kind":"agent","state":"failed","item":904,"started":5}' >"$d/r/c.json"
echo '{"id":"c2","kind":"agent","state":"done","item":904,"started":2}' >"$d/r/c2.json"
echo '{"id":"e","kind":"agent","state":"running","item":906,"started":2}' >"$d/r/e.json"
echo '{"id":"d","kind":"cmd","title":"loose","state":"queued","train":"R9","started":2}' >"$d/r/d.json"
cat >"$tf" <<'EOF'
{"trains":[{"id":"R9","name":"Drill","state":"open","eta":"","items":[
  {"t":"old #905 text","kind":"work","state":"queued","must":true},
  {"t":"hand gate","kind":"gate","state":"queued","must":false},
  {"t":"nothing","kind":"x","state":"queued","must":false}]},
 {"id":"R1","name":"Old","state":"released","eta":"","items":[]}],
 "gates":[{"train":"R9","t":"g2","state":"queued"}]}
EOF
cp "$tf" "$d/before"
out=$(NEOMOON_TRAINS_SOURCE=tasks nu "$here/bin/neom-trains" show)
for want in '[lost] #901' '[landed] #902' '[working] #903' '[failed] #904' '[queued] #905' '[landed] #906' '[queued] loose' '[queued] g2'; do
    echo "$out" | grep -qF "$want" || fail "missing $want in: $out"
done
m=$(nu "$here/bin/neom-trains" migrate)
echo "$m" | grep -q "1 items to tracker ids, 2 gates, 1 released trains archived, 1 not mapped" || fail "migrate: $m"
cmp -s "$tf" "$d/before" || fail "dry run changed trains.json"
echo "trains test passed"
