import { clearMocks, mockIPC, mockWindows } from "@tauri-apps/api/mocks";
import { act, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { NATIVE_CLASS, Player, type PlayRequest } from "@/components/player";
import { getProgress, resetLibrary } from "@/lib/library";
import { resetMpvAvailable } from "@/tauri/mpv";

const REQ: PlayRequest = {
	key: "ep:tt31510819:2:1",
	kind: "episode",
	magnet: "magnet:?xt=urn:btih:abc",
	title: "MobLand · S02E01",
	imdbCode: "tt31510819",
	season: 2,
	episode: 1,
	startAt: 1806,
};
const RAW = "http://127.0.0.1:5000/torrents/0/stream/0/MobLand.S02E01.x265.mkv";

interface Call {
	cmd: string;
	args: Record<string, unknown>;
}
let calls: Call[] = [];
let mpv: { time_pos: number; paused: boolean; no_video: boolean; eof: boolean };
let vttText = "WEBVTT\n\n1\n00:30:06.000 --> 00:30:09.000\nOlá, Harry.\n";
let fit: { offset: number; confidence: number; shift: number | null } | null = null;

function mockNative() {
	mockIPC((cmd, args) => {
		calls.push({ cmd, args: (args ?? {}) as Record<string, unknown> });
		if (cmd === "mpv_available") return true;
		if (cmd === "stream_play") {
			return {
				torrent_id: 0,
				file_index: 0,
				file_name: "MobLand.S02E01.x265.mkv",
				file_size: 5.8e8,
				url: RAW,
				play_url: RAW,
				in_app: true,
				remuxed: false,
				time_offset: 0,
				duration: 0,
			};
		}
		if (cmd === "mpv_status") {
			return {
				time_pos: mpv.time_pos,
				duration: 2934.5,
				paused: mpv.paused,
				eof: mpv.eof,
				buffering: false,
				cache_seconds: 60,
				volume: 100,
				muted: false,
				no_video: mpv.no_video,
			};
		}
		if (cmd === "mpv_set") {
			const a = args as { name: string; value: string };
			if (a.name === "pause") mpv.paused = a.value === "yes";
			return null;
		}
		if (cmd === "subtitles_list") {
			return [
				{ id: "1", lang: "por", label: "Português (PT)", url: "https://subs/1" },
				{ id: "2", lang: "por", label: "Português (PT) 2", url: "https://subs/2" },
			];
		}
		if (cmd === "subtitle_vtt") {
			if ((args as { url: string }).url === "https://subs/2") {
				// the second subtitle takes a while to download
				return new Promise(r =>
					setTimeout(() => r("WEBVTT\n\n1\n00:31:00.000 --> 00:31:02.000\nOutra.\n"), 300)
				);
			}
			return vttText;
		}
		if (cmd === "subtitle_sync") return fit;
		return null;
	});
}

const tick = async (ms: number) => {
	await act(async () => {
		await new Promise(r => setTimeout(r, ms));
	});
};

beforeEach(() => {
	calls = [];
	vttText = "WEBVTT\n\n1\n00:30:06.000 --> 00:30:09.000\nOlá, Harry.\n";
	fit = null;
	mpv = { time_pos: 1806, paused: true, no_video: false, eof: false };
	resetLibrary();
	resetMpvAvailable();
	mockWindows("main");
	// jsdom has no VTTCue; WebKit does
	(globalThis as { VTTCue?: unknown }).VTTCue = class {
		constructor(
			public startTime: number,
			public endTime: number,
			public text: string
		) {}
	};
});

afterEach(() => {
	clearMocks();
	document.documentElement.classList.remove(NATIVE_CLASS);
});

describe("Player with the native mpv video", () => {
	it("streams without conversion, opens mpv at the resume point and draws subtitles over it", async () => {
		mockNative();
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await tick(50);
		await tick(400);

		expect(calls.find(c => c.cmd === "stream_play")?.args).toMatchObject({
			direct: true,
			startAt: 1806,
		});
		expect(calls.find(c => c.cmd === "mpv_open")?.args).toEqual({ url: RAW, start: 1806 });
		expect(document.documentElement.classList.contains(NATIVE_CLASS)).toBe(true);
		expect(document.querySelector("video")).toBeNull();
		expect(screen.getByText("leitor nativo (mpv)")).toBeInTheDocument();

		// subtitle ready → the gate opens and mpv is un-paused
		await tick(300);
		expect(
			calls.some(c => c.cmd === "mpv_set" && c.args.name === "pause" && c.args.value === "no")
		).toBe(true);
		// the real length and position come from mpv
		expect(screen.getByTestId("clock")).toHaveTextContent("30:06 / 48:54");
		// the line at 30:06 is drawn by the page
		expect(await screen.findByTestId("native-cue")).toHaveTextContent("Olá, Harry.");
		// the picture sits between the bars
		expect(calls.some(c => c.cmd === "mpv_set" && c.args.name === "video-margin-ratio-top")).toBe(
			true
		);

		r.unmount();
		await tick(20);
		expect(calls.some(c => c.cmd === "mpv_close")).toBe(true);
		expect(document.documentElement.classList.contains(NATIVE_CLASS)).toBe(false);
		// progress was kept at the film position
		expect(getProgress(REQ.key)?.position).toBeCloseTo(1806, 0);
	});

	it("falls back to the conversion when mpv finds no picture", async () => {
		mockNative();
		mpv.no_video = true;
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await tick(50);
		await tick(600);
		const plays = calls.filter(c => c.cmd === "stream_play");
		expect(plays.map(p => p.args.direct)).toEqual([true, false]);
		expect(calls.some(c => c.cmd === "mpv_close")).toBe(true);
		r.unmount();
	});

	it("moves a subtitle timed for another release onto the file's speech", async () => {
		mockNative();
		// the line is said at 30:06 but this subtitle has it at 30:09
		vttText = "WEBVTT\n\n1\n00:30:09.000 --> 00:30:12.000\nOlá, Harry.\n";
		fit = { offset: -3, confidence: 4.2, shift: -3 };
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await tick(50);
		await tick(700);
		const sync = calls.find(c => c.cmd === "subtitle_sync");
		expect(sync?.args).toEqual({ url: RAW, cues: [{ start: 1809, end: 1812 }], starts: [1806] });
		expect(await screen.findByTestId("native-cue")).toHaveTextContent("Olá, Harry.");
		expect(screen.getByTestId("sync-note")).toHaveTextContent("legendas sincronizadas -3.0s");
		r.unmount();
	});

	it("leaves the subtitle alone when the fit isn't clear", async () => {
		mockNative();
		vttText = "WEBVTT\n\n1\n00:30:09.000 --> 00:30:12.000\nOlá, Harry.\n";
		fit = { offset: -3, confidence: 2.1, shift: null };
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await tick(50);
		await tick(700);
		expect(calls.some(c => c.cmd === "subtitle_sync")).toBe(true);
		// still at 30:06: the line (30:09) isn't up yet — nothing was moved,
		// it waits for more speech instead
		expect(screen.queryByTestId("native-cue")).toBeNull();
		expect(screen.getByTestId("sync-note")).toHaveTextContent("a sincronizar legendas…");
		r.unmount();
	});

	it("analyses the subtitle you switched to, not the one still on screen", async () => {
		mockNative();
		fit = { offset: -0.1, confidence: 4.5, shift: null };
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await tick(50);
		await tick(700);
		expect(screen.getByTestId("sync-note")).toHaveTextContent("legendas já estavam certas");
		const select = screen.getByLabelText("Subtitles") as HTMLSelectElement;
		await act(async () => {
			select.value = "2";
			select.dispatchEvent(new Event("change", { bubbles: true }));
		});
		await tick(100);
		// the new text isn't here yet: nothing analysed with the old one
		expect(calls.filter(c => c.cmd === "subtitle_sync")).toHaveLength(1);
		await tick(500);
		const syncs = calls.filter(c => c.cmd === "subtitle_sync");
		expect(syncs).toHaveLength(2);
		expect(syncs[1]?.args.cues).toEqual([{ start: 1860, end: 1862 }]);
		r.unmount();
	});

	it("adds the next 5 minutes when the first window isn't conclusive", async () => {
		mockNative();
		fit = { offset: -9.8, confidence: 2.4, shift: null };
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await tick(50);
		await tick(700);
		expect(screen.getByTestId("sync-note")).toHaveTextContent("a sincronizar legendas…");
		// playback reaches the end of the first window
		mpv.time_pos = 1806 + 300;
		fit = { offset: -2.8, confidence: 3.7, shift: -2.8 };
		await tick(5600);
		const syncs = calls.filter(c => c.cmd === "subtitle_sync");
		expect(syncs.map(c => c.args.starts)).toEqual([[1806], [1806, 2106]]);
		expect(screen.getByTestId("sync-note")).toHaveTextContent("legendas sincronizadas -2.8s");
		r.unmount();
	}, 10000);
});
