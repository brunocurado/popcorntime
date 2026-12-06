import type { Candidate } from "@/lib/pick";
import { type FileHint, ytsMagnetUrl } from "@/tauri/yts";

/** One playable torrent: the chosen one or a reserve for a slow start. */
export interface PlaySource {
	magnet: string;
	hint?: FileHint;
	/** what the player shows, e.g. "1080p · 376 seeds agora · 1.6 GB · Torrentio" */
	label: string;
}

/** Spare sources the player can switch to when the first one is slow. */
export const RESERVES = 2;

export function sourceLabel(c: Candidate): string {
	const seeds = `${c.seeds} seeds${c.live ? " agora" : ""}`;
	return [c.quality || "?", seeds, c.size || "?", c.source].join(" · ");
}

/** Magnets for the best candidate and its reserves (best first). */
export async function playSources(
	ranked: Candidate[],
	episode?: { season: number; episode: number }
): Promise<PlaySource[]> {
	const top = ranked.slice(0, 1 + RESERVES);
	const out: PlaySource[] = [];
	for (const c of top) {
		try {
			out.push({
				magnet: await ytsMagnetUrl(c.hash, c.title),
				hint: {
					file_idx: c.fileIdx ?? null,
					file_name: c.fileName ?? null,
					...(episode ? { season: episode.season, episode: episode.episode } : {}),
				},
				label: sourceLabel(c),
			});
		} catch {
			// a source without a magnet is just skipped
		}
	}
	return out;
}
