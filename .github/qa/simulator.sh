#!/usr/bin/env bash
# simulator.sh <iOS|watchOS> <device type> <name>: make the simulator a suite names, on the newest runtime that can host it.
set -euo pipefail
os="$1" type="$2" name="$3"
xcrun simctl list runtimes available -j | python3 -I -c '
import json, sys
r = [x for x in json.load(sys.stdin)["runtimes"] if x["platform"] == sys.argv[1] and x["isAvailable"]]
for x in sorted(r, key=lambda x: [int(n) for n in x["version"].split(".")], reverse=True): print(x["identifier"])' "$os" |
while read -r rt; do
  if id="$(xcrun simctl create "$name" "$type" "$rt" 2>/dev/null)"; then echo "$name on $rt" >&2; echo "$id"; break; fi
done | grep . || { echo "no $os runtime here can host $type" >&2; xcrun simctl list devicetypes | grep -iE "watch|ipad pro|iphone 17" >&2; exit 1; }
