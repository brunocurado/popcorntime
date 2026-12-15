"""How soon does the engine hand over the bytes a player asks for first?

Starts the real engine (target/release/popcorntime-engine) on a scratch cache,
plays Sintel (CC-BY) and reads, like a player would, the first 64 KiB, the
last 64 KiB and then the first 32 MiB in order, timing each from the moment
stream_play answered, with the longest wait between two reads (a wait is the
picture freezing). Then lists the subtitles (is the file's own fingerprint
sent?) and, with --hold, watches the download for a minute with nobody
reading, to see that the swarm is kept.

  python3 tools/auditoria/arranque_motor.py [rounds] [--hold]

Refuses to run while the installed app is streaming (it would steal its
bandwidth and spoil both measurements).
"""
import json, os, shutil, signal, subprocess, sys, threading, time, urllib.error, urllib.request, pathlib, glob

REPO = pathlib.Path(__file__).resolve().parents[2]
ENGINE = REPO / "target/release/popcorntime-engine"
SCRATCH = pathlib.Path.home() / ".hermes/profiles/mac/cache/scratch/pt-arranque"
MAGNET = ("magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel"
          "&tr=udp://tracker.opentrackr.org:1337/announce&tr=udp://open.stealth.si:80/announce"
          "&tr=udp://tracker.torrent.eu.org:451/announce&tr=udp://open.demonii.com:1337/announce"
          "&tr=udp://tracker.dler.org:6969/announce")


def someone_is_watching():
    """The installed apps log every stream_play / stream_stop."""
    for folder in ("app.popcorntime.nightly", "app.popcorntime.mac"):
        logs = sorted(glob.glob(str(pathlib.Path.home() / "Library/Logs" / folder / "*.log")), key=os.path.getmtime)
        logs = [f for f in logs if "console" not in f]
        if not logs or time.time() - os.path.getmtime(logs[-1]) > 6 * 3600:
            continue
        marks = [l for l in open(logs[-1], errors="replace") if "stream_play" in l or "stream_stop" in l]
        if marks and "stream_stop" not in marks[-1]:
            return folder
    return None


def one_round(n, hold):
    shutil.rmtree(SCRATCH, ignore_errors=True)
    SCRATCH.mkdir(parents=True)
    eng = subprocess.Popen([str(ENGINE), "--cache", str(SCRATCH / "cache"), "--logs", str(SCRATCH / "logs")],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
                           env=dict(os.environ, PT_NO_KEYCHAIN="1"))
    assert eng.stdout is not None
    _, port, token = eng.stdout.readline().split()

    def rpc(cmd, args=None):
        req = urllib.request.Request(f"http://127.0.0.1:{port}/rpc/{cmd}", data=json.dumps(args or {}).encode(),
                                     headers={"x-pt-token": token, "content-type": "application/json"})
        try:
            return json.loads(urllib.request.urlopen(req, timeout=200).read())
        except urllib.error.HTTPError as e:
            return {"HTTPERR": e.read().decode()[:300]}

    out = {"round": n}
    try:
        t0 = time.time()
        info = rpc("stream_play", {"magnet": MAGNET})
        tp = time.time()
        out["stream_play_s"] = round(tp - t0, 2)
        url, res = info["url"], {}

        def grab(name, rng):
            try:
                got = len(urllib.request.urlopen(urllib.request.Request(url, headers={"Range": rng}), timeout=150).read())
                res[name] = round(time.time() - tp, 2) if got else "0 bytes"
            except Exception as e:  # noqa: BLE001
                res[name] = "ERR " + str(e)[:60]

        def read_on():
            # in order, like a player filling its buffer
            try:
                r = urllib.request.urlopen(urllib.request.Request(url, headers={"Range": "bytes=0-33554431"}), timeout=150)
                got, last, worst = 0, time.time(), 0.0
                while True:
                    chunk = r.read(262144)
                    if not chunk:
                        break
                    now = time.time()
                    if got >= 1048576:  # the wait for the very first bytes is head_64k_s
                        worst = max(worst, now - last)
                    last = now
                    got += len(chunk)
                    if got >= 4194304 and "first_4mb_s" not in res:
                        res["first_4mb_s"] = round(now - tp, 2)
                res["longest_wait_s"] = round(worst, 2)
                res["first_32mb_s"] = round(time.time() - tp, 2) if got >= 33554432 else f"{got} bytes"
            except Exception as e:  # noqa: BLE001
                res["first_32mb_s"] = "ERR " + str(e)[:60]

        ths = [threading.Thread(target=grab, args=a) for a in
               [("head_64k_s", "bytes=0-65535"), ("tail_64k_s", "bytes=-65536")]] + [threading.Thread(target=read_on)]
        for t in ths:
            t.start()
        trace = []
        while time.time() - tp < 120 and "first_32mb_s" not in res:
            time.sleep(1)
            s = rpc("stream_status")
            trace.append(f"{time.time() - tp:.0f}s:{s['progress_bytes'] / 1048576:.1f}MB/{s['peers']}p")
        for t in ths:
            t.join(5)
        out.update(res)
        t = time.time()
        subs = rpc("subtitles_list", {"imdb_code": "tt1727587"})
        out["subtitles_s"], out["hashed"], out["tracks"] = round(time.time() - t, 2), subs.get("hashed"), len(subs.get("tracks", []))
        print(json.dumps(out), flush=True)
        print("   ", " ".join(trace[:12]), flush=True)
        if hold:
            for _ in range(12):
                time.sleep(5)
                s = rpc("stream_status")
                print(f"    +{time.time() - tp:3.0f}s {s['state']:11s} {s['progress_bytes'] / 1048576:6.1f} MB "
                      f"{s['download_mbps']:.2f} MB/s {s['peers']} peers", flush=True)
        rpc("stream_stop")
    finally:
        eng.send_signal(signal.SIGTERM)
        try:
            eng.wait(8)
        except Exception:  # noqa: BLE001
            eng.kill()
        time.sleep(2)
        shutil.rmtree(SCRATCH, ignore_errors=True)
    return out


if __name__ == "__main__":
    who = someone_is_watching()
    if who:
        sys.exit(f"não meço: há um stream a correr ({who})")
    rounds = next((int(a) for a in sys.argv[1:] if a.isdigit()), 1)
    results = []
    for i in range(rounds):
        if someone_is_watching():
            sys.exit("parei: começou um stream na app")
        results.append(one_round(i + 1, "--hold" in sys.argv))
    if rounds > 1:
        import statistics
        for k in ("head_64k_s", "tail_64k_s", "first_4mb_s", "first_32mb_s", "longest_wait_s"):
            v = [r[k] for r in results if isinstance(r.get(k), (int, float))]
            print(f"{k}: mediana {statistics.median(v):.1f} de {len(v)}/{rounds}" if v else f"{k}: sem valores")
