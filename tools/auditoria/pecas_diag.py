"""Why do the first pieces of the streamed file arrive last? Look inside:
for the head pieces, every second: have / priority / availability / state of
their blocks in the download queue. Variant A settings (what the app does)."""
import time, shutil, tempfile
import libtorrent as lt

MAGNET = ("magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel"
          "&tr=udp://tracker.opentrackr.org:1337/announce&tr=udp://open.stealth.si:80/announce"
          "&tr=udp://tracker.torrent.eu.org:451/announce")
save = tempfile.mkdtemp(prefix="pt-ltdiag-")
ses = lt.session({"listen_interfaces": "0.0.0.0:0,[::]:0", "enable_dht": True, "enable_lsd": False,
                  "enable_upnp": False, "enable_natpmp": False, "enable_outgoing_utp": False,
                  "enable_incoming_utp": False, "connections_limit": 400, "alert_mask": 0})
try:
    p = lt.parse_magnet_uri(MAGNET)
    p.save_path = save
    p.flags |= lt.torrent_flags.default_dont_download
    p.flags &= ~(lt.torrent_flags.auto_managed | lt.torrent_flags.paused)
    h = ses.add_torrent(p)
    while not h.status().has_metadata:
        time.sleep(0.1)
    ti = h.torrent_file(); fs = ti.files()
    print("ficheiros:", [(fs.file_path(i), fs.file_size(i), fs.file_offset(i)) for i in range(fs.num_files())])
    idx = max(range(fs.num_files()), key=fs.file_size)
    plen = ti.piece_length()
    first = fs.file_offset(idx) // plen
    last = (fs.file_offset(idx) + fs.file_size(idx) - 1) // plen
    print("peça", plen // 1024, "KB; ficheiro", idx, "peças", first, "a", last, "de", ti.num_pieces())
    h.prioritize_files([7 if i == idx else 0 for i in range(fs.num_files())])
    head = list(range(first, min(first + 4, last + 1)))
    for k, pc in enumerate(head):
        h.set_piece_deadline(pc, 200 * k)
    h.set_piece_deadline(last, 400)
    t0 = time.time()
    order = {}
    while time.time() - t0 < 45:
        time.sleep(1)
        s = h.status()
        have = [h.have_piece(pc) for pc in head + [last]]
        for pc in range(ti.num_pieces()):
            if pc not in order and h.have_piece(pc):
                order[pc] = round(time.time() - t0, 1)
        prio = [h.piece_priority(pc) for pc in head + [last]]
        avail = h.piece_availability()
        av = [avail[pc] if pc < len(avail) else -1 for pc in head + [last]]
        q = {e["piece_index"]: e for e in h.get_download_queue()}
        blocks = []
        for pc in head + [last]:
            e = q.get(pc)
            if not e:
                blocks.append("-")
            else:
                st = [b["state"] for b in e["blocks"]]
                blocks.append("".join(str(x) for x in st))  # 0 none 1 requested 2 writing 3 finished
        print(f"t+{time.time()-t0:4.0f}s {s.download_rate/1048576:5.2f}MB/s peers {s.num_peers:3d} done {len(order):4d}/{last-first+1} "
              f"have {have} prio {prio} avail {av} blocos {blocks}", flush=True)
        if all(have):
            break
    firsts = sorted(order.items(), key=lambda kv: kv[1])[:12]
    print("primeiras peças a chegar (índice, s):", firsts)
    print("cabeça chegou aos:", {pc: order.get(pc) for pc in head}, "cauda:", order.get(last))
finally:
    ses.remove_torrent(h, lt.session.delete_files)
    time.sleep(0.5)
    shutil.rmtree(save, ignore_errors=True)
