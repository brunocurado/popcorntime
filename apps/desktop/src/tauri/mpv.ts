import { invoke } from "@tauri-apps/api/core";

/** Native player (libmpv, macOS) — see crates/popcorntime-tauri/src/mpv.rs */
export interface MpvStatus {
	time_pos: number | null;
	duration: number | null;
	paused: boolean;
	eof: boolean;
	buffering: boolean;
	cache_seconds: number | null;
	volume: number | null;
	muted: boolean;
	no_video: boolean;
}

let available: Promise<boolean> | null = null;

/** Is libmpv installed? Asked once per run; any failure means "no". */
export function mpvAvailable(): Promise<boolean> {
	if (!available) {
		available = (async () => {
			try {
				return (await invoke("mpv_available")) === true;
			} catch {
				return false;
			}
		})();
	}
	return available;
}

/** tests only */
export function resetMpvAvailable() {
	available = null;
}

export async function mpvOpen(url: string, start: number): Promise<void> {
	await invoke("mpv_open", { url, start: start > 0 ? start : null });
}

export async function mpvClose(): Promise<void> {
	await invoke("mpv_close");
}

export async function mpvSet(name: string, value: string): Promise<void> {
	await invoke("mpv_set", { name, value });
}

export async function mpvSeek(seconds: number): Promise<void> {
	await invoke("mpv_seek", { seconds });
}

export async function mpvStatus(): Promise<MpvStatus | null> {
	return ((await invoke("mpv_status")) as MpvStatus | null) ?? null;
}
