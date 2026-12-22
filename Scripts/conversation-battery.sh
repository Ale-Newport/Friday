#!/usr/bin/env bash
# Plays Tests/Conversations/battery.json into the running Friday app and saves each timeline.
#
#   Scripts/conversation-battery.sh [conversation-id …]
#
# Needs Friday running with the local control channel on (Settings ▸ General) and the wake word enabled.
# Each utterance is synthesised to a WAV first (no playback); Friday then hears it through its microphone pipeline
# and answers aloud, so run it when sound is acceptable. Results: build/conversations/<timestamp>/<id>.json.
set -euo pipefail
cd "$(dirname "$0")/.."
CTL=${FRIDAYCTL:-$(ls -d build/DerivedData/Build/Products/*/fridayctl 2>/dev/null | head -1)}
if [ ! -x "$CTL" ]; then swift build --product fridayctl > /dev/null && CTL="$(swift build --show-bin-path)/fridayctl"; fi
[ -x "$CTL" ] || { echo "fridayctl not found: build it with 'swift build --product fridayctl'" >&2; exit 2; }
OUT="build/conversations/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$OUT"
python3 - "$OUT" "$@" <<'PY' > "$OUT/plan.tsv"
import json, sys
out, wanted = sys.argv[1], set(sys.argv[2:])
battery = json.load(open("Tests/Conversations/battery.json"))
for conversation in battery["conversations"]:
    if wanted and conversation["id"] not in wanted:
        continue
    for index, step in enumerate(conversation["steps"]):
        print(f"{conversation['id']}\t{index}\t{conversation['language']}\t{step['text']}")
PY
while IFS=$'\t' read -r id index language text; do
    "$CTL" --synthesize "$text" --language "$language" --output "$OUT/$id-$index.wav" > /dev/null
done < "$OUT/plan.tsv"
python3 - "$OUT" "$@" <<'PY'
import json, sys
out, wanted = sys.argv[1], set(sys.argv[2:])
battery = json.load(open("Tests/Conversations/battery.json"))
for conversation in battery["conversations"]:
    if wanted and conversation["id"] not in wanted:
        continue
    steps = []
    for index, step in enumerate(conversation["steps"]):
        entry = {"file": f"{out}/{conversation['id']}-{index}.wav"}
        for key in ("when", "delay"):
            if key in step:
                entry[key] = step[key]
        steps.append(entry)
    json.dump({"steps": steps}, open(f"{out}/{conversation['id']}.script.json", "w"))
PY
for script in "$OUT"/*.script.json; do
    id=$(basename "$script" .script.json)
    echo "== $id"
    "$CTL" --conversation "$script" --json > "$OUT/$id.json" || echo "   (fridayctl exited $?)"
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); [print("  ", e.get("t"), e.get("kind"), e.get("text","")[:120]) for e in (d.get("data") or d).get("timeline", [])]' "$OUT/$id.json" 2>/dev/null || true
done
echo "Timelines in $OUT (compare with the 'expect' of each conversation in Tests/Conversations/battery.json)."
