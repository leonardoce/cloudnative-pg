#!/usr/bin/env bash
#
# Reproducer (plain PostgreSQL), cascading-replication variant:
#
#   P --> S1 --> S2        (S2 streams from S1 through a fault-injecting proxy)
#
# P is stopped, S1 is promoted (timeline 2) and S2 follows the switch on its
# existing connection, with no reconfiguration. The network is cut while S2 is
# receiving the new timeline's copy of the fork segment, so S2 is left with a
# timeline-2 segment that is valid only up to a point *before* the fork point.
# S2 then cannot restart:
#   LOG:   invalid magic number 0000 in WAL segment 00000002..., LSN ..., offset ...
#   FATAL: according to history file, WAL location X belongs to timeline 1,
#          but previous recovered WAL file came from timeline 2
#
# Environment:
#   PGBIN       PostgreSQL bin directory (default: the output of pg_config --bindir)
#   TL2_BYTES   bytes of the timeline-2 stream S2 receives before the cut (default 1 MiB)
#   NO_CUT=1    control run: no network fault; S2 must restart fine
#
# Usage: ./tli_switch_cascade.sh [workdir]
set -euo pipefail

PGBIN=${PGBIN:-$(pg_config --bindir)}
WORK=${1:-$(mktemp -d "${TMPDIR:-/tmp}/tli-cascade.XXXXXX")}
P_PORT=54401 S1_PORT=54402 S2_PORT=54403 PROXY_PORT=54404
HERE=$(cd "$(dirname "$0")" && pwd)
SEG=$((16 * 1024 * 1024))
PAGE=8192

export PATH="$PGBIN:$PATH"
export PGHOST=127.0.0.1 PGDATABASE=postgres PGUSER=postgres

log() { printf '\n=== %s\n' "$*"; }
psql_at() { local port=$1; shift; psql -X -qAt -p "$port" "$@"; }
cleanup() {
	[ -n "${PROXY_PID:-}" ] && kill "$PROXY_PID" 2>/dev/null || true
	for d in P S1 S2; do
		[ -d "$WORK/$d" ] && pg_ctl -D "$WORK/$d" -m immediate stop >/dev/null 2>&1 || true
	done
}
trap cleanup EXIT

wait_for() { # description, command...
	local what=$1; shift
	for _ in $(seq 1 150); do "$@" >/dev/null 2>&1 && return 0; sleep 0.2; done
	echo "TIMEOUT waiting for: $what" >&2; exit 1
}
extent() { python3 -I -c 'import sys; d=open(sys.argv[1],"rb").read(); print(len(d.rstrip(b"\0")))' "$1"; }

conf() { # datadir port
	cat >>"$1/postgresql.conf" <<EOC
port = $2
listen_addresses = '127.0.0.1'
unix_socket_directories = ''
log_destination = 'stderr'
logging_collector = off
fsync = on
synchronous_commit = on
wal_level = replica
max_wal_senders = 10
hot_standby = on
wal_keep_size = '256MB'
checkpoint_timeout = '1h'
max_wal_size = '4GB'
EOC
}

log "workdir: $WORK"
mkdir -p "$WORK"
echo pass >"$WORK/proxy.mode"

log "init P; S1 follows P"
initdb -D "$WORK/P" -U postgres --auth=trust >/dev/null
conf "$WORK/P" $P_PORT
pg_ctl -D "$WORK/P" -l "$WORK/P.log" -w start >/dev/null
pg_basebackup -h 127.0.0.1 -p $P_PORT -U postgres -D "$WORK/S1" -R -X stream >/dev/null
echo "port = $S1_PORT" >>"$WORK/S1/postgresql.conf"
pg_ctl -D "$WORK/S1" -l "$WORK/S1.log" -w start >/dev/null

log "S2 follows S1 through the proxy (base backup taken from the standby S1)"
psql_at $P_PORT -c "checkpoint" >/dev/null
sleep 1
pg_basebackup -h 127.0.0.1 -p $S1_PORT -U postgres -D "$WORK/S2" -R -X stream -c fast >/dev/null
echo "port = $S2_PORT" >>"$WORK/S2/postgresql.conf"
echo "primary_conninfo = 'host=127.0.0.1 port=$PROXY_PORT user=postgres'" >>"$WORK/S2/postgresql.auto.conf"
python3 -I "$HERE/cutproxy.py" $PROXY_PORT $S1_PORT "$WORK/proxy.mode" "$WORK/proxy.log" &
PROXY_PID=$!
sleep 1
pg_ctl -D "$WORK/S2" -l "$WORK/S2.log" -w start >/dev/null

log "generate WAL until the position is well inside a segment (offset 2..12 MB)"
psql_at $P_PORT -c "create table t(i int, pad text)"
for _ in $(seq 1 200); do
	lsn=$(psql_at $P_PORT -c "select pg_current_wal_lsn()")
	off=$(psql_at $P_PORT -c "select (('x' || lpad(split_part('$lsn','/',2), 16, '0'))::bit(64)::bigint) % $SEG")
	if [ "$off" -gt $((2 * 1024 * 1024)) ] && [ "$off" -lt $((12 * 1024 * 1024)) ]; then break; fi
	psql_at $P_PORT -c "insert into t select g, repeat('x', 200) from generate_series(1, 2000) g" >/dev/null
done
echo "P position: $(psql_at $P_PORT -c 'select pg_current_wal_lsn()') (offset in segment: $off)"

log "stop P cleanly and wait for both standbys to replay the shutdown checkpoint"
pg_ctl -D "$WORK/P" -m fast -w stop >/dev/null
final=$(pg_controldata "$WORK/P" | awk -F': *' '/Latest checkpoint location/ {print $2}')
echo "P's shutdown checkpoint is at $final"
past() { [ "$(psql_at $1 -c "select pg_last_wal_replay_lsn() > '$final'::pg_lsn")" = t ]; }
wait_for "S1 past shutdown checkpoint" past $S1_PORT
wait_for "S2 past shutdown checkpoint" past $S2_PORT
echo "S1 replay: $(psql_at $S1_PORT -c 'select pg_last_wal_replay_lsn()')  S2 replay: $(psql_at $S2_PORT -c 'select pg_last_wal_replay_lsn()')"

if [ -z "${NO_CUT:-}" ]; then
	log "arm the proxy: S2's live connection will be cut TL2_BYTES into the timeline-2 stream"
	# After the promotion S1's walsender finishes timeline 1; S2 then restarts streaming on
	# timeline 2 from the start of the fork segment. The budget counts from now, and nothing
	# else flows on the connection before that, so it is spent inside that second stream.
	TL2_BYTES=${TL2_BYTES:-1048576}
	echo "cutin:$TL2_BYTES" >"$WORK/proxy.mode"
	wait_for "proxy armed" grep -q armed "$WORK/proxy.log"
fi

log "promote S1 -> timeline 2"
pg_ctl -D "$WORK/S1" -w promote >/dev/null
promoted() { [ "$(psql_at $S1_PORT -c 'select pg_is_in_recovery()')" = f ]; }
wait_for "S1 out of recovery" promoted
hist=$(ls "$WORK/S1/pg_wal"/00000002.history)
fork=$(awk '$1==1 {print $2}' "$hist")
echo "history: $(cat "$hist")"
fork_hi=${fork%%/*} fork_lo=${fork##*/}
fork_off=$(( 0x$fork_lo % SEG ))
fork_seg=$(printf '%08X%08X' $((0x$fork_hi)) $((0x$fork_lo / SEG)))
echo "fork point $fork, segment ...$fork_seg, offset in segment $fork_off"
psql_at $S1_PORT -c "insert into t select g, 'tl2' from generate_series(1, 1000) g" >/dev/null

tl2file="$WORK/S2/pg_wal/00000002$fork_seg"
tl1file="$WORK/S2/pg_wal/00000001$fork_seg"

if [ -z "${NO_CUT:-}" ]; then
	log "wait until the proxy has cut S2's connection, then block reconnections"
	cut_seen() { grep -q CUT "$WORK/proxy.log"; }
	wait_for "proxy cut" cut_seen
	echo block >"$WORK/proxy.mode"
	sleep 3
else
	log "control run (NO_CUT): wait for S2 to catch up on timeline 2"
	target2=$(psql_at $S1_PORT -c "select pg_current_wal_lsn()")
	caught0() { [ "$(psql_at $S2_PORT -c "select pg_last_wal_replay_lsn() >= '$target2'::pg_lsn")" = t ]; }
	wait_for "S2 caught up on TL2" caught0
fi
echo "--- proxy log"; cat "$WORK/proxy.log"
echo "--- S2 log (walreceiver / timeline lines)"
grep -E "started streaming|restarted WAL|fetching timeline|new target timeline|terminating walreceiver|FATAL|invalid magic|belongs to" "$WORK/S2.log" || true
ls -l "$WORK/S2/pg_wal" | grep -E "0000000[12]" || true
[ -f "$tl2file" ] || { echo "S2 has no $(basename "$tl2file")" >&2; exit 1; }
echo "TL2 segment on S2: non-zero data ends at offset $(extent "$tl2file") (fork offset is $fork_off)"
echo "TL1 segment on S2: non-zero data ends at offset $(extent "$tl1file")"

log "crash S2 (immediate stop, like a crash)"
pg_ctl -D "$WORK/S2" -m immediate -w stop >/dev/null 2>&1 || true
pg_controldata "$WORK/S2" | grep -E "Latest checkpoint location|REDO location|cluster state"

log "restart S2"
rm -f "$WORK/S2.log"
pg_ctl -D "$WORK/S2" -l "$WORK/S2.log" -w -t 20 start >/dev/null 2>&1 && started=yes || started=no
grep -E "invalid magic number|belongs to timeline|previous recovered|FATAL" "$WORK/S2.log" || true
# The bug is the startup process failing with this specific error. A start that merely fails or
# times out for another reason (for example a standby that cannot reach its upstream) is not it.
if grep -q "belongs to timeline .*previous recovered WAL file came from timeline" "$WORK/S2.log"; then
	repro=yes
elif [ "$started" = yes ]; then
	repro=no
else
	repro=inconclusive
fi
echo "RESULT: reproduced=$repro"
if [ "$repro" = inconclusive ]; then
	echo "S2 did not start, but not with the expected error; see $WORK/S2.log" >&2
	exit 2
fi

if [ "$repro" = no ]; then
	# Control run: S2 must be back in sync with S1.
	target2=$(psql_at $S1_PORT -c "select pg_current_wal_lsn()")
	caught2() { [ "$(psql_at $S2_PORT -c "select pg_last_wal_replay_lsn() >= '$target2'::pg_lsn")" = t ]; }
	wait_for "S2 caught up on TL2" caught2
	echo "rows on S1: $(psql_at $S1_PORT -c 'select count(*) from t'), rows on S2: $(psql_at $S2_PORT -c 'select count(*) from t')"
fi
echo "Logs and data directories are in $WORK"
