"""What a patient ask brings that the quick one misses, for one episode.

  python3 tools/auditoria/sonda_paciencia.py <imdb> <show name> <season> <episode> [rounds]

Each round starts a fresh engine (a cold start is when it happened: 16-Dec-2026,
Torrentio answered just after the 2.5 s soft deadline and Play was left with
three 3-6 seed torrents), asks for the episode's sources the quick way and then
with `patient: true`. One small request per source site; no torrent is opened.
"""
import collections, json, os, pathlib, shutil, signal, subprocess, sys, time, urllib.request

REPO = pathlib.Path(__file__).resolve().parents[2]
SCRATCH = pathlib.Path.home() / ".hermes/profiles/mac/cache/scratch/pt-sonda-paciencia"
imdb, show, season, episode = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
rounds = int(sys.argv[5]) if len(sys.argv) > 5 else 3
ENGINE = os.environ.get("PT_ENGINE_BIN") or str(REPO / "target/release/popcorntime-engine")


def ask(port, token, patient):
    body = {"imdb_code": imdb, "show": show, "season": season, "episode": episode, "patient": patient}
    req = urllib.request.Request(f"http://127.0.0.1:{port}/rpc/episode_sources", data=json.dumps(body).encode(),
                                 headers={"x-pt-token": token, "content-type": "application/json"})
    t0 = time.time()
    found = json.loads(urllib.request.urlopen(req, timeout=60).read())
    sites = collections.Counter(t["source"].split(" · ")[0] for t in found)
    best = max((t.get("seeds", 0) for t in found), default=0)
    return time.time() - t0, len(found), best, dict(sites)


more = 0
for n in range(1, rounds + 1):
    shutil.rmtree(SCRATCH, ignore_errors=True)
    SCRATCH.mkdir(parents=True)
    eng = subprocess.Popen([ENGINE, "--cache", str(SCRATCH / "cache")], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           text=True, env=dict(os.environ, PT_NO_KEYCHAIN="1"))
    assert eng.stdout is not None
    _, port, token = eng.stdout.readline().split()
    try:
        quick = ask(port, token, False)
        patient = ask(port, token, True)
    finally:
        eng.send_signal(signal.SIGTERM)
        eng.wait(timeout=10)
    more += patient[1] > quick[1]
    for name, r in (("rápido  ", quick), ("paciente", patient)):
        print(f"ronda {n} {name} {r[0]:5.2f} s | {r[1]:3d} fontes | melhor publicado {r[2]:4d} seeds | {r[3]}")
shutil.rmtree(SCRATCH, ignore_errors=True)
print(f"{more}/{rounds} rondas em que a pergunta paciente trouxe mais fontes")
