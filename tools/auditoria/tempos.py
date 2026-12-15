"""Timing probe (read-only): source latencies + libtorrent helper cold/warm start.
Uses the app's own ltstream.py unchanged. The torrent is Sintel (Blender open movie, CC-BY);
only metadata is fetched (default_dont_download), then it is removed.
"""
import json, os, shutil, statistics, subprocess, sys, time, urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15"

def curl(url, data=None):
    cmd = ["curl", "-s", "-o", "/dev/null", "-m", "12", "-A", UA, "-w", "%{http_code} %{time_total}", url]
    if data:
        cmd += ["-H", "content-type: application/json", "-d", data]
    out = subprocess.run(cmd, capture_output=True, text=True).stdout.split()
    return out[0], float(out[1])

print("== episode sources (query: Breaking Bad S01E01, tt0903747) — 3 runs each, seconds")
knaben = json.dumps({"search_type": "100%", "search_field": "title", "query": "Breaking Bad S01E01",
                     "order_by": "seeders", "order_direction": "desc", "size": 50, "hide_unsafe": True, "hide_xxx": True})
srcs = {
    "torrentio": ("https://torrentio.strem.fun/stream/series/tt0903747:1:1.json", None),
    "kat (search page only)": ("https://kickasstorrents.to/usearch/Breaking%20Bad%20S01E01/", None),
    "knaben": ("https://api.knaben.org/v1", knaben),
    "torrentz": ("https://torrentz.cc/feed?q=Breaking+Bad+S01E01", None),
}
slowest = []
for name, (url, data) in srcs.items():
    runs = [curl(url, data) for _ in range(3)]
    ts = [t for _, t in runs]
    slowest.append(statistics.median(ts))
    print(f"  {name:24s} http {runs[0][0]}  runs {[round(t, 2) for t in ts]}  median {statistics.median(ts):.2f}")
print(f"  -> join waits for the slowest: {max(slowest):.2f} s (fastest alone: {min(slowest):.2f} s)")

print("== libtorrent helper (the app's ltstream.py)")
save = os.path.join(HERE, "lt-probe")
script = "/Users/mac/projects/popcorntime/crates/popcorntime-stream/src/ltstream.py"
t0 = time.time()
p = subprocess.Popen(["/opt/homebrew/bin/python3", "-W", "ignore", script, save], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
line = p.stdout.readline()
t_ready = time.time() - t0
print(f"  spawn -> READY: {t_ready:.2f} s  ({line.strip()})")
try:
    port = int(line.split()[1])
    def post(path, body, timeout=120):
        req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
        return json.loads(urllib.request.urlopen(req, timeout=timeout).read())
    trackers = ["udp://tracker.opentrackr.org:1337/announce", "udp://open.stealth.si:80/announce", "udp://tracker.torrent.eu.org:451/announce",
                "udp://open.demonii.com:1337/announce", "udp://tracker.dler.org:6969/announce"]
    magnet = "magnet:?xt=urn:btih:08ada5a7a6183aae1e09d831df6748d566095a10&dn=Sintel" + "".join("&tr=" + t for t in trackers)
    for label, wait in (("cold (right after READY, like the first Play)", 0), ("warm (session up for 20 s more)", 20)):
        time.sleep(wait)
        t1 = time.time()
        try:
            r = post("/add", {"magnet": magnet})
            dt = time.time() - t1
            print(f"  metadata {label}: {dt:.2f} s ({len(r['files'])} files)")
            post("/remove", {"id": r["id"]}, 20)
        except Exception as e:
            print(f"  metadata {label}: FAILED after {time.time() - t1:.1f} s: {e}")
finally:
    p.kill()
    p.wait()
    shutil.rmtree(save, ignore_errors=True)
    print("  helper killed, probe dir removed:", not os.path.exists(save))
