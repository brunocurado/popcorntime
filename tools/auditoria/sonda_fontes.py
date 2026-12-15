"""The sources of one episode as the app gets them: which are packs, how they are named.

  python3 tools/auditoria/sonda_fontes.py <imdb> <show name> <season> <episode>

Starts the engine on a scratch cache and asks for the episode's sources (one
small request per source site; no torrent is opened), then asks the trackers
how many seeds each has right now (one UDP packet per tracker).
"""
import json, os, pathlib, re, shutil, signal, subprocess, sys, urllib.request

REPO = pathlib.Path(__file__).resolve().parents[2]
SCRATCH = pathlib.Path.home() / ".hermes/profiles/mac/cache/scratch/pt-sonda-fontes"
imdb, show, season, episode = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
tag = f"S{season:02d}E{episode:02d}"

shutil.rmtree(SCRATCH, ignore_errors=True)
SCRATCH.mkdir(parents=True)
eng = subprocess.Popen([str(REPO / "target/release/popcorntime-engine"), "--cache", str(SCRATCH / "cache")],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=dict(os.environ, PT_NO_KEYCHAIN="1"))
assert eng.stdout is not None
_, port, token = eng.stdout.readline().split()
try:
    req = urllib.request.Request(f"http://127.0.0.1:{port}/rpc/episode_sources",
                                 data=json.dumps({"imdb_code": imdb, "show": show, "season": season, "episode": episode}).encode(),
                                 headers={"x-pt-token": token, "content-type": "application/json"})
    found = json.loads(urllib.request.urlopen(req, timeout=60).read())
    req = urllib.request.Request(f"http://127.0.0.1:{port}/rpc/torrent_health", data=json.dumps({"hashes": [t["hash"] for t in found][:70]}).encode(),
                                 headers={"x-pt-token": token, "content-type": "application/json"})
    live = {h["hash"].lower(): h for h in json.loads(urllib.request.urlopen(req, timeout=30).read()) if h.get("trackers")}
    packs = 0
    for t in sorted(found, key=lambda t: -(live.get(t["hash"].lower(), {}).get("seeds", -1))):
        own = re.sub(r"\s+", ".", t["title"].upper())
        pack = tag not in own
        packs += pack
        now = live.get(t["hash"].lower(), {}).get("seeds")
        print(f"{'PACK ' if pack else 'único'} agora {'?' if now is None else now:>5} | publicado {t.get('seeds', 0):5d} | {t.get('size') or '?':>9s} "
              f"{t.get('quality') or '?':>6s} {t['hash'][:8]} | {t['title'][:56]} | {(t.get('file_name') or '')[:34]}")
    print(f"{len(found)} fontes, {packs} são packs (o nome do torrent não tem {tag})")
finally:
    eng.send_signal(signal.SIGTERM)
    try:
        eng.wait(8)
    except Exception:  # noqa: BLE001
        eng.kill()
    shutil.rmtree(SCRATCH, ignore_errors=True)
