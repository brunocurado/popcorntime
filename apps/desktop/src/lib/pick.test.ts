import { describe, expect, it } from "vitest";
import {
	type Candidate,
	parseSize,
	pickBest,
	rankCandidates,
	rankLive,
	scoreCandidate,
} from "@/lib/pick";

const c = (over: Partial<Candidate>): Candidate => ({
	hash: Math.random().toString(16).slice(2).padEnd(40, "0"),
	title: "Movie 2020 1080p WEB x264",
	quality: "1080p",
	seeds: 50,
	size: "2.1 GB",
	source: "Torrentio · 1337x",
	...over,
});

describe("parseSize", () => {
	it("reads the units the sources print", () => {
		expect(parseSize("1.85 GB")).toBeCloseTo(1.85 * 1024 ** 3);
		expect(parseSize("700 MB")).toBe(700 * 1024 ** 2);
		expect(parseSize("5,6 GiB")).toBeCloseTo(5.6 * 1024 ** 3);
		expect(parseSize("?")).toBeNull();
	});
});

describe("pickBest", () => {
	it("never auto-picks cams, remuxes, 3D, >8 GB files or dead torrents", () => {
		expect(scoreCandidate(c({ title: "Movie 2020 HDCAM x264" }))).toBeNull();
		expect(scoreCandidate(c({ title: "Movie 2020 1080p BluRay REMUX AVC" }))).toBeNull();
		expect(scoreCandidate(c({ quality: "3D", title: "Movie 3D" }))).toBeNull();
		expect(scoreCandidate(c({ size: "35.09 GB" }))).toBeNull();
		expect(scoreCandidate(c({ seeds: 0 }))).toBeNull();
	});

	it("prefers a healthy 1080p over a huge-seeded 4K and a Dolby-Vision-only file", () => {
		const best = pickBest([
			c({ hash: "a", quality: "4k", title: "Movie 2160p WEB HEVC", size: "7.9 GB", seeds: 400 }),
			c({ hash: "b", title: "Movie 1080p WEB DV HEVC", seeds: 300 }),
			c({ hash: "c", title: "Movie 1080p WEB x264", seeds: 120 }),
			c({ hash: "d", quality: "720p", title: "Movie 720p WEB x264", seeds: 150 }),
		]);
		expect(best?.hash).toBe("c");
	});

	it("gives YTS mp4s the edge at similar health", () => {
		const best = pickBest([
			c({ hash: "x", source: "Torrentio · RARBG", seeds: 90 }),
			c({ hash: "y", source: "YTS", seeds: 80, title: "Movie 1080p bluray x264" }),
		]);
		expect(best?.hash).toBe("y");
	});

	it("for episodes keeps only files that are that episode", () => {
		const ep = { season: 1, episode: 2 };
		const ranked = rankCandidates(
			[
				c({ hash: "pack-nohint", title: "Show S01 1080p", seeds: 500 }),
				c({
					hash: "pack-hint",
					title: "Show S01 1080p",
					fileName: "Show.S01E02.1080p.mkv",
					fileIdx: 1,
					seeds: 200,
				}),
				c({ hash: "single", title: "Show S01E02 1080p WEB x264", seeds: 100 }),
				c({ hash: "other", title: "Show S01E20 1080p WEB x264", seeds: 900 }),
			],
			ep
		);
		expect(ranked.map(r => r.hash)).not.toContain("pack-nohint");
		expect(ranked.map(r => r.hash)).not.toContain("other");
		expect(ranked[0]?.hash).toBe("pack-hint");
	});

	it("for an episode prefers a ~600 MB file over a 3.7 GB one with more seeds", () => {
		const best = pickBest(
			[
				c({
					hash: "big",
					title: "MobLand S02E01 1080p WEB H264-POKE",
					size: "3.67 GB",
					seeds: 300,
				}),
				c({
					hash: "small",
					title: "MobLand S02E01 1080p WEB x265-ELiTE",
					size: "612 MB",
					seeds: 80,
				}),
				c({ hash: "tiny-dead", title: "MobLand S02E01 720p x264", size: "450 MB", seeds: 1 }),
			],
			{ season: 2, episode: 1 }
		);
		expect(best?.hash).toBe("small");
	});

	it("returns null when nothing qualifies", () => {
		expect(pickBest([c({ seeds: 0 })])).toBeNull();
	});

	it("trusts the trackers over stale published seeds and drops dead torrents", async () => {
		const list = [
			c({ hash: "stale", title: "Westworld S01E02 1080p x265", size: "900 MB", seeds: 368 }),
			c({ hash: "alive", title: "Westworld S01E02 1080p x265", size: "900 MB", seeds: 40 }),
			c({ hash: "dead", title: "Westworld S01E02 720p x264", size: "700 MB", seeds: 90 }),
		];
		const check = async (hashes: string[]) => {
			expect(hashes.sort()).toEqual(["alive", "dead", "stale"]);
			return [
				{ hash: "stale", seeds: 4, leechers: 1, trackers: 3 },
				{ hash: "alive", seeds: 210, leechers: 120, trackers: 5 },
				{ hash: "dead", seeds: 0, leechers: 6, trackers: 4 },
			];
		};
		const ranked = await rankLive(list, check, { season: 1, episode: 2 });
		expect(ranked.map(x => x.hash)).toEqual(["alive", "stale"]);
		expect(ranked[0]).toMatchObject({ seeds: 210, leechers: 120, live: true });
	});

	it("keeps the published order when the trackers don't answer in time", async () => {
		const list = [
			c({ hash: "a", title: "X 1080p", size: "1 GB", seeds: 50 }),
			c({ hash: "b", title: "X 1080p", size: "1 GB", seeds: 10 }),
		];
		const slow = () => new Promise<never>(() => {});
		const ranked = await rankLive(list, slow, undefined, 20);
		expect(ranked.map(x => x.hash)).toEqual(["a", "b"]);
		expect(ranked[0]?.live).toBeUndefined();
	});
});
