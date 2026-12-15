"""After a seek, how soon does the film at the new place arrive?

A swarm of one (no internet): a seed at a fixed speed, the helper streaming
the file. The "player" reads both ends, waits a moment, then jumps to the
middle and reads on in order, like mpv after a seek, while the rest of the
file keeps downloading. With one seed there are no slow peers to blame: what
is measured is the order the helper asks for pieces in.

  python3 tools/auditoria/prova_salto.py [kbps] [rounds]

Prints, per run: seconds from the jump to the first byte, to 1 MB and to 4 MB
there, the longest wait between two reads, and how much of the whole file had
arrived by then. At `kbps`, 4 MB cannot take less than 4096/kbps seconds.

Measured on 15-Dec-2026 at 1500 KB/s, medians: 15.7 s for the 4 MB and a 5.8 s
longest wait with libtorrent's default request_queue_time (3 s); 4.5 s and
0.6 s with 1 s (what the helper sets now).
"""
import json, os, pathlib, shutil, statistics, subprocess, sys, time, urllib.request

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
from enxame_local import Seeder, make  # noqa: E402

HELPER = HERE.parents[1] / "crates/popcorntime-stream/src/ltstream.py"
SCRATCH = pathlib.Path.home() / ".hermes/profiles/mac/cache/scratch/pt-prova-salto"
PY = "/opt/homebrew/bin/python3"
nums = [int(a) for a in sys.argv[1:] if a.isdigit()]
KBPS = nums[0] if nums else 1500
ROUNDS = nums[1] if len(nums) > 1 else 2


def one(video, size):
    save = SCRATCH / "kept"
    shutil.rmtree(save, ignore_errors=True)
    seed = Seeder(video, kbps=KBPS)
    helper = subprocess.Popen([PY, "-W", "ignore", str(HELPER), str(save)], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
    try:
        assert helper.stdout is not None
        base = f"http://127.0.0.1:{helper.stdout.readline().split()[1]}"

        def post(path, body):
            req = urllib.request.Request(base + path, data=json.dumps(body).encode(), headers={"content-type": "application/json"})
            return json.loads(urllib.request.urlopen(req, timeout=60).read())

        def read(start, end):
            return urllib.request.urlopen(urllib.request.Request(f"{base}/stream/{tid}/0", headers={"Range": f"bytes={start}-{end}"}), timeout=120)

        tid = post("/add", {"magnet": seed.magnet})["id"]
        post("/select", {"id": tid, "idx": 0})
        read(0, 65535).read()
        read(size - 65536, size - 1).read()
        time.sleep(3)  # the film plays for a moment from the start
        at = size // 2
        t0 = time.time()
        r = read(at, at + 6 * 1048576 - 1)
        got, last, worst, marks = 0, t0, 0.0, {}
        while True:
            chunk = r.read(65536)
            if not chunk:
                break
            now = time.time()
            if got == 0:
                marks["first_byte_s"] = round(now - t0, 2)
            else:
                worst = max(worst, now - last)
            last = now
            got += len(chunk)
            for mb in (1, 4):
                if got >= mb * 1048576 and f"{mb}mb_s" not in marks:
                    marks[f"{mb}mb_s"] = round(now - t0, 2)
                    if mb == 4:
                        st = json.loads(urllib.request.urlopen(f"{base}/status/{tid}", timeout=5).read())
                        marks["whole_file_mb_then"] = round(st["progress_bytes"] / 1048576, 1)
        marks["longest_wait_s"] = round(worst, 2)
        return marks
    finally:
        helper.kill()
        helper.wait()
        seed.close()


shutil.rmtree(SCRATCH, ignore_errors=True)
(SCRATCH / "seed").mkdir(parents=True)
try:
    video = make(str(SCRATCH / "seed"), 150, "Salto.2026.mkv")
    size = os.path.getsize(video)
    print(f"ficheiro {size / 1048576:.0f} MB, seed a {KBPS} KB/s: 4 MB não chegam em menos de {4096 / KBPS:.1f} s", flush=True)
    results = []
    for r in range(ROUNDS):
        out = one(video, size)
        results.append(out)
        print(f"ronda {r + 1}", out, flush=True)
    v = [x["4mb_s"] for x in results if "4mb_s" in x]
    w = [x["longest_wait_s"] for x in results]
    print(f"4 MB: mediana {statistics.median(v):.1f} s ({len(v)}/{ROUNDS}); maior espera: mediana {statistics.median(w):.1f} s")
finally:
    shutil.rmtree(SCRATCH, ignore_errors=True)
