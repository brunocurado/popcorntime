import { type MpvStatus, mpvSeek, mpvSet, mpvStatus } from "@/tauri/mpv";

/**
 * Looks like an HTMLVideoElement to the player (currentTime, duration,
 * play/pause, volume, events, text tracks) but drives the native mpv video
 * drawn under the page. That keeps resume, progress, next episode, the
 * control bar and subtitle sync working unchanged.
 */

export interface MpvCue {
	startTime: number;
	endTime: number;
	text: string;
}

class MpvTextTrack {
	mode: "disabled" | "hidden" | "showing" = "disabled";
	readonly cueList: MpvCue[] = [];
	constructor(
		readonly kind: string,
		readonly label: string
	) {}
	get cues() {
		return this.cueList;
	}
	addCue(c: MpvCue) {
		this.cueList.push(c);
	}
	removeCue(c: MpvCue) {
		const i = this.cueList.indexOf(c);
		if (i >= 0) this.cueList.splice(i, 1);
	}
}

const range = (end: number) => ({
	length: end > 0 ? 1 : 0,
	start: () => 0,
	end: () => end,
});

export const POLL_MS = 250;

export class MpvVideo extends EventTarget {
	private s: MpvStatus | null = null;
	private wantPaused = true;
	private wantTime: number | null = null;
	private sentMeta = false;
	private sentEnded = false;
	private lastPaused = true;
	private lastVolume = 1;
	private lastMuted = false;
	private timer: ReturnType<typeof setInterval> | null = null;
	private tracks: MpvTextTrack[] = [];
	/** the subtitle line to show now (null: none) */
	activeCue: string | null = null;
	/** mpv opened the file but has no picture to show */
	failed = false;

	constructor(pollMs = POLL_MS) {
		super();
		this.timer = setInterval(() => void this.poll(), pollMs);
	}

	destroy() {
		if (this.timer) clearInterval(this.timer);
		this.timer = null;
	}

	private fire(type: string) {
		this.dispatchEvent(new Event(type));
	}

	async poll() {
		let s: MpvStatus | null;
		try {
			s = await mpvStatus();
		} catch {
			return;
		}
		if (!s || !this.timer) return;
		this.s = s;
		if (
			this.wantTime !== null &&
			s.time_pos !== null &&
			Math.abs(s.time_pos - this.wantTime) < 1.5
		) {
			this.wantTime = null;
			this.fire("seeked");
		}
		if (!this.sentMeta && s.duration && s.duration > 0) {
			this.sentMeta = true;
			this.fire("durationchange");
			this.fire("loadedmetadata");
		}
		if (s.no_video && !this.failed) {
			this.failed = true;
			this.fire("error");
		}
		if (s.paused !== this.lastPaused) {
			this.lastPaused = s.paused;
			this.wantPaused = s.paused;
			this.fire(s.paused ? "pause" : "play");
		}
		const vol = (s.volume ?? 100) / 100;
		if (vol !== this.lastVolume || s.muted !== this.lastMuted) {
			this.lastVolume = vol;
			this.lastMuted = s.muted;
			this.fire("volumechange");
		}
		if (s.eof && !this.sentEnded) {
			this.sentEnded = true;
			this.fire("ended");
		} else if (!s.eof) this.sentEnded = false;
		this.fire("timeupdate");
		this.fire("progress");
		this.updateCue();
	}

	private updateCue() {
		const t = this.currentTime;
		let text: string | null = null;
		for (const tr of this.tracks) {
			if (tr.mode !== "showing") continue;
			const lines = tr.cueList.filter(c => c.startTime <= t && t < c.endTime).map(c => c.text);
			if (lines.length) text = lines.join("\n");
		}
		if (text !== this.activeCue) {
			this.activeCue = text;
			this.fire("cuechange");
		}
	}

	get currentTime() {
		return this.wantTime ?? this.s?.time_pos ?? 0;
	}
	set currentTime(t: number) {
		this.wantTime = Math.max(0, t);
		this.fire("seeking");
		void mpvSeek(this.wantTime).catch(() => {});
		this.updateCue();
	}
	get duration() {
		return this.s?.duration ?? Number.NaN;
	}
	get paused() {
		return this.wantPaused;
	}
	get ended() {
		return !!this.s?.eof;
	}
	get seeking() {
		return this.wantTime !== null || !!this.s?.buffering;
	}
	get volume() {
		return this.lastVolume;
	}
	set volume(v: number) {
		this.lastVolume = Math.max(0, Math.min(1, v));
		void mpvSet("volume", String(Math.round(this.lastVolume * 100))).catch(() => {});
		this.fire("volumechange");
	}
	get muted() {
		return this.lastMuted;
	}
	set muted(m: boolean) {
		this.lastMuted = m;
		void mpvSet("mute", m ? "yes" : "no").catch(() => {});
		this.fire("volumechange");
	}
	/** mpv seeks anywhere: the torrent fetches the piece on demand */
	get seekable() {
		return range(Number.isFinite(this.duration) ? this.duration : 0);
	}
	get buffered() {
		return range(this.currentTime + (this.s?.cache_seconds ?? 0));
	}
	play(): Promise<void> {
		this.wantPaused = false;
		this.lastPaused = false;
		this.fire("play");
		return mpvSet("pause", "no").catch(() => {});
	}
	pause() {
		this.wantPaused = true;
		this.lastPaused = true;
		this.fire("pause");
		void mpvSet("pause", "yes").catch(() => {});
	}
	addTextTrack(kind: string, label: string) {
		const t = new MpvTextTrack(kind, label);
		this.tracks.push(t);
		return t;
	}
}
