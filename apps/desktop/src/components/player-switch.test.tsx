import { clearMocks, mockIPC, mockWindows } from "@tauri-apps/api/mocks";
import { act, render, screen } from "@testing-library/react";
import { afterEach, beforeEach, describe, expect, it, vi } from "vitest";
import { neededRate, Player, type PlayRequest, STUCK_CONNECTING_MS } from "@/components/player";
import { resetLibrary } from "@/lib/library";
import { resetMpvAvailable } from "@/tauri/mpv";

const A = "magnet:?xt=urn:btih:aaaa";
const B = "magnet:?xt=urn:btih:bbbb";
const REQ: PlayRequest = {
	key: "ep:tt0475784:1:2",
	kind: "episode",
	magnet: A,
	title: "Westworld · S01E02",
	imdbCode: "tt0475784",
	sourceLabel: "1080p · 376 seeds agora · 1.6 GB · Torrentio",
	fallbacks: [{ magnet: B, label: "720p · 91 seeds agora · 413 MB · KickassTorrents" }],
};

let plays: string[] = [];
/** bytes per second each magnet delivers */
let rate: Record<string, number> = {};
let current = A;
let bytes = 0;
let neverStarts = false;
let subtitleLists = 0;

function mockEngine() {
	mockIPC((cmd, args) => {
		if (cmd === "stream_play") {
			const m = (args as { magnet: string }).magnet;
			plays.push(m);
			if (neverStarts && m === A) return new Promise(() => {});
			current = m;
			bytes = 0;
			return {
				torrent_id: plays.length,
				file_index: 0,
				file_name: "Westworld.S01E02.mp4",
				// 1.6 GB over 45 min needs ~0.6 MB/s
				file_size: 1.6e9,
				url: `http://127.0.0.1:1/${plays.length}.mp4`,
				play_url: `http://127.0.0.1:1/${plays.length}.mp4`,
				in_app: true,
				remuxed: false,
				time_offset: 0,
				duration: 0,
				engine: m === A ? "libtorrent" : "librqbit",
			};
		}
		if (cmd === "stream_status") {
			bytes += rate[current] ?? 0;
			return {
				state: "live",
				progress_bytes: bytes,
				total_bytes: 1.6e9,
				download_mbps: 0,
				peers: 3,
			};
		}
		if (cmd === "subtitles_list") {
			subtitleLists++;
			return [{ id: "1", lang: "por", label: "Português (PT)", url: "https://subs/1" }];
		}
		if (cmd === "subtitle_vtt") return "WEBVTT\n\n1\n00:00:01.000 --> 00:00:02.000\nOlá\n";
		return null;
	});
}

const seconds = async (n: number) => {
	for (let i = 0; i < n; i++) {
		await act(async () => {
			vi.advanceTimersByTime(1000);
		});
	}
};

beforeEach(() => {
	plays = [];
	rate = {};
	current = A;
	bytes = 0;
	neverStarts = false;
	subtitleLists = 0;
	resetLibrary();
	resetMpvAvailable();
	mockWindows("main");
	vi.useFakeTimers();
});

afterEach(() => {
	vi.useRealTimers();
	clearMocks();
});

describe("Player source switching", () => {
	it("knows what a film needs", () => {
		expect(neededRate(1.6e9, 2700, "episode")).toBeCloseTo(592_593, -2);
		// unknown length: a 45-min episode is assumed
		expect(neededRate(1.6e9, 0, "episode")).toBeCloseTo(592_593, -2);
	});

	it("moves to the next source when the download can't keep up", async () => {
		mockEngine();
		rate = { [A]: 50_000, [B]: 3_000_000 }; // 0.05 MB/s vs 3 MB/s
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await seconds(2);
		expect(plays).toEqual([A]);
		expect(screen.getByTestId("source-label")).toHaveTextContent("376 seeds agora");
		expect(screen.getByTestId("engine")).toHaveTextContent("libtorrent");

		await seconds(30);
		expect(plays).toEqual([A, B]);
		expect(screen.getByTestId("switch-note")).toHaveTextContent(
			/Fonte lenta \(0,0 MB\/s; este ficheiro precisa de ~0,6 MB\/s\) — a passar para: 720p · 91 seeds/
		);
		expect(screen.getByTestId("source-label")).toHaveTextContent("KickassTorrents");
		// the subtitle survives the switch (it used to vanish)
		expect((screen.getByLabelText("Subtitles") as HTMLSelectElement).value).toBe("1");
		expect(screen.getByText("+0.5s")).toBeInTheDocument();
		expect(subtitleLists).toBe(1);
		// the fallback engine is flagged
		expect(screen.getByTestId("engine")).toHaveTextContent("⚠ motor de reserva");
		// the fast one stays
		await seconds(40);
		expect(plays).toEqual([A, B]);
		expect(screen.queryByRole("button", { name: "⇄ Outra fonte" })).toBeNull();
		r.unmount();
	});

	it("keeps a source that is fast enough", async () => {
		mockEngine();
		rate = { [A]: 2_000_000 };
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await seconds(60);
		expect(plays).toEqual([A]);
		expect(screen.getByRole("button", { name: "⇄ Outra fonte" })).toBeInTheDocument();
		r.unmount();
	});

	it("gives up on a source that never finds peers", async () => {
		mockEngine();
		neverStarts = true;
		rate = { [B]: 3_000_000 };
		const r = render(<Player request={REQ} onClose={() => {}} />);
		await seconds(STUCK_CONNECTING_MS / 1000 + 2);
		expect(plays).toEqual([A, B]);
		expect(screen.getByTestId("switch-note")).toHaveTextContent("Sem peers a responder");
		r.unmount();
	});
});
