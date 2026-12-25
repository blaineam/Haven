#!/bin/sh
# Times a media transfer over iroh on a rate-limited link (Linux, root, iproute2). Bench only.
#   Scripts/bench-slow-link.sh <slowlink binary> <relay-put|relay-get|peer-send> <MiB> <rate, e.g. 1500kbit>
# LIMIT=<seconds> stops an attempt that is getting nowhere; PACE_KBPS paces the peer sender.
set -eu
BIN=$1 OP=$2 MIB=$3 RATE=$4
T="hv$$"
DIR=$(mktemp -d)
cleanup() {
  [ -n "${SRV:-}" ] && kill "$SRV" 2>/dev/null || true
  ip netns del "$T-a" 2>/dev/null || true
  ip netns del "$T-b" 2>/dev/null || true
  rm -rf "$DIR"
}
trap cleanup EXIT INT TERM
ip netns add "$T-a"; ip netns add "$T-b"
ip link add "$T-0" netns "$T-a" type veth peer name "$T-1" netns "$T-b"
for x in "a 0 1" "b 1 2"; do
  set -- $x
  ip -n "$T-$1" addr add "10.99.0.$3/24" dev "$T-$2"
  ip -n "$T-$1" link set "$T-$2" up; ip -n "$T-$1" link set lo up
  ip netns exec "$T-$1" tc qdisc add dev "$T-$2" root tbf rate "$RATE" burst 32k latency 300ms
done
export LIMIT="${LIMIT:-600}"
case $OP in
  peer-send) ip netns exec "$T-a" "$BIN" peer-serve "$MIB" >"$DIR/srv" 2>&1 & ;;
  *) ip netns exec "$T-a" "$BIN" relay-serve "$DIR/store" >"$DIR/srv" 2>&1 & ;;
esac
SRV=$!
i=0; until grep -qE '^[0-9a-f]{64} ' "$DIR/srv"; do i=$((i+1)); [ $i -gt 100 ] && { cat "$DIR/srv"; exit 1; }; sleep 0.2; done
read -r ID PORT <"$DIR/srv"
if [ "$OP" = relay-get ]; then   # put it there first, with no limit on the link
  ip netns exec "$T-a" tc qdisc del dev "$T-0" root; ip netns exec "$T-b" tc qdisc del dev "$T-1" root
  ip netns exec "$T-b" "$BIN" relay-put "$ID" "10.99.0.1:$PORT" "$MIB" >/dev/null
  ip netns exec "$T-a" tc qdisc add dev "$T-0" root tbf rate "$RATE" burst 32k latency 300ms
  ip netns exec "$T-b" tc qdisc add dev "$T-1" root tbf rate "$RATE" burst 32k latency 300ms
fi
ip netns exec "$T-b" "$BIN" "$OP" "$ID" "10.99.0.1:$PORT" "$MIB" | tee "$DIR/cli" || true
if [ "$OP" = peer-send ]; then
  FROM=$(sed -n 's/^START //p' "$DIR/cli")
  grep -E '^  [0-9]' "$DIR/srv" | tail -1 | awk -v s="$FROM" '{printf "RESULT peer-send: %s pieces across by %.1fs\n", $2, ($1-s)/1000}'
fi
