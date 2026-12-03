#!/usr/bin/env python3
"""Tiny TCP proxy used to interrupt a walreceiver connection deterministically.

usage: cutproxy.py LISTEN_PORT TARGET_PORT MODE_FILE LOG_FILE

MODE_FILE is re-read for every accepted connection and holds one of:
  pass      forward everything
  cut:N     forward at most N bytes from the target to the client, then close
  after:K:N like cut:N, but only for connections numbered > K (earlier ones pass)
  cutin:N   applies to connections that are already open: from the moment the
            file gets this content, forward N more bytes (from the target to the
            client) on each open connection, then close it. New connections
            while in this mode are cut the same way, counting from their start.
  block     close the connection immediately
"""
import socket, sys, threading, time

listen_port, target_port, mode_file, log_file = int(sys.argv[1]), int(sys.argv[2]), sys.argv[3], sys.argv[4]
lock = threading.Lock()
conn_no = 0
arm = {"epoch": 0, "bytes": None}

def watcher():
    last = None
    while True:
        m = mode()
        if m != last:
            last = m
            if m.startswith("cutin:"):
                arm["bytes"] = int(m.split(":")[1])
                arm["epoch"] += 1
                log("armed: cut every connection after %d more bytes" % arm["bytes"])
            else:
                arm["bytes"] = None
        time.sleep(0.02)

def log(msg):
    with lock, open(log_file, "a") as f:
        f.write("%s %s\n" % (time.strftime("%H:%M:%S"), msg))

def mode():
    try:
        return open(mode_file).read().strip() or "pass"
    except OSError:
        return "pass"

def pump(src, dst, limit, tag, counters, watch=False):
    seen = arm["epoch"] if watch else None
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            if watch and arm["epoch"] != seen:
                seen = arm["epoch"]
                limit = counters[0] + arm["bytes"]
            if limit is not None and counters[0] + len(data) > limit:
                data = data[: max(0, limit - counters[0])]
                if data:
                    dst.sendall(data)
                    counters[0] += len(data)
                log("%s CUT after %d bytes" % (tag, counters[0]))
                break
            dst.sendall(data)
            counters[0] += len(data)
    except OSError:
        pass
    finally:
        for s in (src, dst):
            try:
                s.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            s.close()

def handle(client, n):
    m = mode()
    tag = "conn#%d[%s]" % (n, m)
    if m == "block":
        log(tag + " refused")
        client.close()
        return
    limit = None
    if m.startswith("cutin:"):
        limit = int(m.split(":")[1])
    elif m.startswith("cut:"):
        limit = int(m.split(":")[1])
    elif m.startswith("after:"):
        _, k, nbytes = m.split(":")
        limit = int(nbytes) if n > int(k) else None
    try:
        server = socket.create_connection(("127.0.0.1", target_port))
    except OSError:
        client.close()
        return
    log(tag + " open")
    c2s, s2c = [0], [0]
    t = threading.Thread(target=pump, args=(client, server, None, tag + " c->s", c2s), daemon=True)
    t.start()
    pump(server, client, limit, tag + " s->c", s2c, watch=True)
    t.join(2)
    log("%s closed (s->c %d bytes)" % (tag, s2c[0]))

threading.Thread(target=watcher, daemon=True).start()
srv = socket.socket()
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", listen_port))
srv.listen(16)
while True:
    c, _ = srv.accept()
    conn_no += 1
    threading.Thread(target=handle, args=(c, conn_no), daemon=True).start()
