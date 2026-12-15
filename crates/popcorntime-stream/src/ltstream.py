"""libtorrent streaming helper for Popcorn Time (spawned by the Rust engine).

Why: on Bruno's line libtorrent over TCP measured a 6.65 MB/s median against
~1 MB/s for librqbit, and uTP sank libtorrent itself to ~0.7 MB/s — so TCP only.

Protocol (all on 127.0.0.1, port printed as "READY <port>" on stdout):
  POST /add     {"magnet"}            -> {"id", "files": [[name, size], ...], "piece"}  (waits for
                                         metadata; none to wait for when the torrent was kept;
                                         piece: bytes per piece)
  POST /select  {"id", "idx"}         -> {"ok": true}   download only that file
  GET  /stream/<id>/<idx>[/<name>]    -> the file, Range-capable; pieces at the read
                                         position get deadlines so they come first
  GET  /status/<id>                   -> {"progress_bytes", "total_bytes", "download_rate", "peers", "state",
                                          "starting"}  (starting: only the two ends are wanted yet)
  POST /remove  {"id", "keep"} | {"all": true} -> {"ok": true}   torrent dropped; its files too
                                         unless keep is true
  GET  /list                          -> {"ids": [...]}
  GET  /kept                          -> [{"id", "name", "size", "on_disk", "active", "used"}]
                                         what is on disk, torrent by torrent
  POST /forget  {"ids": [...]} | {"all": true} -> {"ok": true}   kept files deleted
                                         (never those of a torrent in use)

Each torrent lives in its own folder, <save>/<id>/, with its metadata beside
it: a kept one is opened again without asking the swarm for anything, and
libtorrent finds what is already there by checking the pieces.
The Rust side decides how many torrents run at once (the one playing, plus
the next episode once the first is complete).
"""

import json
import os
import re
import shutil
import socket
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from select import select as select_sockets

import libtorrent as lt

SAVE = sys.argv[1]
os.makedirs(SAVE, exist_ok=True)
META = ".meta.torrent"  # the torrent's metadata, so a kept one needs no peers to open
NOTE = ".pt.json"  # which file of it was streamed
METADATA_TIMEOUT = 240
PIECE_WAIT = 180  # a reader gives up after this long without the piece
WINDOW_BYTES = 24 * 1024 * 1024  # read-ahead that gets deadlines
CHUNK = 256 * 1024
# The start: both ends of the file first, and alone.
# Measured on Sintel (tools/auditoria/primeiras_pecas.py, arranque_motor.py,
# medians of 3): with the whole file wanted from the first second the first
# 512 KB arrived after 25 s, with 30-120 MB of other pieces already in; with
# only the two ends wanted, the first and last 64 KB after 1.5 s and 1.8 s
# and the first 4 MB after 5 s (21 s with a 2 MB head).
# Why (tools/auditoria/quem_segura.py): blocks of the awaited piece sit with
# crawlers (0-14 KB/s, 6-24 requests pending) while one peer sends 4 MB/s,
# and libtorrent only asks a block again from someone else when that peer has
# nothing else to ask for. With nothing else wanted, everyone works on them.
# Once both ends are in (or BOOT_MAX_S passed) the whole file is wanted, with
# deadlines on what the player reads next (see request_queue_time below for
# what makes those deadlines count).
HEAD_BYTES = 8 * 1024 * 1024  # container header and the first seconds of film
TAIL_BYTES = 1024 * 1024  # index at the end (mkv cues)
# An mp4 that keeps its index (moov) at the end cannot show a frame without
# all of it, and for an hour of film it is 2-4 MB (measured on two episodes:
# 2.22 MB and 3.47 MB): fetch that much of the end from the first moment.
TAIL_BYTES_MP4 = 4 * 1024 * 1024
BOOT_MAX_S = 30
# No progress for this long with the file unfinished: ask the trackers and
# the DHT again for peers (at most every REANNOUNCE_EVERY seconds).
STALL_S = 15
REANNOUNCE_EVERY = 30

ses = lt.session({
    "listen_interfaces": "0.0.0.0:0,[::]:0",
    "enable_dht": True,
    "enable_lsd": True,
    "enable_upnp": False,
    "enable_natpmp": False,
    # uTP's LEDBAT backs off on this wireless link: measured 10x slower
    "enable_outgoing_utp": False,
    "enable_incoming_utp": False,
    "connections_limit": 400,
    "alert_mask": 0,
    # a peer sitting on a block it was asked for is given up on in seconds,
    # not the default 20-60 s, and a slow block may be asked from a second
    # peer before the very end of the download
    "piece_timeout": 4,
    "request_timeout": 5,
    "strict_end_game_mode": False,
    # What the player waits for must be asked for NOW. libtorrent only gives a
    # deadline piece to a peer whose queue of requests is under 2 s long, and
    # by default keeps every busy peer's queue at 3 s: so no busy peer ever
    # qualified, and the awaited piece was left to chance among all the
    # others. Measured on a swarm of one seed at 1.5 MB/s
    # (tools/auditoria/quem_segura.py, enxame_local.py): longest wait while
    # reading in order 7.6-13.5 s with 3 s queues, 1.5 s with 1 s queues.
    "request_queue_time": 1,
    # With only the two ends wanted they are all in for a moment: libtorrent
    # then calls the torrent finished and, by default, hangs up on every seed
    # (measured without this: 42 peers to 4 in 10 s, half a minute to recover)
    "close_redundant_connections": False,
})

torrents = {}  # id (info-hash hex) -> handle
selected = {}  # id -> the file being streamed and how its download is going
lock = threading.Lock()


def handle(tid):
    with lock:
        return torrents.get(tid)


def folder(tid):
    return os.path.join(SAVE, tid)


def note_of(tid):
    try:
        with open(os.path.join(folder(tid), NOTE)) as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def listing(h):
    fs = h.torrent_file().files()
    return [[fs.file_path(i), fs.file_size(i)] for i in range(fs.num_files())]


def add(magnet):
    p = lt.parse_magnet_uri(magnet)
    tid = str(p.info_hashes.v1) if hasattr(p, "info_hashes") else str(p.info_hash)
    h = handle(tid)
    if h is not None:
        # already here: the next episode fetched ahead, or the same film again
        t0 = time.time()
        while not h.status().has_metadata:
            if time.time() - t0 > METADATA_TIMEOUT or handle(tid) is None:
                raise TimeoutError("the peers sent no metadata in 4 minutes — this source looks dead")
            time.sleep(0.2)
        return tid, listing(h)
    p.save_path = folder(tid)
    os.makedirs(p.save_path, exist_ok=True)
    had = set()
    try:
        p.ti = lt.torrent_info(os.path.join(p.save_path, META))
        n = p.ti.files().num_files()
        had = {i for i in note_of(tid).get("all", []) if isinstance(i, int) and 0 <= i < n}
    except Exception:  # noqa: BLE001 - no metadata kept (or unreadable): ask the swarm
        pass
    if had:
        # every file streamed from it before (a season pack has several) is
        # wanted from the first moment, so libtorrent checks the pieces
        # already in them instead of looking in its side ".parts" file;
        # select() narrows it down to one right after
        p.file_priorities = [4 if i in had else 0 for i in range(p.ti.files().num_files())]
    else:
        p.flags |= lt.torrent_flags.default_dont_download
    # added torrents start paused + auto-managed; ours runs right away and is
    # never queued behind anything
    p.flags &= ~(lt.torrent_flags.auto_managed | lt.torrent_flags.paused)
    h = ses.add_torrent(p)
    with lock:
        torrents[tid] = h
    t0 = time.time()
    while not h.status().has_metadata:
        if time.time() - t0 > METADATA_TIMEOUT:
            remove(tid)
            raise TimeoutError("the peers sent no metadata in 4 minutes — this source looks dead")
        if handle(tid) is None:
            raise RuntimeError("removed while waiting for metadata")
        time.sleep(0.2)
    meta = os.path.join(folder(tid), META)
    if not os.path.exists(meta):
        try:
            with open(meta, "wb") as f:
                f.write(lt.bencode(lt.create_torrent(h.torrent_file()).generate()))
        except Exception:  # noqa: BLE001 - without it the torrent is simply asked for again
            pass
    return tid, listing(h)


def select(tid, idx):
    h = handle(tid)
    if h is None:
        raise KeyError(tid)
    ti = h.torrent_file()
    plen = ti.piece_length()
    first, last = file_pieces(h, idx)
    # The file itself must be wanted, or libtorrent keeps its pieces in a side
    # ".parts" file and the reader finds an empty file. libtorrent applies file
    # priorities a moment later (after its disk thread) and then rewrites every
    # piece priority from them: wait for that before narrowing down.
    h.prioritize_files([4 if i == idx else 0 for i in range(ti.files().num_files())])
    t0 = time.time()
    while h.get_file_priorities()[idx] == 0 and time.time() - t0 < 3:
        time.sleep(0.01)
    head = range(first, min(first + -(-HEAD_BYTES // plen), last + 1))
    name = ti.files().file_path(idx).lower()
    tail_bytes = TAIL_BYTES_MP4 if name.endswith((".mp4", ".m4v", ".mov")) else TAIL_BYTES
    # counted from the file's own end: its last piece may hold only a few KB of it
    fs0 = ti.files()
    end = fs0.file_offset(idx) + fs0.file_size(idx)
    tail = range(max(first, (max(fs0.file_offset(idx), end - tail_bytes)) // plen), last + 1)
    ends = set(head) | set(tail)
    h.prioritize_pieces([7 if p in ends else 0 for p in range(ti.num_pieces())])
    try:
        fs = ti.files()
        every = sorted(set(note_of(tid).get("all", [])) | {idx})
        with open(os.path.join(folder(tid), NOTE), "w") as f:
            json.dump({"idx": idx, "name": fs.file_path(idx), "size": fs.file_size(idx), "all": every}, f)
    except OSError:
        pass
    now = time.time()
    with lock:
        selected[tid] = {"idx": idx, "first": first, "last": last, "ends": ends, "boot": True, "since": now,
                         "bytes": -1, "moved": now, "announced": 0.0}


def chosen(tid):
    with lock:
        return selected.get(tid)


def end_boot(h, st):
    """Both ends are in (or took too long): the whole file may download."""
    if st["boot"] and (all(h.have_piece(p) for p in st["ends"]) or time.time() - st["since"] > BOOT_MAX_S):
        st["boot"] = False
        h.prioritize_pieces([4 if st["first"] <= p <= st["last"] else 0 for p in range(h.torrent_file().num_pieces())])


def file_pieces(h, idx):
    ti = h.torrent_file()
    fs = ti.files()
    off, size, plen = fs.file_offset(idx), fs.file_size(idx), ti.piece_length()
    return off // plen, (off + max(size, 1) - 1) // plen


def remove(tid, keep=False):
    with lock:
        h = torrents.pop(tid, None)
        selected.pop(tid, None)
    if h is not None:
        ses.remove_torrent(h)
    if not keep:
        if h is not None:
            time.sleep(0.2)  # libtorrent lets go of the files first
        shutil.rmtree(folder(tid), ignore_errors=True)


def on_disk(path):
    """Bytes really written (the files are sparse: their size says nothing)."""
    total = 0
    for root, _, names in os.walk(path):
        for n in names:
            if n in (META, NOTE):
                continue
            try:
                total += os.stat(os.path.join(root, n)).st_blocks * 512
            except OSError:
                pass
    return total


def kept():
    out = []
    with lock:
        active = set(torrents)
    for tid in sorted(os.listdir(SAVE)):
        d = folder(tid)
        if not os.path.isdir(d) or not re.fullmatch(r"[0-9a-f]{40}", tid):
            continue
        n = note_of(tid)
        out.append({"id": tid, "name": os.path.basename(n.get("name") or ""), "size": n.get("size") or 0,
                    "on_disk": on_disk(d), "active": tid in active, "used": os.path.getmtime(d)})
    return out


def forget(ids):
    with lock:
        active = set(torrents)
    for tid in ids:
        if re.fullmatch(r"[0-9a-f]{40}", tid) and tid not in active:
            shutil.rmtree(folder(tid), ignore_errors=True)


def status(tid):
    h = handle(tid)
    if h is None:
        return None
    s = h.status()
    out = {"state": str(s.state), "download_rate": s.download_rate, "peers": s.num_peers,
           "progress_bytes": 0, "total_bytes": 0}
    st = chosen(tid)
    if s.has_metadata and st is not None:
        fs = h.torrent_file().files()
        done, total = h.file_progress()[st["idx"]], fs.file_size(st["idx"])
        out["progress_bytes"], out["total_bytes"] = done, total
        out["starting"] = bool(st["boot"])
        now = time.time()
        if done > st["bytes"]:
            st["bytes"], st["moved"] = done, now
        elif done < total and now - st["moved"] > STALL_S and now - st["announced"] > REANNOUNCE_EVERY:
            # nothing came in for a while: look for more peers
            st["announced"] = now
            try:
                h.force_reannounce()
                h.force_dht_announce()
            except Exception:  # noqa: BLE001 - older bindings lack one of them
                pass
    return out


def wait_piece(h, piece, tid, gone=lambda: False):
    """Block until `piece` is on disk. `gone` says the client hung up."""
    ti = h.torrent_file()
    st = chosen(tid)
    # never past the end of the streamed file (a pack's next episode)
    last = st["last"] if st is not None else ti.num_pieces() - 1
    window = max(2, WINDOW_BYTES // ti.piece_length())

    def booting():  # no deadlines meanwhile: they would make other pieces wanted
        return st is not None and st["boot"]

    if h.have_piece(piece):
        if not booting():
            # keep the window ahead busy anyway
            for k, p in enumerate(range(piece + 1, min(piece + window, last + 1))):
                if not h.have_piece(p):
                    h.set_piece_deadline(p, 300 + 150 * k)
        return True
    if booting():
        # resuming mid-film: the player reads there before both ends are in
        h.piece_priority(piece, 7)
    t0 = checked = time.time()
    asked = False
    while not h.have_piece(piece):
        now = time.time()
        if handle(tid) is None or now - t0 > PIECE_WAIT:
            return False
        if now - checked > 0.5:
            checked = now
            if gone():  # the player seeked away: nobody is reading this
                return False
        if not asked and not booting():
            asked = True
            for k, p in enumerate(range(piece, min(piece + window, last + 1))):
                if not h.have_piece(p):
                    h.set_piece_deadline(p, 150 * k)
        time.sleep(0.05)
    return True


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *a):
        pass

    def send_json(self, code, obj):
        body = json.dumps(obj).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        return json.loads(self.rfile.read(n) or b"{}")

    def do_POST(self):
        try:
            b = self.body()
            if self.path == "/add":
                tid, files = add(b["magnet"])
                self.send_json(200, {"id": tid, "files": files, "piece": handle(tid).torrent_file().piece_length()})
            elif self.path == "/select":
                select(b["id"], int(b["idx"]))
                self.send_json(200, {"ok": True})
            elif self.path == "/remove":
                ids = list(torrents) if b.get("all") else [b["id"]]
                for t in ids:
                    remove(t, keep=bool(b.get("keep")))
                self.send_json(200, {"ok": True})
            elif self.path == "/forget":
                forget([k["id"] for k in kept()] if b.get("all") else b.get("ids", []))
                self.send_json(200, {"ok": True})
            else:
                self.send_json(404, {"error": "not found"})
        except Exception as e:  # noqa: BLE001 - reported to the Rust side
            self.send_json(500, {"error": f"{type(e).__name__}: {e}"})

    def do_HEAD(self):
        self.do_GET(head=True)

    def do_GET(self, head=False):
        if self.path == "/list":
            with lock:
                return self.send_json(200, {"ids": list(torrents)})
        if self.path == "/kept":
            return self.send_json(200, kept())
        m = re.match(r"^/status/([0-9a-f]+)$", self.path)
        if m:
            s = status(m.group(1))
            return self.send_json(200 if s else 404, s or {"error": "unknown torrent"})
        m = re.match(r"^/stream/([0-9a-f]+)/(\d+)(?:/.*)?$", self.path)
        if not m:
            return self.send_json(404, {"error": "not found"})
        self.stream(m.group(1), int(m.group(2)), head)

    def stream(self, tid, idx, head):
        h = handle(tid)
        if h is None or not h.status().has_metadata:
            return self.send_json(404, {"error": "unknown torrent"})
        ti = h.torrent_file()
        fs = ti.files()
        size, foff, plen = fs.file_size(idx), fs.file_offset(idx), ti.piece_length()
        start, end = 0, size - 1
        rng = re.match(r"bytes=(\d*)-(\d*)", self.headers.get("Range", ""))
        if rng and (rng.group(1) or rng.group(2)):
            if rng.group(1):
                start = int(rng.group(1))
                if rng.group(2):
                    end = min(int(rng.group(2)), size - 1)
            else:  # suffix: last N bytes
                start = max(0, size - int(rng.group(2)))
            if start > end or start >= size:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        else:
            self.send_response(200)
        name = fs.file_path(idx)
        ctype = "video/mp4" if name.lower().endswith((".mp4", ".m4v")) else \
            "video/x-matroska" if name.lower().endswith(".mkv") else "application/octet-stream"
        self.send_header("Content-Type", ctype)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Length", str(end - start + 1))
        self.end_headers()
        if head:
            return
        path = os.path.join(folder(tid), name)
        pos = start
        fd = None

        def gone():
            # a GET has no body: readable with nothing to read = hung up
            try:
                readable, _, _ = select_sockets([self.connection], [], [], 0)
                return bool(readable) and self.connection.recv(1, socket.MSG_PEEK) == b""
            except OSError:
                return True

        try:
            while pos <= end:
                piece = (foff + pos) // plen
                if not wait_piece(h, piece, tid, gone):
                    return
                piece_end = (piece + 1) * plen - foff  # first byte after this piece, file-relative
                stop = min(end + 1, piece_end, pos + CHUNK)
                if fd is None:
                    for _ in range(100):  # created on the first write
                        if os.path.exists(path):
                            break
                        time.sleep(0.05)
                    fd = os.open(path, os.O_RDONLY)
                # exactly these bytes, never more: a buffered file object read
                # a few KB past the piece end (not downloaded yet: zeros) and
                # served those zeros again later — corrupt video (freezes)
                # and corrupt audio while the torrent was still coming in
                data = os.pread(fd, stop - pos, pos)
                if not data:
                    time.sleep(0.05)
                    continue
                self.wfile.write(data)
                pos += len(data)
        except (BrokenPipeError, ConnectionResetError):
            pass
        finally:
            if fd is not None:
                os.close(fd)


def orphan_watch():
    parent = os.getppid()
    while True:
        time.sleep(2)
        if os.getppid() != parent:  # the app died: don't keep downloading
            os._exit(0)


threading.Thread(target=orphan_watch, daemon=True).start()


def ticker():
    """Ends each stream's start without waiting for someone to ask."""
    while True:
        time.sleep(0.2)
        with lock:
            items = [(st, torrents.get(tid)) for tid, st in selected.items() if st["boot"]]
        for st, h in items:
            try:
                if h is not None:
                    end_boot(h, st)
            except Exception:  # noqa: BLE001 - the torrent went away meanwhile
                pass


threading.Thread(target=ticker, daemon=True).start()
server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
print(f"READY {server.server_address[1]}", flush=True)
server.serve_forever()
