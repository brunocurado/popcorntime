// UI probe for the Popcorn Time build: serves apps/desktop/dist, stubs the Tauri
// bridge with REAL catalogue data (YTS + Cinemeta fetched now) and takes
// screenshots through headless Chrome over CDP. Stream/peers values are stubs.
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { spawn } from "node:child_process";

const DIST = "/Users/mac/projects/popcorntime/apps/desktop/dist";
const OUT = path.dirname(new URL(import.meta.url).pathname);
const PORT = 14520;
const CDP = 9347;
const sleep = ms => new Promise(r => setTimeout(r, ms));

const j = async u => (await fetch(u, { headers: { "user-agent": "Mozilla/5.0" } })).json();
const list = await j("https://movies-api.accel.li/api/v2/list_movies.json?limit=20&sort_by=download_count&order_by=desc&minimum_rating=0");
const first = list.data.movies[0];
const details = await j(`https://movies-api.accel.li/api/v2/movie_details.json?movie_id=${first.id}&with_cast=true`);
const cat = await j("https://v3-cinemeta.strem.io/catalog/series/top.json");
const series = cat.metas.slice(0, 50).map(m => ({
	id: m.id, name: m.name, poster: m.poster ?? "", year: m.releaseInfo ?? "", rating: m.imdbRating ?? "",
}));
const sm = (await j(`https://v3-cinemeta.strem.io/meta/series/${series[0].id}.json`)).meta;
const seriesDetail = {
	...series[0], background: sm.background ?? "", description: sm.description ?? "", runtime: sm.runtime ?? "",
	genres: sm.genres ?? [], trailer: sm.trailers?.[0]?.source ?? "",
	episodes: (sm.videos ?? []).map(v => ({
		season: v.season, episode: v.episode ?? v.number, title: v.name ?? v.title ?? "",
		overview: v.overview ?? v.description ?? "", thumbnail: v.thumbnail ?? "", released: v.released ?? "",
	})).sort((a, b) => a.season - b.season || a.episode - b.episode),
};
console.log("data:", list.data.movies.length, "movies; first =", first.title, "| series:", series.length, "| eps:", seriesDetail.episodes.length);

const VTT = "WEBVTT\n\n00:00:00.500 --> 00:00:09.000\nIsto é uma legenda de teste\npara medir o tamanho no ecrã.\n";
const mock = `
(() => {
  const D = ${JSON.stringify({ list, details, series, seriesDetail })};
  const VTT = ${JSON.stringify(VTT)};
  const THEME = new URLSearchParams(location.search).get("theme") || "dark";
  let cb = 0;
  const handlers = {
    settings: () => ({ enableAnalytics: false, onboardingComplete: true }),
    validate: () => null,
    yts_list_movies: () => D.list,
    yts_movie_details: () => D.details,
    yts_magnet_url: a => "magnet:?xt=urn:btih:" + a.hash + "&dn=x",
    extra_sources: () => [],
    episode_sources: () => [],
    torrent_health: () => [],
    series_catalog: a => (a.skip > 0 ? [] : D.series),
    series_meta: () => D.seriesDetail,
    mpv_available: () => false,
    stream_play: () => new Promise(r => setTimeout(() => r({
      torrent_id: 1, file_index: 0, file_name: "stub.mp4", file_size: 2.1e9, url: "/tiny.mp4",
      play_url: "/tiny.mp4", in_app: true, remuxed: false, time_offset: 0, duration: 0, remux_error: null, engine: "libtorrent" }), 400)),
    stream_status: () => ({ state: "downloading", progress_bytes: 3.1e8, total_bytes: 2.1e9, download_mbps: 6.6, peers: 48 }),
    stream_stop: () => null,
    subtitles_list: () => [
      { id: "s1", lang: "por", label: "Português (Portugal)", url: "https://x/1" },
      { id: "s2", lang: "pob", label: "Português (Brasil)", url: "https://x/2" },
      { id: "s3", lang: "eng", label: "English", url: "https://x/3" } ],
    subtitle_vtt: () => VTT,
    subtitle_translate_cancel: () => null,
    opensubtitles_status: () => ({ configured: false }),
    show_main_window: () => null,
  };
  window.__calls = [];
  window.__TAURI_INTERNALS__ = {
    metadata: { currentWindow: { label: "main" }, currentWebview: { windowLabel: "main", label: "main" } },
    plugins: {},
    transformCallback(fn) { const id = ++cb; window["_" + id] = fn; return id; },
    unregisterCallback() {},
    convertFileSrc: p => p,
    invoke: async (cmd, args) => {
      window.__calls.push(cmd);
      if (handlers[cmd]) return handlers[cmd](args || {});
      if (cmd.startsWith("plugin:event|")) return 1;
      if (cmd.startsWith("plugin:fs|") || cmd.startsWith("plugin:path|")) throw new Error("stub: no fs");
      return null;
    },
  };
  window.__TAURI_EVENT_PLUGIN_INTERNALS__ = { unregisterListener() {} };
  const mark = () => { document.documentElement.setAttribute("data-platform", "macos"); document.documentElement.setAttribute("data-theme", THEME); };
  document.addEventListener("DOMContentLoaded", mark); if (document.documentElement) mark();
})();`;

// tiny real video so the <video> path renders the control bar
const tiny = path.join(OUT, "tiny.mp4");
if (!fs.existsSync(tiny)) {
	await new Promise(r => spawn("/opt/homebrew/bin/ffmpeg", ["-v", "error", "-f", "lavfi", "-i", "testsrc2=s=1280x536:r=24:d=12",
		"-f", "lavfi", "-i", "sine=f=220:d=12", "-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", "-y", tiny]).on("exit", r));
}

const types = { ".html": "text/html", ".js": "text/javascript", ".css": "text/css", ".svg": "image/svg+xml", ".png": "image/png", ".woff2": "font/woff2", ".mp4": "video/mp4", ".m4a": "audio/mp4" };
const server = http.createServer((req, res) => {
	const u = new URL(req.url, "http://x");
	const p = u.pathname === "/tiny.mp4" ? tiny : path.join(DIST, u.pathname === "/" ? "index.html" : u.pathname);
	if (!fs.existsSync(p)) { res.writeHead(404); return res.end(); }
	const st = fs.statSync(p);
	const range = /bytes=(\d+)-(\d*)/.exec(req.headers.range || "");
	const h = { "content-type": types[path.extname(p)] || "application/octet-stream", "accept-ranges": "bytes" };
	if (range) {
		const s = +range[1], e = range[2] ? +range[2] : st.size - 1;
		res.writeHead(206, { ...h, "content-range": `bytes ${s}-${e}/${st.size}`, "content-length": e - s + 1 });
		return fs.createReadStream(p, { start: s, end: e }).pipe(res);
	}
	res.writeHead(200, { ...h, "content-length": st.size });
	fs.createReadStream(p).pipe(res);
}).listen(PORT, "127.0.0.1");

const profile = path.join(OUT, "chrome-profile");
const chrome = spawn("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", [
	"--headless=new", `--remote-debugging-port=${CDP}`, `--user-data-dir=${profile}`, "--no-first-run",
	"--no-default-browser-check", "--hide-scrollbars", "--autoplay-policy=no-user-gesture-required", "about:blank",
], { stdio: "ignore" });

let ws, id = 0;
const pending = new Map(), errors = [];
try {
	let target;
	for (let i = 0; i < 40 && !target; i++) {
		await sleep(250);
		try { target = (await j(`http://127.0.0.1:${CDP}/json/list`)).find(t => t.type === "page"); } catch {}
	}
	ws = new WebSocket(target.webSocketDebuggerUrl);
	await new Promise(r => (ws.onopen = r));
	ws.onmessage = ev => {
		const m = JSON.parse(ev.data);
		if (m.id && pending.has(m.id)) { pending.get(m.id)(m.result ?? m.error); pending.delete(m.id); }
		if (m.method === "Runtime.exceptionThrown") errors.push(m.params.exceptionDetails.exception?.description?.split("\n")[0] ?? m.params.exceptionDetails.text);
		if (m.method === "Runtime.consoleAPICalled" && m.params.type === "error") errors.push("console.error: " + m.params.args.map(a => a.value ?? a.description ?? "").join(" ").slice(0, 200));
	};
	const send = (method, params = {}) => new Promise(r => { pending.set(++id, r); ws.send(JSON.stringify({ id, method, params })); });
	const ev = async expr => (await send("Runtime.evaluate", { expression: expr, returnByValue: true, awaitPromise: true })).result?.value;
	const shot = async name => {
		const r = await send("Page.captureScreenshot", { format: "png" });
		fs.writeFileSync(path.join(OUT, name + ".png"), Buffer.from(r.data, "base64"));
		console.log("shot", name, "innerW", await ev("innerWidth"), "x", await ev("innerHeight"));
	};
	await send("Page.enable"); await send("Runtime.enable");
	await send("Page.addScriptToEvaluateOnNewDocument", { source: mock });

	const open = async (w, h, theme) => {
		await send("Emulation.setDeviceMetricsOverride", { width: w, height: h, deviceScaleFactor: 2, mobile: false });
		await send("Page.navigate", { url: `http://127.0.0.1:${PORT}/index.html?theme=${theme}&t=${Date.now()}` });
		for (let i = 0; i < 60; i++) { await sleep(250); if (await ev("location.hash.includes('movies') && document.querySelectorAll('img[loading=lazy]').length > 5")) break; }
		await ev("document.querySelectorAll('img').forEach(i => (i.loading = 'eager'))");
		await sleep(3500);
	};

	// 1) default window size (window.rs: 800x720), dark
	await open(800, 720, "dark");
	console.log("route:", await ev("location.hash"), "| posters:", await ev("document.querySelectorAll('.grid > button').length"));
	console.log("grid cols @800:", await ev("getComputedStyle(document.querySelector('.grid')).gridTemplateColumns.split(' ').length"),
		"| card css width:", await ev("Math.round(document.querySelector('.grid > button').getBoundingClientRect().width)"),
		"| poster natural px:", await ev("(() => { const i = document.querySelector('.grid > button img'); return i.naturalWidth + 'x' + i.naturalHeight; })()"));
	console.log("header→grid offset px (first poster top):", await ev("Math.round(document.querySelector('.grid > button').getBoundingClientRect().top)"));
	await shot("01-movies-800-dark");

	// movie dialog
	await ev("document.querySelector('.grid > button').click()");
	await sleep(3500);
	await ev("document.querySelectorAll('img').forEach(i => (i.loading = 'eager'))");
	await sleep(1500);
	console.log("dialog size:", await ev("(() => { const d = document.querySelector('[role=dialog]'); const r = d.getBoundingClientRect(); return Math.round(r.width) + 'x' + Math.round(r.height) + ' scrollH ' + d.scrollHeight; })()"),
		"| buttons inside:", await ev("document.querySelectorAll('[role=dialog] button').length"));
	await shot("02-movie-dialog-800-dark");
	await ev("document.querySelector('[role=dialog]').scrollTo(0, 99999)"); await sleep(400);
	await shot("03-movie-dialog-bottom-800-dark");
	await ev("document.querySelector('[role=dialog]').scrollTo(0, 0)");

	// player (stub stream, real control bar)
	await ev("[...document.querySelectorAll('[role=dialog] button')].find(b => b.textContent.includes('▶ Play')).click()");
	await sleep(4500);
	console.log("player top bar height px:", await ev("(() => { const p = document.querySelector('[data-pt-player]'); return p ? Math.round(p.firstElementChild.getBoundingClientRect().height) : 'no player'; })()"),
		"| items in top bar:", await ev("document.querySelector('[data-pt-player]')?.firstElementChild.children.length"));
	await shot("04-player-800-dark");
	await send("Emulation.setDeviceMetricsOverride", { width: 1440, height: 900, deviceScaleFactor: 2, mobile: false });
	await sleep(1200);
	console.log("player top bar height @1440:", await ev("Math.round(document.querySelector('[data-pt-player]').firstElementChild.getBoundingClientRect().height)"));
	await shot("05-player-1440-dark");

	// 2) wide window
	await open(1440, 900, "dark");
	console.log("grid cols @1440:", await ev("getComputedStyle(document.querySelector('.grid')).gridTemplateColumns.split(' ').length"),
		"| card css width:", await ev("Math.round(document.querySelector('.grid > button').getBoundingClientRect().width)"));
	await shot("06-movies-1440-dark");

	// series
	await ev("document.querySelector('a[href=\"#/series\"]').click()");
	await sleep(1500); await ev("document.querySelectorAll('img').forEach(i => (i.loading = 'eager'))"); await sleep(3500);
	await shot("07-series-1440-dark");
	await ev("document.querySelector('.grid > button').click()");
	await sleep(2500); await ev("document.querySelectorAll('img').forEach(i => (i.loading = 'eager'))"); await sleep(2500);
	await shot("08-series-dialog-1440-dark");
	// back to movies: is the list state kept?
	await ev("document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true }))"); await sleep(500);
	const before = await ev("window.__calls.filter(c => c === 'yts_list_movies').length");
	await ev("document.querySelector('a[href=\"#/movies\"]').click()"); await sleep(1500);
	console.log("yts_list_movies calls before/after returning to Filmes:", before, "→", await ev("window.__calls.filter(c => c === 'yts_list_movies').length"));

	// 3) light theme (what a Mac in light mode gets)
	await open(800, 720, "light");
	await shot("09-movies-800-light");
	console.log("JS errors:", errors.length ? [...new Set(errors)].slice(0, 8) : "none");
} finally {
	try { ws?.close(); } catch {}
	chrome.kill("SIGKILL");
	server.close();
	await sleep(500);
	fs.rmSync(profile, { recursive: true, force: true });
}
