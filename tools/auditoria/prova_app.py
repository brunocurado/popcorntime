"""The app itself, proved on a swarm of one (no internet, nothing on screen's front).

  python3 tools/auditoria/prova_app.py cache|dead|next|all [--keep-log] [--shots <dir>]

  cache  leave a film half-way and close; the seed goes away; open it again:
         it must start from what stayed on disk, at the same second, with the
         same subtitle and nudge; a limit of 0 then empties the disk
  dead   the source dries up while the film plays: the reserve takes over at
         the same second
  next   with the episode all on disk the next one is fetched ahead; its seed
         goes away; "next" opens it from disk; the seen one leaves the disk

The app runs from mac/.build/debug (or PT_BIN) on scratch data, in the
background and muted; the torrents are seeded here, on 127.0.0.1.
Prints PASS/FAIL per check; exits 1 on any FAIL.
"""
import json, os, pathlib, shutil, subprocess, sys, time

HERE = pathlib.Path(__file__).resolve().parent
REPO = HERE.parents[1]
sys.path.insert(0, str(HERE))
from enxame_local import Seeder, make  # noqa: E402

SCRATCH = pathlib.Path.home() / ".hermes/profiles/mac/cache/scratch/pt-prova-app"
BIN = os.environ.get("PT_BIN") or str(REPO / "mac/.build/debug/PopcornTime")
fails = 0


def check(name, ok, detail=""):
    global fails
    fails += 0 if ok else 1
    print(("PASS  " if ok else "FAIL  ") + name + (f"  ({detail})" if detail != "" else ""), flush=True)


def run(scenario, seeds, limit_s=420, shots=None):
    """Run the app's self-test; stop seed N when the app asks. Returns {mark name: mark}."""
    data = SCRATCH / f"dados-{scenario}"
    shutil.rmtree(data, ignore_errors=True)
    report = SCRATCH / f"{scenario}.json"
    report.unlink(missing_ok=True)
    env = dict(os.environ, PT_DATA_DIR=str(data), PT_BG="1", PT_MUTE="1", PT_NO_SUBS="1", PT_REPORT=str(report),
               PT_AUTOTEST=scenario, PT_MAGNET=seeds[0].magnet)
    if len(seeds) > 1:
        env["PT_MAGNET2"] = seeds[1].magnet
    if shots:
        env["PT_SHOTS"] = shots
    app = subprocess.Popen([BIN], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    t0, handled, taken = time.time(), 0, 0
    at_stop = {}  # seed number -> bytes it had uploaded when it was stopped
    while app.poll() is None and time.time() - t0 < limit_s:
        time.sleep(0.25)
        try:
            d = json.loads(report.read_text())
        except (OSError, ValueError):
            continue
        asks = [m for m in d.get("marks", []) if m["what"] == "seed-stop-please"]
        for m in asks[handled:]:
            seeds[int(m["seed"]) - 1].stop()
            time.sleep(0.5)
            at_stop[int(m["seed"])] = seeds[int(m["seed"]) - 1].uploaded()
            print(f"      (seed {m['seed']} parado aos {m['t']} s)", flush=True)
        handled = len(asks)
        pics = [m for m in d.get("marks", []) if m["what"] == "shot"]
        if shots and len(pics) > taken and d.get("window"):
            taken = len(pics)
            time.sleep(0.8)
            os.makedirs(shots, exist_ok=True)
            subprocess.run(["screencapture", "-x", "-o", "-l", str(d["window"]), os.path.join(shots, pics[-1]["name"] + ".png")],
                           stderr=subprocess.DEVNULL)
    if app.poll() is None:
        app.kill()
        check(f"{scenario}: the self-test finished in {limit_s} s", False)
    try:
        d = json.loads(report.read_text())
    except (OSError, ValueError):
        d = {}
    if d.get("error"):
        check(f"{scenario}: no error in the report", False, d["error"])
    marks = {}
    for m in d.get("marks", []):
        marks[m["what"]] = m
    for name, m in marks.items():
        if name not in ("shot", "seed-stop-please"):
            print("      " + f"{m['t']:6.1f}s {name}: " + json.dumps({k: v for k, v in m.items() if k not in ("t", "what", "mpv")}, ensure_ascii=False)[:300], flush=True)
    if "--keep-log" in sys.argv or fails:
        for f in sorted((data / "logs").glob("app.*.log")):
            print("      --- registo da app:")
            print("".join("      " + line for line in f.read_text().splitlines(True)[-40:]), flush=True)
    # what each stopped seed sent after it was stopped: must be nothing
    marks["after-stop"] = {str(n): seeds[n - 1].uploaded() - b for n, b in at_stop.items()}
    return marks, data


def g(marks, name, field, default=None):
    return marks.get(name, {}).get(field, default)


def cache(video, shots):
    seed = Seeder(video, kbps=1500)
    try:
        m, data = run("cache", [seed], shots=shots)
    finally:
        seed.close()
    check("cache: the film starts from the seed", g(m, "first-visit", "started") is True, f"aberto em {g(m, 'first-visit', 'open_s')} s, motor {g(m, 'first-visit', 'engine')}")
    check("cache: half-way, with a subtitle file nudged +1 s", g(m, "leaving", "reached") is True and g(m, "leaving", "subtitle") == "file" and g(m, "leaving", "nudge") == 1,
          f"aos {g(m, 'leaving', 'at')} s, {g(m, 'leaving', 'mb')} de {g(m, 'leaving', 'of_mb')} MB")
    saved = g(m, "closed-first", "saved_position", 0)
    check("cache: closing keeps the film on disk and the place", g(m, "closed-first", "kept") is True and saved >= 60,
          f"{g(m, 'closed-first', 'on_disk_mb')} MB em disco, posição {saved}")
    check("cache: the app finds the kept source for the title", g(m, "kept-source", "found") is True)
    back = g(m, "second-visit", "resumed_at", -1)
    check("cache: with the seed gone it opens again from disk", g(m, "second-visit", "started") is True and g(m, "after-stop", "1") == 0,
          f"aberto em {g(m, 'second-visit', 'open_s')} s; o seed enviou {g(m, 'after-stop', '1')} bytes depois de parado; erro «{g(m, 'second-visit', 'error')}»")
    check("cache: at the same second", abs(back - saved) <= 6, f"guardado {saved}, retomou {back}")
    check("cache: with the same subtitle, text and nudge", g(m, "second-visit", "subtitle") == "file" and g(m, "second-visit", "subtitle_text") is True and g(m, "second-visit", "nudge") == 1,
          f"legenda {g(m, 'second-visit', 'subtitle')}, acerto {g(m, 'second-visit', 'nudge')}")
    check("cache: and plays", (g(m, "second-playing", "advanced") or 0) > 2, f"avançou {g(m, 'second-playing', 'advanced')} s em 4 s")
    check("cache: a limit of 0 empties the disk", g(m, "limit-zero", "emptied") is True)
    check("cache: clearing takes the kept subtitle too", g(m, "cleared", "subtitle_kept") is False)
    left = [p.name for p in (data / "cache" / "kept").glob("*")] if (data / "cache" / "kept").exists() else []
    check("cache: nothing left in the kept folder", left == [], str(left))


def dead(video_a, video_b):
    a, b = Seeder(video_a, kbps=700), Seeder(video_b, kbps=4000)
    try:
        m, _ = run("dead", [a, b])
    finally:
        a.close()
        b.close()
    check("dead: the film starts on the first source", g(m, "started", "ok") is True and g(m, "started", "source") == 0)
    left, back = g(m, "switched", "left_at", -1), g(m, "switched", "resumed_at", -99)
    check("dead: when it dries up the reserve takes over", g(m, "switched", "ok") is True and g(m, "switched", "torrent_changed") is True,
          f"{g(m, 'switched', 'after_s')} s depois de o seed parar; nota «{g(m, 'switched', 'note')}»; erro «{g(m, 'switched', 'error')}»")
    check("dead: at the same second", abs(back - left) <= 6, f"estava nos {left} s, retomou nos {back} s")
    check("dead: and plays on the reserve", (g(m, "playing-on-reserve", "advanced") or 0) > 2, f"avançou {g(m, 'playing-on-reserve', 'advanced')} s em 5 s")


def nxt(video_1, video_2):
    one, two = Seeder(video_1), Seeder(video_2)
    try:
        m, _ = run("next", [one, two])
    finally:
        one.close()
        two.close()
    check("next: episode 1 starts and the app knows there is a next", g(m, "episode-1", "started") is True and g(m, "episode-1", "next_known") is True)
    check("next: episode 1 ends up all on disk", g(m, "episode-1-complete", "ok") is True, f"{g(m, 'episode-1-complete', 'mb')} MB em {g(m, 'episode-1-complete', 'after_s')} s")
    check("next: then episode 2 is fetched ahead", g(m, "fetch-ahead-started", "ok") is True, str(g(m, "fetch-ahead-started", "title")))
    check("next: all of it, while episode 1 keeps playing", g(m, "episode-2-on-disk", "complete") is True and g(m, "episode-2-on-disk", "episode_1_still_playing") is True,
          f"{g(m, 'episode-2-on-disk', 'mb')} MB")
    check("next: with its seed gone, «next» opens it from disk", g(m, "episode-2", "started") is True and g(m, "after-stop", "2") == 0,
          f"aberto em {g(m, 'episode-2', 'open_s')} s; o seed enviou {g(m, 'after-stop', '2')} bytes depois de parado; erro «{g(m, 'episode-2', 'error')}»")
    check("next: and it plays", (g(m, "episode-2-playing", "advanced") or 0) > 2, f"avançou {g(m, 'episode-2-playing', 'advanced')} s em 4 s")
    check("next: both episodes are kept", g(m, "both-kept", "titles") == 2, f"{g(m, 'both-kept', 'on_disk_mb')} MB")
    check("next: the seen one leaves the disk, the one playing stays", g(m, "seen-one-gone", "titles") == 1 and g(m, "seen-one-gone", "kept_1") is False and g(m, "seen-one-gone", "kept_2") is True)


if __name__ == "__main__":
    which = next((a for a in sys.argv[1:] if not a.startswith("-")), "all")
    shots = sys.argv[sys.argv.index("--shots") + 1] if "--shots" in sys.argv else None
    shutil.rmtree(SCRATCH, ignore_errors=True)
    (SCRATCH / "seed").mkdir(parents=True)
    try:
        t = time.time()
        long_a = make(str(SCRATCH / "seed"), 150, "Enxame.Local.2026.1080p.mkv")
        long_b = make(str(SCRATCH / "seed"), 150, "Enxame.Local.2026.720p.OUTRO.mkv")
        ep1 = make(str(SCRATCH / "seed"), 150, "Enxame.Local.S01E01.mkv")
        ep2 = make(str(SCRATCH / "seed"), 90, "Enxame.Local.S01E02.mkv")
        print(f"vídeos de teste feitos em {time.time() - t:.0f} s ({os.path.getsize(long_a) / 1048576:.0f} MB cada um dos longos)", flush=True)
        if which in ("cache", "all"):
            print("== cache", flush=True)
            cache(long_a, shots)
        if which in ("dead", "all"):
            print("== dead", flush=True)
            dead(long_a, long_b)
        if which in ("next", "all"):
            print("== next", flush=True)
            nxt(ep1, ep2)
    finally:
        subprocess.run(["pkill", "-f", f"popcorntime-engine --cache {SCRATCH}"], stderr=subprocess.DEVNULL)
        shutil.rmtree(SCRATCH, ignore_errors=True)
    print("resultado:", "tudo PASS" if fails == 0 else f"{fails} FAIL")
    sys.exit(1 if fails else 0)
