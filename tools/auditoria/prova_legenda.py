"""The subtitle sync on a real episode: what the engine answers for each subtitle on offer.

  python3 tools/auditoria/prova_legenda.py <imdb> <show> <season> <episode> [text in the torrent's name]

Starts the engine on a scratch cache, streams the episode from the source
whose name has that text (default: the one with most live seeds), and asks
`subtitle_sync` for the first subtitles in Portuguese and English, from the
start (as the app does) and with a second window. Then the same with another
episode's subtitle, which must be left alone. Downloads the first 10 minutes
of the episode; not to be run while the app is streaming.
"""
import json, os, pathlib, re, shutil, signal, subprocess, sys, time, urllib.request

REPO = pathlib.Path(__file__).resolve().parents[2]
SCRATCH = pathlib.Path.home() / ".hermes/profiles/mac/cache/scratch/pt-prova-legenda"
imdb, show, season, episode = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
want = sys.argv[5] if len(sys.argv) > 5 else ""

if subprocess.run(["pgrep", "-f", "Popcorn Time.app/Contents/MacOS/PopcornTime"], capture_output=True).stdout.strip():
    logs = sorted((pathlib.Path.home() / "Library/Logs/app.popcorntime.mac").glob("app.*.log"))
    last = [l for l in logs[-1].read_text().splitlines() if " play " in l or " close " in l][-1:] if logs else []
    if last and " play " in last[0]:
        sys.exit("a app está a fazer stream: não corro agora")


def get(url):
    return urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"}), timeout=30).read()


def seconds(stamp):
    h, m, s = stamp.split(":")
    return int(h) * 3600 + int(m) * 60 + float(s.replace(",", "."))


def cues_of(url):
    text = get(url).decode("utf-8", "replace")
    found = re.findall(r"(\d\d:\d\d:\d\d[.,]\d+) --> (\d\d:\d\d:\d\d[.,]\d+)", text)
    return [{"start": seconds(a), "end": seconds(b)} for a, b in found]


def offered(s, e):
    return json.loads(get(f"https://opensubtitles-v3.strem.io/subtitles/series/{imdb}:{s}:{e}.json"))["subtitles"]


shutil.rmtree(SCRATCH, ignore_errors=True)
SCRATCH.mkdir(parents=True)
log = open(SCRATCH / "motor.txt", "w")
eng = subprocess.Popen([str(REPO / "target/release/popcorntime-engine"), "--cache", str(SCRATCH / "cache")],
                       stdout=subprocess.PIPE, stderr=log, text=True, env=dict(os.environ, PT_NO_KEYCHAIN="1"))
assert eng.stdout is not None
_, port, token = eng.stdout.readline().split()


def rpc(cmd, args=None, timeout=600):
    req = urllib.request.Request(f"http://127.0.0.1:{port}/rpc/{cmd}", data=json.dumps(args or {}).encode(),
                                 headers={"x-pt-token": token, "content-type": "application/json"})
    return json.loads(urllib.request.urlopen(req, timeout=timeout).read() or b"null")


try:
    found = rpc("episode_sources", {"imdb_code": imdb, "show": show, "season": season, "episode": episode})
    live = {h["hash"].lower(): h.get("seeds", 0) for h in rpc("torrent_health", {"hashes": [t["hash"] for t in found][:70]}) if h.get("trackers")}
    pool = [t for t in found if want.lower() in t["title"].lower()]
    src = max(pool, key=lambda t: live.get(t["hash"].lower(), 0))
    print(f"fonte: {src['title'][:70]} ({live.get(src['hash'].lower(), '?')} seeds agora)")
    magnet = rpc("magnet_url", {"hash": src["hash"], "name": src["title"]})
    hint = {"file_idx": src.get("file_idx"), "file_name": src.get("file_name"), "season": season, "episode": episode}
    began = time.time()
    info = rpc("stream_play", {"magnet": magnet, "hint": hint, "start_at": 0})
    print(f"stream em {time.time() - began:.1f} s: {info['file_name']}")

    mine = offered(season, episode)
    picks = [s for s in mine if s["lang"] == "por"][:2] + [s for s in mine if s["lang"] == "pob"][:1] + [s for s in mine if s["lang"] == "eng"][:1]
    other = [s for s in offered(season, episode - 1 if episode > 1 else episode + 1) if s["lang"] == "por"][:1]
    print(f"{'legenda':<28} {'janelas':<10} {'desvio s':>9} {'confiança':>9}  aplica   demorou")
    for label, subs, right in (("deste episódio", picks, True), ("de OUTRO episódio", other, False)):
        for s in subs:
            cues = cues_of(s["url"])
            for starts in ([0], [0, 300]):
                t0 = time.time()
                fit = rpc("subtitle_sync", {"url": info["url"], "cues": cues, "starts": starts})
                shift = fit.get("shift")
                print(f"{(s['lang'] + ' ' + s['id'] + ' ' + label)[:28]:<28} {str(starts):<10} {fit['offset']:>9.2f} {fit['confidence']:>9.2f}  "
                      f"{'sim ' + format(shift, '+.2f') if shift is not None else 'não':<8} {time.time() - t0:.1f} s"
                      + ("" if right or shift is None else "   <-- ERRADO: mexeu numa legenda de outro episódio"))
    rpc("stream_stop", {"keep": False})
finally:
    eng.send_signal(signal.SIGTERM)
    try:
        eng.wait(8)
    except Exception:  # noqa: BLE001
        eng.kill()
    # the torrent helper is the engine's child and takes a moment to go: wait
    # for it (it holds files in the scratch folder), then insist
    mine = ["pgrep", "-f", str(SCRATCH)]
    for _ in range(40):
        if not subprocess.run(mine, capture_output=True).stdout.strip():
            break
        time.sleep(0.25)
    else:
        subprocess.run(["pkill", "-f", str(SCRATCH)])
        time.sleep(0.5)
    log.close()
    wide = [l for l in (SCRATCH / "motor.txt").read_text().splitlines() if "wide search" in l]
    print("--- procura larga, como o motor a registou:")
    for l in wide:
        print("  ", re.sub(r"\x1b\[[0-9;]*m", "", l)[28:200])
    shutil.rmtree(SCRATCH, ignore_errors=True)
