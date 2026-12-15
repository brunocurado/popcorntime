"""The helper keeps what it downloaded: proved on a swarm of one (no internet).

  python3 tools/auditoria/prova_cache.py

1. a seed at 1 MB/s; the helper streams the file; the first MB is read
2. half-way, the torrent is removed with keep and the helper is killed
3. the seed goes away for good
4. a new helper opens the same magnet with nobody to ask: it must know the
   file, find the bytes it had, and serve the first MB again, identical
5. /kept lists it with what is on disk; /forget deletes it

Prints PASS/FAIL per check and exits 1 on any FAIL.
"""
import hashlib, json, os, shutil, subprocess, sys, time, urllib.request, pathlib

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from enxame_local import Seeder, make  # noqa: E402

HELPER = HERE.parents[1] / "crates/popcorntime-stream/src/ltstream.py"
SCRATCH = pathlib.Path.home() / ".hermes/profiles/mac/cache/scratch/pt-prova-cache"
PY = "/opt/homebrew/bin/python3"
fails = 0


def check(name, ok, detail=""):
    global fails
    fails += 0 if ok else 1
    print(("PASS  " if ok else "FAIL  ") + name + (f"  ({detail})" if detail else ""), flush=True)


class Helper:
    def __init__(self, save):
        self.p = subprocess.Popen([PY, "-W", "ignore", str(HELPER), str(save)], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        line = self.p.stdout.readline()
        if not line.startswith("READY"):
            raise RuntimeError("helper: " + line + self.p.stderr.read()[-600:])
        self.base = f"http://127.0.0.1:{line.split()[1]}"

    def post(self, path, body, timeout=60):
        req = urllib.request.Request(self.base + path, data=json.dumps(body).encode(), headers={"content-type": "application/json"})
        return json.loads(urllib.request.urlopen(req, timeout=timeout).read())

    def get(self, path, timeout=10):
        return json.loads(urllib.request.urlopen(self.base + path, timeout=timeout).read())

    def read(self, tid, idx, start, end, timeout=60):
        req = urllib.request.Request(f"{self.base}/stream/{tid}/{idx}", headers={"Range": f"bytes={start}-{end}"})
        return urllib.request.urlopen(req, timeout=timeout).read()

    def kill(self):
        self.p.kill()
        self.p.wait()


shutil.rmtree(SCRATCH, ignore_errors=True)
(SCRATCH / "seed").mkdir(parents=True)
h1 = h2 = seed = None
try:
    video = make(str(SCRATCH / "seed"), 60)
    size = os.path.getsize(video)
    truth = open(video, "rb").read()
    seed = Seeder(video, kbps=1024)
    print(f"ficheiro de teste: {size / 1048576:.1f} MB; seed a 1 MB/s em 127.0.0.1:{seed.port}", flush=True)

    h1 = Helper(SCRATCH / "kept")
    t0 = time.time()
    a = h1.post("/add", {"magnet": seed.magnet})
    tid = a["id"]
    check("metadata from the local seed", a["files"] and a["files"][0][1] == size, f"{time.time() - t0:.1f} s")
    h1.post("/select", {"id": tid, "idx": 0})
    first = h1.read(tid, 0, 0, 1048575)
    check("first MB served and identical to the file", first == truth[:1048576], f"{time.time() - t0:.1f} s")
    st = h1.get(f"/status/{tid}")
    check("status says whether it is still starting", isinstance(st.get("starting"), bool), str(st.get("starting")))
    while True:
        st = h1.get(f"/status/{tid}")
        if st["progress_bytes"] >= size * 0.45 or time.time() - t0 > 90:
            break
        time.sleep(0.5)
    before = st["progress_bytes"]
    check("about half downloaded before leaving", size * 0.4 <= before < size, f"{before / 1048576:.1f} of {size / 1048576:.1f} MB")
    h1.post("/remove", {"id": tid, "keep": True})
    folder = SCRATCH / "kept" / tid
    check("kept: folder, metadata and note are on disk", (folder / ".meta.torrent").exists() and (folder / ".pt.json").exists())
    h1.kill()
    h1 = None
    seed.close()
    seed = None
    print("seed e helper desligados; a reabrir sem ninguém a quem pedir…", flush=True)

    h2 = Helper(SCRATCH / "kept")
    listed = h2.get("/kept")
    mine = next((k for k in listed if k["id"] == tid), None)
    check("/kept lists it with what is really on disk", mine is not None and size * 0.3 < mine["on_disk"] <= size * 1.05 and not mine["active"],
          f"{(mine or {}).get('on_disk', 0) / 1048576:.1f} MB, name {(mine or {}).get('name')}")
    t1 = time.time()
    a = h2.post("/add", {"magnet": "magnet:?xt=urn:btih:" + tid}, timeout=20)
    check("opens with no peers (metadata was kept)", a["files"][0][1] == size, f"{time.time() - t1:.2f} s")
    h2.post("/select", {"id": tid, "idx": 0})
    again = h2.read(tid, 0, 0, 1048575, timeout=30)
    check("first MB served again from disk, identical", again == truth[:1048576], f"{time.time() - t1:.2f} s after reopening")
    time.sleep(1.5)
    st = h2.get(f"/status/{tid}")
    check("what was downloaded is still counted", st["progress_bytes"] >= before * 0.95, f"{st['progress_bytes'] / 1048576:.1f} MB now, {before / 1048576:.1f} MB before")
    # a part that never arrived must not be served as zeros: it waits (and here, times out)
    try:
        tail = h2.read(tid, 0, size - 65536, size - 1, timeout=4)
        check("the tail (fetched at the start) is identical", tail == truth[-65536:])
    except Exception as e:  # noqa: BLE001
        check("the tail (fetched at the start) is identical", False, str(e)[:60])
    h2.post("/forget", {"ids": [tid]})
    check("/forget leaves a torrent in use alone", folder.exists())
    h2.post("/remove", {"id": tid, "keep": True})
    h2.post("/forget", {"ids": [tid]})
    check("/forget deletes a kept one", not folder.exists())
    check("/kept is empty afterwards", h2.get("/kept") == [])
finally:
    for h in (h1, h2):
        if h:
            h.kill()
    if seed:
        seed.close()
    shutil.rmtree(SCRATCH, ignore_errors=True)
print("resultado:", "tudo PASS" if fails == 0 else f"{fails} FAIL")
sys.exit(1 if fails else 0)
