"""Who is sitting on the piece the player waits for?

Plays the engine's own game in-process (libtorrent only): head and tail first,
then the whole file with deadlines at a reader that walks the file in order.
Every time that reader has waited more than a second for a piece, prints the
piece's blocks: state, the peer each was asked from, that peer's speed and how
many requests it holds. Settings come from the command line, to compare:

  python3 tools/auditoria/quem_segura.py [seconds] [key=value ...]
  e.g.  quem_segura.py 40 whole_pieces_threshold=2
        quem_segura.py 40 quiet=true kick=true   (hang up on the peer that sits on the awaited piece)
"""
import collections, shutil, sys, tempfile, time
import libtorrent as lt

MAGNET = ("magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel"
          "&tr=udp://tracker.opentrackr.org:1337/announce&tr=udp://open.stealth.si:80/announce"
          "&tr=udp://tracker.torrent.eu.org:451/announce&tr=udp://open.demonii.com:1337/announce"
          "&tr=udp://tracker.dler.org:6969/announce")
SECONDS = next((int(a) for a in sys.argv[1:] if a.isdigit()), 40)
extra = {}
for a in sys.argv[1:]:
    if "=" in a:
        k, v = a.split("=", 1)
        extra[k] = {"true": True, "false": False}.get(v.lower(), int(v) if v.lstrip("-").isdigit() else v)
QUIET = extra.pop("quiet", False)
TARGET_MB = extra.pop("target_mb", 32)
MAGNET = extra.pop("magnet", MAGNET)  # any other torrent: its biggest file is read
KICK = extra.pop("kick", False)
# a peer is a crawler when it holds blocks of the awaited piece and is slower
# than this, while at least KICK_NEED other peers are KICK_RATIO times faster
KICK_BELOW = 64 * 1024
KICK_RATIO = 8
KICK_NEED = 3

save = tempfile.mkdtemp(prefix="pt-quem-")
ses = lt.session({"listen_interfaces": "0.0.0.0:0,[::]:0", "enable_dht": True, "enable_lsd": False,
                  "enable_upnp": False, "enable_natpmp": False, "enable_outgoing_utp": False,
                  "enable_incoming_utp": False, "connections_limit": 400, "alert_mask": 0,
                  "piece_timeout": 4, "request_timeout": 5, "strict_end_game_mode": False,
                  "close_redundant_connections": False, **extra})
h = None
try:
    p = lt.parse_magnet_uri(MAGNET)
    p.save_path = save
    p.flags |= lt.torrent_flags.default_dont_download
    p.flags &= ~(lt.torrent_flags.auto_managed | lt.torrent_flags.paused)
    h = ses.add_torrent(p)
    while not h.status().has_metadata:
        time.sleep(0.1)
    ti = h.torrent_file()
    fs = ti.files()
    idx = max(range(fs.num_files()), key=fs.file_size)
    plen = ti.piece_length()
    first = fs.file_offset(idx) // plen
    last = (fs.file_offset(idx) + fs.file_size(idx) - 1) // plen
    n = ti.num_pieces()
    print(f"peça {plen // 1024} KB ({plen // 16384} blocos); ficheiro: peças {first}-{last}; extra: {extra}", flush=True)
    h.prioritize_files([4 if i == idx else 0 for i in range(fs.num_files())])
    t = time.time()
    while h.get_file_priorities()[idx] == 0 and time.time() - t < 3:
        time.sleep(0.01)
    boot = set(range(first, min(first + 4, last + 1))) | {last}
    h.prioritize_pieces([7 if q in boot else 0 for q in range(n)])
    t0 = time.time()
    opened = False
    reader = first
    target = min(last, first + TARGET_MB * 1048576 // plen)
    ahead = max(2, 24 * 1048576 // plen)
    wait_from, waits, dumped = None, [], -1
    banned, ipf, last_kick = set(), lt.ip_filter(), 0.0
    marks = {}
    while time.time() - t0 < SECONDS and reader <= target:
        now = time.time()
        if not opened and all(h.have_piece(q) for q in boot):
            opened = True
            marks["boot_s"] = round(now - t0, 2)
            h.prioritize_pieces([4 if first <= q <= last else 0 for q in range(n)])
        if h.have_piece(reader):
            if wait_from is not None:
                waits.append((reader, round(now - wait_from, 2)))
                wait_from = None
            reader += 1
            if (reader - first) * plen >= 4 * 1048576 and "first_4mb_s" not in marks:
                marks["first_4mb_s"] = round(now - t0, 2)
            if opened:
                for k, q in enumerate(range(reader, min(reader + ahead, last + 1))):
                    if not h.have_piece(q):
                        h.set_piece_deadline(q, 150 * k)
            continue
        if wait_from is None:
            wait_from = now
            if opened:
                for k, q in enumerate(range(reader, min(reader + ahead, last + 1))):
                    if not h.have_piece(q):
                        h.set_piece_deadline(q, 150 * k)
        waited = now - wait_from
        if KICK and waited > 0.75 and now - last_kick > 0.25:
            last_kick = now
            entry = next((e for e in h.get_download_queue() if e["piece_index"] == reader), None)
            holders = {b["peer"] for b in entry["blocks"] if b["state"] == 1} if entry else set()
            if holders:
                infos = {pi.ip: pi for pi in h.get_peer_info()}
                speeds = sorted((pi.payload_down_speed for pi in infos.values()), reverse=True)
                for peer in holders:
                    pi = infos.get(peer)
                    if pi is None or peer[0] in banned:
                        continue
                    slow = pi.payload_down_speed
                    faster = sum(1 for v in speeds if v >= max(slow * KICK_RATIO, KICK_BELOW))
                    if slow < KICK_BELOW and faster >= KICK_NEED:
                        banned.add(peer[0])
                        ipf.add_rule(peer[0], peer[0], 1)
                        ses.set_ip_filter(ipf)
        if waited > 1.0 and dumped != reader and not QUIET:
            dumped = reader
            peers = {}
            for pi in h.get_peer_info():
                peers[pi.ip] = pi
            s = h.status()
            rates = sorted((pi.payload_down_speed for pi in peers.values()), reverse=True)
            print(f"\n t+{now - t0:5.1f}s à espera da peça {reader} há {waited:.1f}s | {s.num_peers} peers, "
                  f"{s.download_rate / 1024:.0f} KB/s no total, {h.file_progress()[idx] / 1048576:.1f} MB | "
                  f"peers mais rápidos (KB/s): {[r // 1024 for r in rates[:6]]}", flush=True)
            entry = next((e for e in h.get_download_queue() if e["piece_index"] == reader), None)
            if entry is None:
                print("   a peça não está na fila de download (ninguém a pediu)")
            else:
                names = {0: "livre", 1: "pedido", 2: "a gravar", 3: "feito"}
                held = collections.Counter()
                for bi, b in enumerate(entry["blocks"]):
                    if b["state"] == 1:
                        held[b["peer"]] += 1
                states = collections.Counter(names.get(b["state"], b["state"]) for b in entry["blocks"])
                print(f"   blocos: {dict(states)}")
                for peer, count in held.most_common():
                    pi = peers.get(peer)
                    if pi is None:
                        print(f"   {count} bloco(s) pedidos a um peer que já não está ligado")
                        continue
                    print(f"   {count} bloco(s) pedidos a um peer a {pi.payload_down_speed / 1024:.0f} KB/s, "
                          f"com {pi.download_queue_length} pedidos pendentes"
                          f"{' (snubbed)' if pi.flags & lt.peer_info.snubbed else ''}"
                          f"{' (choked)' if pi.flags & lt.peer_info.remote_choked else ''}")
        time.sleep(0.02)
    if wait_from is not None:
        waits.append((reader, round(time.time() - wait_from, 2)))
    got = (reader - first) * plen / 1048576
    long = [w for w in waits if w[1] >= 1.0]
    marks.update(read_mb=round(got, 1), in_s=round(time.time() - t0, 1), longest_wait_s=max((w[1] for w in waits), default=0),
                 waits_over_1s=len(long), seconds_in_long_waits=round(sum(w[1] for w in long), 1),
                 downloaded_mb=round(h.file_progress()[idx] / 1048576, 1), kicked=len(banned))
    print("\nRESUMO", {**extra, **({"kick": True} if KICK else {})} or "(como a app)", marks, flush=True)
finally:
    if h is not None:
        ses.remove_torrent(h, lt.session.delete_files)
    time.sleep(0.5)
    shutil.rmtree(save, ignore_errors=True)
