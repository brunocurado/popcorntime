"""Which settings get the FIRST pieces of a streamed file soonest?

The app measured 26.7 s for the first 64 KiB of a file while 11 MB of other
pieces arrived: the pieces the player needs are not winning. Variants, each on
a fresh session, interleaved, same torrent (Sintel, CC-BY), same file:

  A  today: file priority 7, deadlines on the first 4 pieces and the last one
  B  A + sequential_download
  C  file priority 1, the head/tail pieces at priority 7 + deadlines
  D  B + C
  E  A + quick timeouts: a peer sitting on a requested block is given up on
     after 4-5 s (defaults: 20 s / 60 s) and blocks may be asked from a second
     peer before the end of the download (strict_end_game_mode off)
  F  E + sequential_download
  G  no deadlines at all: file priority 1, head/tail pieces at priority 7
  H  A + request_queue_time 1 s (default 3): libtorrent only asks a peer for a
     deadline piece when that peer's queue is under 2 s, and the default keeps
     every queue at 3 s, so the deadline pieces wait for the end
  I  G + sequential_download
  J  bootstrap: at first ONLY the head (4 pieces) and the last piece are
     wanted, everything else priority 0. With nothing else to fetch every
     peer works on those blocks and libtorrent asks slow blocks again from
     the idle peers (end game), so the fastest peer wins each block.
  K  J + the quick timeouts of E

Prints, per run: seconds from "metadata in" to head (first 4 pieces) and tail
(last piece) on disk, and how many MB had been downloaded by then.
"""
import sys, time, shutil, os, tempfile
import libtorrent as lt

MAGNET = ("magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel"
          "&tr=udp://tracker.opentrackr.org:1337/announce&tr=udp://open.stealth.si:80/announce"
          "&tr=udp://tracker.torrent.eu.org:451/announce")
LIMIT = 60
ROUNDS = int(sys.argv[1]) if len(sys.argv) > 1 else 2
VARIANTS = (sys.argv[2] if len(sys.argv) > 2 else "ABCD")


def run(variant):
    save = tempfile.mkdtemp(prefix="pt-ltbench-")
    ses = lt.session({
        "listen_interfaces": "0.0.0.0:0,[::]:0", "enable_dht": True, "enable_lsd": False,
        "enable_upnp": False, "enable_natpmp": False,
        "enable_outgoing_utp": False, "enable_incoming_utp": False,
        "connections_limit": 400, "alert_mask": 0,
        **({"piece_timeout": 4, "request_timeout": 5, "strict_end_game_mode": False} if variant in "EFK" else {}),
        **({"request_queue_time": 1} if variant == "H" else {}),
    })
    try:
        p = lt.parse_magnet_uri(MAGNET)
        p.save_path = save
        p.flags |= lt.torrent_flags.default_dont_download
        p.flags &= ~(lt.torrent_flags.auto_managed | lt.torrent_flags.paused)
        h = ses.add_torrent(p)
        t0 = time.time()
        while not h.status().has_metadata:
            if time.time() - t0 > 60:
                return None
            time.sleep(0.1)
        meta = time.time() - t0
        ti = h.torrent_file()
        fs = ti.files()
        idx = max(range(fs.num_files()), key=fs.file_size)
        plen = ti.piece_length()
        first = fs.file_offset(idx) // plen
        last = (fs.file_offset(idx) + fs.file_size(idx) - 1) // plen
        head = list(range(first, min(first + 4, last + 1)))
        n = fs.num_files()
        low = variant in "CDGI"
        if variant in "JK":
            want = set(head + [last])
            h.prioritize_pieces([7 if pc in want else 0 for pc in range(ti.num_pieces())])
        else:
            h.prioritize_files([(1 if low else 7) if i == idx else 0 for i in range(n)])
        if variant in "BDFI":
            h.set_flags(lt.torrent_flags.sequential_download)
        if low:
            for pc in head + [last]:
                h.piece_priority(pc, 7)
        if variant not in "GIJK":
            for k, pc in enumerate(head):
                h.set_piece_deadline(pc, 200 * k)
            h.set_piece_deadline(last, 400)
        t1 = time.time()
        t_head = t_tail = None
        mb_head = mb_tail = None
        while time.time() - t1 < LIMIT and (t_head is None or t_tail is None):
            done = h.file_progress()[idx] / 1048576
            if t_head is None and all(h.have_piece(pc) for pc in head):
                t_head, mb_head = time.time() - t1, done
            if t_tail is None and h.have_piece(last):
                t_tail, mb_tail = time.time() - t1, done
            time.sleep(0.05)
        s = h.status()
        return dict(variant=variant, meta=round(meta, 2), piece_kb=plen // 1024,
                    head=None if t_head is None else round(t_head, 2), head_mb=None if mb_head is None else round(mb_head, 1),
                    tail=None if t_tail is None else round(t_tail, 2), tail_mb=None if mb_tail is None else round(mb_tail, 1),
                    peers=s.num_peers, rate_mbps=round(s.download_rate / 1048576, 2))
    finally:
        try:
            ses.remove_torrent(h, lt.session.delete_files)
        except Exception:
            pass
        time.sleep(0.5)
        del ses
        shutil.rmtree(save, ignore_errors=True)


results = []
for r in range(ROUNDS):
    for v in VARIANTS:
        out = run(v)
        print(f"ronda {r + 1}", out, flush=True)
        if out:
            results.append(out)
print("--- mediana por variante (s até ter a cabeça / a cauda)")
import statistics
for v in VARIANTS:
    hs = [x["head"] if x["head"] is not None else LIMIT for x in results if x["variant"] == v]
    ts = [x["tail"] if x["tail"] is not None else LIMIT for x in results if x["variant"] == v]
    if hs:
        print(v, "cabeça", statistics.median(hs), "cauda", statistics.median(ts), "runs", len(hs))
