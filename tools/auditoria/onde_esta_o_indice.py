"""Read-only look at a kept film: piece size, and where an mp4 keeps its index (moov).

  python3 tools/auditoria/onde_esta_o_indice.py [info-hash prefix]

The player cannot show a frame of an mp4 before it has read the moov atom.
When that sits at the end of the file and is bigger than what the helper
fetches first, opening waits for more pieces. Prints the top-level atoms
found from the start, and what the last megabytes look like.
"""
import json, os, pathlib, struct, sys
import libtorrent as lt

KEPT = pathlib.Path.home() / "Library/Caches/app.popcorntime.mac/kept"
want = sys.argv[1] if len(sys.argv) > 1 else ""
for folder in sorted(KEPT.glob(want + "*")):
    meta, note = folder / ".meta.torrent", folder / ".pt.json"
    if not meta.exists() or not note.exists():
        continue
    ti = lt.torrent_info(str(meta))
    n = json.loads(note.read_text())
    fs = ti.files()
    idx = n["idx"]
    size, plen = fs.file_size(idx), ti.piece_length()
    path = folder / fs.file_path(idx)
    print(f"{folder.name[:8]}  {os.path.basename(n['name'])}")
    print(f"   {size / 1048576:.0f} MB, peças de {plen // 1024} KB ({ti.num_pieces()} peças); o ficheiro começa no byte {fs.file_offset(idx)} do torrent")
    if not path.exists():
        print("   (ficheiro ainda não criado)")
        continue
    with open(path, "rb") as f:
        pos, atoms = 0, []
        while pos + 16 <= size and len(atoms) < 8:
            f.seek(pos)
            head = f.read(16)
            length, kind = struct.unpack(">I4s", head[:8])
            if length == 1:
                length = struct.unpack(">Q", head[8:16])[0]
            if not kind.isalnum() or length < 8:
                atoms.append((pos, "?", 0))
                break
            atoms.append((pos, kind.decode("latin1"), length))
            pos += length
        for at, kind, length in atoms:
            print(f"   átomo {kind:4s} no byte {at:>13,} com {length:>13,} bytes" + (f"  → acaba a {(size - at - length) / 1048576:.2f} MB do fim" if kind == "mdat" else ""))
        kinds = [k for _, k, _ in atoms]
        if "moov" in kinds:
            at = next(a for a, k, _ in atoms if k == "moov")
            ln = next(l for _, k, l in atoms if k == "moov")
            where = "no início" if at < size / 2 else "no fim"
            print(f"   índice (moov): {ln / 1048576:.2f} MB, {where} (a {(size - at) / 1048576:.2f} MB do fim)")
        elif "mdat" in kinds:
            at, ln = next((a, l) for a, k, l in atoms if k == "mdat")
            print(f"   índice (moov): depois do mdat, ou seja nos últimos {(size - at - ln) / 1048576:.2f} MB do ficheiro (parte ainda não lida daqui)")
