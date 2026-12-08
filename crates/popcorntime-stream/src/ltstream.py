"""libtorrent streaming helper for Popcorn Time (spawned by the Rust engine).

Why: on Bruno's line libtorrent over TCP measured a 6.65 MB/s median against
~1 MB/s for librqbit, and uTP sank libtorrent itself to ~0.7 MB/s — so TCP only.

Protocol (all on 127.0.0.1, port printed as "READY <port>" on stdout):
  POST /add     {"magnet"}            -> {"id", "files": [[name, size], ...]}  (waits for metadata)
  POST /select  {"id", "idx"}         -> {"ok": true}   download only that file
  GET  /stream/<id>/<idx>[/<name>]    -> the file, Range-capable; pieces at the read
                                         position get deadlines so they come first
  GET  /status/<id>                   -> {"progress_bytes", "total_bytes", "download_rate", "peers", "state"}
  POST /remove  {"id"} | {"all": true} -> {"ok": true}   torrent and files dropped
  GET  /list                          -> {"ids": [...]}
One torrent streams at a time; the Rust side enforces that.
"""

import json
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import libtorrent as lt

SAVE = sys.argv[1]
os.makedirs(SAVE, exist_ok=True)
METADATA_TIMEOUT = 240
PIECE_WAIT = 180  # a reader gives up after this long without the piece
WINDOW_BYTES = 24 * 1024 * 1024  # read-ahead that gets deadlines
CHUNK = 256 * 1024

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
})

torrents = {}  # id (info-hash hex) -> handle
lock = threading.Lock()


def handle(tid):
    with lock:
        return torrents.get(tid)


def add(magnet):
    p = lt.parse_magnet_uri(magnet)
    p.save_path = SAVE
    p.flags |= lt.torrent_flags.default_dont_download
    # added torrents start paused + auto-managed; ours runs right away and is
    # never queued behind anything
    p.flags &= ~(lt.torrent_flags.auto_managed | lt.torrent_flags.paused)
    h = ses.add_torrent(p)
    tid = str(h.info_hash()) if hasattr(h, "info_hash") else str(h.info_hashes().v1)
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
    fs = h.torrent_file().files()
    files = [[fs.file_path(i), fs.file_size(i)] for i in range(fs.num_files())]
    return tid, files


def select(tid, idx):
    h = handle(tid)
    if h is None:
        raise KeyError(tid)
    n = h.torrent_file().files().num_files()
    h.prioritize_files([7 if i == idx else 0 for i in range(n)])
    first, last = file_pieces(h, idx)
    # container headers / indexes sit at both ends (mkv cues, mp4 moov)
    for k, p in enumerate(range(first, min(first + 4, last + 1))):
        h.set_piece_deadline(p, 200 * k)
    h.set_piece_deadline(last, 400)


def file_pieces(h, idx):
    ti = h.torrent_file()
    fs = ti.files()
    off, size, plen = fs.file_offset(idx), fs.file_size(idx), ti.piece_length()
    return off // plen, (off + max(size, 1) - 1) // plen


def remove(tid):
    with lock:
        h = torrents.pop(tid, None)
    if h is not None:
        ses.remove_torrent(h, lt.session.delete_files)


def status(tid):
    h = handle(tid)
    if h is None:
        return None
    s = h.status()
    out = {"state": str(s.state), "download_rate": s.download_rate, "peers": s.num_peers,
           "progress_bytes": 0, "total_bytes": 0}
    if s.has_metadata:
        fs = h.torrent_file().files()
        pri = h.get_file_priorities()
        idx = next((i for i, p in enumerate(pri) if p > 0), None)
        if idx is not None:
            out["progress_bytes"] = h.file_progress()[idx]
            out["total_bytes"] = fs.file_size(idx)
    return out


def wait_piece(h, piece, tid):
    """Deadlines on the read window, then block until `piece` is on disk."""
    ti = h.torrent_file()
    plen = ti.piece_length()
    window = max(2, WINDOW_BYTES // plen)
    last = ti.num_pieces() - 1
    if h.have_piece(piece):
        # keep the window ahead busy anyway
        for k, p in enumerate(range(piece + 1, min(piece + window, last + 1))):
            if not h.have_piece(p):
                h.set_piece_deadline(p, 300 + 150 * k)
        return True
    for k, p in enumerate(range(piece, min(piece + window, last + 1))):
        if not h.have_piece(p):
            h.set_piece_deadline(p, 150 * k)
    t0 = time.time()
    while not h.have_piece(piece):
        if handle(tid) is None or time.time() - t0 > PIECE_WAIT:
            return False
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
                self.send_json(200, {"id": tid, "files": files})
            elif self.path == "/select":
                select(b["id"], int(b["idx"]))
                self.send_json(200, {"ok": True})
            elif self.path == "/remove":
                ids = list(torrents) if b.get("all") else [b["id"]]
                for t in ids:
                    remove(t)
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
        path = os.path.join(SAVE, name)
        pos = start
        fd = None
        try:
            while pos <= end:
                piece = (foff + pos) // plen
                if not wait_piece(h, piece, tid):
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
server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
server.daemon_threads = True
print(f"READY {server.server_address[1]}", flush=True)
server.serve_forever()
