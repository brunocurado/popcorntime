"""What the catalogue says about each film's language, and how big its pictures are.

  python3 tools/auditoria/sonda_catalogo.py [pages]

Starts the engine on a scratch cache (no torrents: only the catalogue API),
reads `pages` pages of 50 in three orders and prints: the raw fields the API
sends per film that the app could filter on, how many films per language, and
the pixel size of the wide pictures of a few films.
"""
import collections, json, os, pathlib, shutil, signal, subprocess, sys, urllib.request

REPO = pathlib.Path(__file__).resolve().parents[2]
SCRATCH = pathlib.Path.home() / ".hermes/profiles/mac/cache/scratch/pt-sonda-catalogo"
PAGES = int(sys.argv[1]) if len(sys.argv) > 1 else 2

shutil.rmtree(SCRATCH, ignore_errors=True)
SCRATCH.mkdir(parents=True)
eng = subprocess.Popen([str(REPO / "target/release/popcorntime-engine"), "--cache", str(SCRATCH / "cache")],
                       stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, env=dict(os.environ, PT_NO_KEYCHAIN="1"))
assert eng.stdout is not None
_, port, token = eng.stdout.readline().split()


def rpc(cmd, args):
    req = urllib.request.Request(f"http://127.0.0.1:{port}/rpc/{cmd}", data=json.dumps(args).encode(),
                                 headers={"x-pt-token": token, "content-type": "application/json"})
    return json.loads(urllib.request.urlopen(req, timeout=60).read())


def size(url):
    try:
        data = urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"}), timeout=20).read()
        f = SCRATCH / "img"
        f.write_bytes(data)
        out = subprocess.run(["sips", "-g", "pixelWidth", "-g", "pixelHeight", str(f)], capture_output=True, text=True).stdout
        w = [l.split()[-1] for l in out.splitlines() if "pixel" in l]
        return f"{'x'.join(w)} ({len(data) // 1024} KB)"
    except Exception as e:  # noqa: BLE001
        return "ERR " + str(e)[:40]


try:
    first = None
    for sort in ("download_count", "date_added", "year"):
        langs = collections.Counter()
        examples = collections.defaultdict(list)
        for page in range(1, PAGES + 1):
            env = rpc("yts_list_movies", {"limit": 50, "page": page, "sortBy": sort, "orderBy": "desc"})
            for m in env["data"].get("movies") or []:
                first = first or m
                langs[m.get("language") or "?"] += 1
                if len(examples[m.get("language") or "?"]) < 3:
                    examples[m.get("language") or "?"].append(m.get("title", "")[:28])
        print(f"{sort}: " + ", ".join(f"{k} {v}" for k, v in langs.most_common()))
        for k, v in examples.items():
            if k not in ("en",):
                print(f"    {k}: {v}")
    print("campos por filme:", sorted((first or {}).keys()))
    for m in (rpc("yts_list_movies", {"limit": 3, "page": 1, "sortBy": "date_added", "orderBy": "desc"})["data"].get("movies") or []):
        print(m["title"][:30], "| background:", size(m.get("background_image", "")), "| original:", size(m.get("background_image_original", "")),
              "| large_cover:", size(m.get("large_cover_image", "")))
        d = rpc("yts_movie_details", {"movieId": m["id"], "withCast": True, "withImages": True})["data"]["movie"]
        print("    ", {k: size(d[k]) for k in ("large_screenshot_image1", "medium_screenshot_image1") if d.get(k)})
finally:
    eng.send_signal(signal.SIGTERM)
    try:
        eng.wait(8)
    except Exception:  # noqa: BLE001
        eng.kill()
    shutil.rmtree(SCRATCH, ignore_errors=True)
