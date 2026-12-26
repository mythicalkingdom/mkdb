#!/bin/sh
# A server and the client in a network of their own, where the line can be cut without any rights on the system.
# Needs unshare and nft; skipped, with a line saying so, where they cannot be used.
prog=$1
here=$(cd "$(dirname "$0")/.." && pwd)
own() { unshare --user --map-current-user --keep-caps --net "$@"; }
if [ ! -x /usr/sbin/nft ] || ! own sh -c 'ip link set lo up && /usr/sbin/nft add table inet probe' >/dev/null 2>&1; then
  echo "  dead line: skipped (no private network with a packet filter here)"
  exit 0
fi
own sh -c 'ip link set lo up && exec "$1" run "$2" deadline' sh "$here/tools/testdb.sh" "$prog"
