# Standby cannot restart after a timeline switch interrupted mid-segment

Reproducers for a PostgreSQL standby that fails to start with:

```
LOG:   invalid magic number 0000 in WAL segment 000000020000000000000004, LSN 0/40E0000, offset 917504
FATAL: according to history file, WAL location 0/40DFFD0 belongs to timeline 1,
       but previous recovered WAL file came from timeline 2
```

The standby is never promoted: it fails on a plain restart, and keeps failing
on every following restart. The scripts use only stock PostgreSQL binaries and have been run against
PostgreSQL 18.7.

## The problem

When a standby switches to a new timeline, its walreceiver creates the new
timeline's copy of the *fork segment* (the segment that contains the fork
point) and fills it with what it receives. If the connection is cut before
everything up to the fork point has arrived, the file is left valid only up to
some offset *before* the fork point, followed by zeros.

On the next start, recovery needs the old-timeline WAL that is missing from
that file:

1. `XLogFileReadAnyTLI()` (`src/backend/access/transam/xlogrecovery.c`) scans
   timelines newest-first and opens the new timeline's file for the fork
   segment. It never checks how much of the file is valid.
2. Replay reaches the zeroed page and fails with `invalid magic number`.
3. `WaitForWALToBecomeAvailable()` (same file) tries to start the walreceiver.
   It looks up the timeline of the *start of the record being read*, which is
   before the fork point, so timeline 1. The last file read was timeline 2, and
   `tli < curFileTLI` raises the error ("according to history file, ...").
   `XLogFileReadAnyTLI()` states the restriction: *"We do not allow curFileTLI
   to go backwards"*.
4. Nothing repairs the partial file, so every restart fails the same way.

A restart only fails if the standby has to replay from a point before the
missing part, so no restartpoint may have moved its start point past it. The
scripts set `checkpoint_timeout = 1h` so that no timed restartpoint happens, and
they stop S2 with an immediate shutdown. A fast shutdown does not work: a
standby then performs a restartpoint at the last checkpoint record it replayed,
which here is the shutdown checkpoint of P, inside the missing part. Replay then
starts at that checkpoint record, which is read through a path that skips the
timeline check, so S2 hits `invalid magic number` but not the error above.

Related upstream discussion (still open):
<https://www.postgresql.org/message-id/aUpU9ThApQND8zVy@paquier.xyz>

## Scripts

| Script | Topology | What it shows |
|---|---|---|
| `tli_switch_walreceiver_cut.sh` | P → S1, P → S2; S2 is repointed to S1 after the promotion | The failure, with the partial file produced by the real walreceiver |
| `tli_switch_cascade.sh` | P → S1 → S2; no reconfiguration | The same failure on a live cascading connection, plus a control run |
| `cutproxy.py` | | TCP proxy used by both to cut the walreceiver connection |

Both scripts follow the same steps:

1. Start a primary P and two standbys, S1 and S2.
2. Generate WAL until the position is well inside a segment (2 to 12 MB), so
   the fork point falls mid-segment.
3. Stop P cleanly and promote S1 (timeline 2).
4. Cut the connection of S2 while it receives timeline 2, then block
   reconnections.
5. Crash S2 (immediate stop, like a crash) and start it again: it fails
   with the error above.

The cut is made by `cutproxy.py`, which sits between S2 and S1 and forwards
bytes until a budget is spent. The walreceiver streams the rest of timeline 1
and then restarts on timeline 2 from the start of the segment, so the budget
is chosen to run out about `TL2_BYTES` into that second stream, before the
fork point.

## Running

```
./tli_switch_walreceiver_cut.sh [workdir]
./tli_switch_cascade.sh [workdir]
```

Requirements: `bash`, `python3`, and PostgreSQL client and server binaries,
version 12 or later (`primary_conninfo` is set through `postgresql.auto.conf`).
The scripts use TCP ports 54401 to 54404 on `127.0.0.1`. They force
`log_destination = 'stderr'` so that the logs end up in `S2.log` even on
platforms that default to syslog (FreeBSD), because the result is decided from
that file.

| Variable | Default | Meaning |
|---|---|---|
| `PGBIN` | `pg_config --bindir` | Directory with `initdb`, `pg_ctl`, `psql`, `pg_basebackup`, `pg_controldata` |
| `TL2_BYTES` | `1048576` | Bytes of the timeline-2 stream S2 receives before the cut. Must stay below the fork offset in the segment, or the bug does not trigger |
| `NO_CUT` | unset | `tli_switch_cascade.sh` only. Control run without a network fault |

The scripts report one of three results:

| Result | Meaning |
|---|---|
| `RESULT: reproduced=yes` | S2 failed to start with the `belongs to timeline ... previous recovered WAL file came from timeline ...` error |
| `RESULT: reproduced=no` | S2 started normally |
| `RESULT: reproduced=inconclusive` | S2 did not start, but not with that error (exit status 2); see `S2.log` |

Without `workdir` a temporary directory is created. The data directories and
logs (`P.log`, `S1.log`, `S2.log`, `proxy.log`) stay there afterwards. The
script stops all instances when it exits.

## Expected output

The relevant lines of a run (LSNs vary between runs):

```
fork point 0/3235ED8, segment ...0000000000000003, offset in segment 2318040
TL2 segment on S2: non-zero data ends at offset 917504 (fork offset is 2318040)
LOG:   invalid magic number 0000 in WAL segment 000000020000000000000003, LSN 0/30E0000, offset 917504
FATAL: according to history file, WAL location 0/30DFF98 belongs to timeline 1, but previous recovered WAL file came from timeline 2
RESULT: reproduced=yes
```

With `NO_CUT=1 ./tli_switch_cascade.sh` S2 receives a complete timeline-2
segment and restarts without errors (`RESULT: reproduced=no`), and the script
checks that S2 catches up with S1. This shows that
the network cut is the trigger and not the cascade, the promotion or the crash
restart.

## Limitations

- Only tested on PostgreSQL 18.7. It has not been run on master or on older
  branches.
- Both scripts exercise the failure with a cut walreceiver connection. They do
  not explore other ways of ending up with a partial timeline-2 segment.
