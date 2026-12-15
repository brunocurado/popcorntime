"""A swarm of one, on this Mac: tests that need a torrent without the internet.

Nothing leaves 127.0.0.1, so it can run while a film is playing in the app
without touching its bandwidth, and the "seed" can be slowed, stopped and
brought back on purpose (a source that dries up half-way).

  enxame_local.py make <dir> [seconds] [name]   a real video (ffmpeg test picture + tone)
  enxame_local.py seed <file> [--kbps N] [--port P]
        seeds it on 127.0.0.1 and prints one line:  MAGNET <magnet with x.pe=127.0.0.1:port>
        then obeys its stdin, one word per line:
          stop    hang up on everyone and refuse new peers (the seed is gone)
          go      seed again
          quit

`seed` can also be imported: Seeder(path, kbps=..., port=...).magnet / .stop() / .go() / .close()
"""
import os, subprocess, sys, time
import libtorrent as lt


def make(folder, seconds=90, name="Enxame.Local.S01E01.mkv"):
    """~0.5 MB per second of 720p H.264 + AAC, with a keyframe every second."""
    os.makedirs(folder, exist_ok=True)
    out = os.path.join(folder, name)
    subprocess.run(["ffmpeg", "-v", "error", "-y",
                    "-f", "lavfi", "-i", f"testsrc2=size=1280x720:rate=24:duration={seconds}",
                    "-f", "lavfi", "-i", f"sine=frequency=440:duration={seconds}",
                    "-c:v", "libx264", "-preset", "veryfast", "-b:v", "4M", "-minrate", "4M", "-maxrate", "4M",
                    "-bufsize", "8M", "-g", "24", "-pix_fmt", "yuv420p", "-c:a", "aac", "-b:a", "128k", out], check=True)
    return out


class Seeder:
    def __init__(self, path, kbps=0, port=0):
        self.path = os.path.abspath(path)
        self.ses = lt.session({"listen_interfaces": f"127.0.0.1:{port}", "enable_dht": False, "enable_lsd": False,
                               "enable_upnp": False, "enable_natpmp": False, "alert_mask": 0,
                               "enable_outgoing_utp": False, "enable_incoming_utp": False})
        fs = lt.file_storage()
        lt.add_files(fs, self.path)
        ct = lt.create_torrent(fs, 256 * 1024)
        lt.set_piece_hashes(ct, os.path.dirname(self.path))
        self.ti = lt.torrent_info(lt.bdecode(lt.bencode(ct.generate())))
        self.h = self.ses.add_torrent({"ti": self.ti, "save_path": os.path.dirname(self.path),
                                       "flags": lt.torrent_flags.seed_mode})
        if kbps:
            self.h.set_upload_limit(int(kbps * 1024))
        t0 = time.time()
        while self.ses.listen_port() == 0 and time.time() - t0 < 5:
            time.sleep(0.05)
        self.port = self.ses.listen_port()
        self.hash = str(self.ti.info_hashes().v1) if hasattr(self.ti, "info_hashes") else str(self.ti.info_hash())
        self.magnet = f"magnet:?xt=urn:btih:{self.hash}&dn={os.path.basename(self.path)}&x.pe=127.0.0.1:{self.port}"
        self.size = os.path.getsize(self.path)

    def stop(self):
        """The seed is gone: nobody connected, nobody can connect."""
        self.h.pause()  # a paused torrent drops its peers and refuses new ones

    def go(self):
        self.h.resume()

    def uploaded(self):
        return self.h.status().total_upload

    def close(self):
        self.ses.remove_torrent(self.h)
        time.sleep(0.3)
        del self.ses


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "make":
        print(make(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 90, *(sys.argv[4:5])))
    elif len(sys.argv) >= 3 and sys.argv[1] == "seed":
        opt = sys.argv[3:]
        num = lambda flag, d: int(opt[opt.index(flag) + 1]) if flag in opt else d  # noqa: E731
        s = Seeder(sys.argv[2], kbps=num("--kbps", 0), port=num("--port", 0))
        print("MAGNET", s.magnet, flush=True)
        for line in sys.stdin:
            word = line.strip()
            if word == "stop":
                s.stop()
            elif word == "go":
                s.go()
            elif word == "quit":
                break
            print("OK", word, flush=True)
        s.close()
    else:
        sys.exit(__doc__)
