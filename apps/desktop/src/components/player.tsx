import { Button } from "@popcorntime/ui/components/button";
import { getCurrentWindow } from "@tauri-apps/api/window";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Controls } from "@/components/player-controls";
import { formatClock, type ProgressKind, saveProgress } from "@/lib/library";
import { MpvVideo } from "@/lib/mpv-video";
import type { PlaySource } from "@/lib/play-sources";
import { mpvAvailable, mpvClose, mpvOpen, mpvSet } from "@/tauri/mpv";
import {
	type FileHint,
	openInVlc,
	parseVtt,
	type StreamInfo,
	type StreamStatus,
	type SubtitleTrack,
	srtToVtt,
	streamPlay,
	streamStatus,
	streamStop,
	subtitleSync,
	subtitlesList,
	subtitleTranslateCancel,
	subtitleTranslateProgress,
	subtitleTranslateStart,
	subtitleVtt,
	type TranslationProgress,
} from "@/tauri/yts";

export interface PlayRequest {
	/** library key: `movie:tt…` or `ep:tt…:s:e` */
	key: string;
	kind: ProgressKind;
	magnet: string;
	/** what the toolbar shows */
	title: string;
	imdbCode: string;
	hint?: FileHint;
	poster?: string;
	showTitle?: string;
	season?: number;
	episode?: number;
	episodeTitle?: string;
	/** resume position in seconds */
	startAt?: number;
	/** what is playing, e.g. "1080p · 376 seeds agora · 1.6 GB · Torrentio" */
	sourceLabel?: string;
	/** next-best sources, tried in order when this one is too slow */
	fallbacks?: PlaySource[];
}

export interface NextUp {
	label: string;
	start: () => void;
}

/** subtitle sync: seconds of audio per window, windows at most, confidence floor (matches subsync.rs) */
const SYNC_WINDOW_S = 300;
const SYNC_MAX_WINDOWS = 3;
const SYNC_CONFIDENCE = 3;
const OFFSET_STEP = 0.5;
const HIDE_CONTROLS_MS = 3000;
const SAVE_EVERY_MS = 5000;
const NEXT_COUNTDOWN = 10;
/** Virtual track: the best English subtitle, translated to PT on the Mac. */
export const TRANSLATED_ID = "tr-por";
/** Start once the first batch is in (≈ the first 1-2 minutes of film)… */
const LEAD_CUES = 25;
/** …or this much film is covered from the start point. */
const LEAD_SECONDS = 120;
/** Never hold the film longer than this waiting for subtitles. */
const MAX_WAIT_MS = 120_000;
const TRANSLATE_POLL_MS = 2000;
/** Seconds "playing" without moving before the stream is reloaded. */
export const STALL_SECONDS = 5;
/** The remux keeps ~5 min of converted video behind the player. */
const REWIND_WINDOW = 280;
/** Give a new source this long before judging its speed. */
export const SLOW_GRACE_MS = 25_000;
/** Speed is averaged over this window. */
const SLOW_WINDOW_MS = 20_000;
/** Download must beat the film's own bitrate by this much… */
const SLOW_FACTOR = 1.1;
/** …unless this much film is already buffered ahead. */
const AHEAD_OK_S = 90;
/** Still "connecting to peers" after this long → try the next source. */
export const STUCK_CONNECTING_MS = 45_000;
/** Bytes per second the film needs: size over length (guess when unknown). */
export function neededRate(fileSize: number, durationS: number, kind: ProgressKind) {
	const d = durationS > 0 ? durationS : kind === "episode" ? 45 * 60 : 110 * 60;
	return fileSize / d;
}
function mbps(bytesPerS: number) {
	return `${(bytesPerS / 1024 / 1024).toFixed(1).replace(".", ",")} MB/s`;
}

/**
 * WKWebView ships with the HTML Fullscreen API disabled, so the <video>
 * fullscreen button does nothing. Fullscreen is the native window instead:
 * the player already covers the whole window.
 */
async function setWindowFullscreen(on: boolean) {
	try {
		await getCurrentWindow().setFullscreen(on);
	} catch {
		// not running inside Tauri (tests) — ignore
	}
}

function mb(bytes: number) {
	return `${(bytes / 1024 / 1024).toFixed(0)} MB`;
}

function errorText(e: unknown) {
	if (e instanceof Error) return e.message;
	if (e && typeof e === "object" && "message" in e)
		return String((e as { message: unknown }).message);
	return String(e);
}

/** Replace the cues of the player's subtitle track (offset in seconds). */
function applyCues(
	video: HTMLVideoElement | null,
	trackRef: { current: TextTrack | null },
	vtt: string | null,
	offset: number
) {
	if (!video || typeof video.addTextTrack !== "function" || typeof VTTCue === "undefined") return;
	if (!trackRef.current) trackRef.current = video.addTextTrack("subtitles", "Subtitles") ?? null;
	const track = trackRef.current;
	if (!track) return;
	for (const cue of Array.from(track.cues ?? [])) track.removeCue(cue);
	if (!vtt) {
		track.mode = "disabled";
		return;
	}
	for (const c of parseVtt(vtt)) {
		const start = Math.max(0, c.start + offset);
		const end = Math.max(start, c.end + offset);
		track.addCue(new VTTCue(start, end, c.text));
	}
	track.mode = "showing";
}

/** Page class while the native video shows through (see styles.css). */
export const NATIVE_CLASS = "pt-native-video";

/**
 * Full-window player: streams the torrent through the local engine and plays
 * it in the native mpv video when libmpv is installed (anything: mkv, HEVC,
 * DTS — no conversion). Without mpv, or if mpv fails on a file, mp4/mov/webm
 * play in <video> and mkv/avi go through the ffmpeg HLS remux. Offers VLC
 * as a fallback, overlays OpenSubtitles tracks, remembers where you stopped
 * and rolls on to the next episode.
 */
export function Player({
	request,
	onClose,
	next,
}: {
	request: PlayRequest;
	onClose: () => void;
	next?: NextUp | null;
}) {
	const videoRef = useRef<HTMLVideoElement | null>(null);
	const [videoEl, setVideoEl] = useState<HTMLVideoElement | null>(null);
	const attachVideo = useCallback((el: HTMLVideoElement | null) => {
		videoRef.current = el;
		setVideoEl(el);
	}, []);
	const [seekNote, setSeekNote] = useState<string | null>(null);
	// bumped to reload a stuck video; the position to come back to
	const [reloadKey, setReloadKey] = useState(0);
	const pendingSeek = useRef<number | null>(null);
	const trackRef = useRef<TextTrack | null>(null);
	const [info, setInfo] = useState<StreamInfo | null>(null);
	const [error, setError] = useState<string | null>(null);
	const [videoError, setVideoError] = useState(false);
	const [status, setStatus] = useState<StreamStatus | null>(null);
	const [subs, setSubs] = useState<SubtitleTrack[] | null>(null);
	const [subId, setSubId] = useState<string>("");
	const [vtt, setVtt] = useState<string | null>(null);
	const [offset, setOffset] = useState(0);
	// measured against the file's own speech (subtitle_sync); the manual
	// ±0.5 s buttons add on top of it
	const [autoOffset, setAutoOffset] = useState(0);
	const [syncNote, setSyncNote] = useState<string | null>(null);
	// which subtitle the text in `vtt` belongs to (subId, or file:<name>)
	const [vttOwner, setVttOwner] = useState("");
	const [subError, setSubError] = useState<string | null>(null);
	const [fullscreen, setFullscreen] = useState(false);
	const [idle, setIdle] = useState(false);
	const [resumedAt, setResumedAt] = useState(0);
	const [countdown, setCountdown] = useState<number | null>(null);
	const [translation, setTranslation] = useState<TranslationProgress | null>(null);
	const [waitedOut, setWaitedOut] = useState(false);
	const [skipWait, setSkipWait] = useState(false);
	const [translateNote, setTranslateNote] = useState<string | null>(null);
	// bumping this restarts the stream (used by "start over" on remuxed files)
	const [restart, setRestart] = useState<{ key: string; n: number }>({ key: "", n: 0 });
	// native mpv video for this stream (null while asking); off after a failure
	const [native, setNative] = useState<boolean | null>(null);
	const [nativeFailed, setNativeFailed] = useState(false);
	const [cueText, setCueText] = useState<string | null>(null);
	const topBarRef = useRef<HTMLDivElement>(null);
	const bottomBarRef = useRef<HTMLDivElement>(null);
	/** where this stream starts: the resume point, or 0 after "start over" */
	// the torrent playing: the chosen one, or a reserve after a slow start
	const sources = useMemo<PlaySource[]>(
		() => [
			{ magnet: request.magnet, hint: request.hint, label: request.sourceLabel ?? "" },
			...(request.fallbacks ?? []),
		],
		[request.magnet, request.hint, request.sourceLabel, request.fallbacks]
	);
	const [sourceIdx, setSourceIdx] = useState(0);
	const [switchAt, setSwitchAt] = useState<number | null>(null);
	const [switchNote, setSwitchNote] = useState<string | null>(null);
	const current = sources[sourceIdx] ?? sources[0];
	const currentRef = useRef(current);
	currentRef.current = current;
	// a new title starts on its own best source
	const lastKey = useRef(request.key);
	if (lastKey.current !== request.key) {
		lastKey.current = request.key;
		if (sourceIdx !== 0) setSourceIdx(0);
		if (switchAt !== null) setSwitchAt(null);
	}
	const startAt = switchAt ?? (restart.key === request.key ? 0 : (request.startAt ?? 0));
	const idleTimer = useRef<ReturnType<typeof setTimeout> | null>(null);
	const infoRef = useRef<StreamInfo | null>(null);
	infoRef.current = info;
	const requestRef = useRef(request);
	requestRef.current = request;

	const fullscreenRef = useRef(false);
	const toggleFullscreen = useCallback(() => {
		const nextFs = !fullscreenRef.current;
		fullscreenRef.current = nextFs;
		setFullscreen(nextFs);
		void setWindowFullscreen(nextFs);
	}, []);

	/** Film position: remuxed streams start at `time_offset`. */
	const position = useCallback(() => {
		const v = videoRef.current;
		const i = infoRef.current;
		if (!v || !i) return 0;
		return v.currentTime + (i.remuxed ? i.time_offset : 0);
	}, []);

	const duration = useCallback(() => {
		const v = videoRef.current;
		const i = infoRef.current;
		if (i?.duration && i.duration > 0) return i.duration;
		return v && Number.isFinite(v.duration) ? v.duration : 0;
	}, []);

	const persist = useCallback(
		(pos?: number) => {
			const r = requestRef.current;
			const p = pos ?? position();
			if (!infoRef.current || p <= 0) return;
			saveProgress({
				key: r.key,
				kind: r.kind,
				imdb: r.imdbCode,
				title: r.title,
				poster: r.poster,
				showTitle: r.showTitle,
				season: r.season,
				episode: r.episode,
				episodeTitle: r.episodeTitle,
				magnet: currentRef.current?.magnet ?? r.magnet,
				hint: currentRef.current?.hint ?? r.hint,
				position: p,
				duration: duration(),
			});
		},
		[position, duration]
	);

	const close = useCallback(() => {
		persist();
		fullscreenRef.current = false;
		void setWindowFullscreen(false);
		onClose();
	}, [onClose, persist]);

	// leave fullscreen if the player unmounts any other way
	useEffect(() => () => void setWindowFullscreen(false), []);

	// keyboard: F toggles fullscreen, Esc leaves it (or closes), space pauses
	useEffect(() => {
		const onKey = (e: KeyboardEvent) => {
			if (e.target instanceof HTMLSelectElement || e.target instanceof HTMLInputElement) return;
			if (e.key === "f" || e.key === "F") {
				e.preventDefault();
				toggleFullscreen();
			} else if (e.key === "Escape") {
				e.preventDefault();
				if (fullscreen) toggleFullscreen();
				else close();
			} else if (e.key === " " && videoRef.current) {
				e.preventDefault();
				if (videoRef.current.paused) void videoRef.current.play();
				else videoRef.current.pause();
			}
		};
		window.addEventListener("keydown", onKey);
		return () => window.removeEventListener("keydown", onKey);
	}, [fullscreen, toggleFullscreen, close]);

	// in fullscreen the toolbar and cursor hide after a few idle seconds
	const wake = useCallback(() => {
		setIdle(false);
		if (idleTimer.current) clearTimeout(idleTimer.current);
		idleTimer.current = setTimeout(() => setIdle(true), HIDE_CONTROLS_MS);
	}, []);
	useEffect(() => {
		wake();
		return () => {
			if (idleTimer.current) clearTimeout(idleTimer.current);
		};
	}, [wake]);
	const hideChrome = fullscreen && idle && countdown === null;

	// start streaming; drop the torrent (and its cache) when this stream ends
	useEffect(() => {
		let cancelled = false;
		let startedId: number | null = null;
		setInfo(null);
		setError(null);
		setVideoError(false);
		setStatus(null);
		// subtitles belong to the episode, not to the source: a source switch
		// keeps them (they used to vanish after an automatic switch)
		setCountdown(null);
		setResumedAt(0);
		trackRef.current = null;
		setNative(null);
		mpvAvailable()
			.then(has => {
				const direct = has && !nativeFailed;
				if (!cancelled) setNative(direct);
				return streamPlay(current?.magnet ?? request.magnet, current?.hint, startAt, direct);
			})
			.then(res => {
				startedId = res.torrent_id;
				if (cancelled) {
					void streamStop(res.torrent_id);
					return;
				}
				setInfo(res);
				if (res.remuxed && res.time_offset > 0) setResumedAt(res.time_offset);
			})
			.catch(e => {
				if (!cancelled) setError(errorText(e));
			});
		return () => {
			cancelled = true;
			persist();
			// only stops if nothing newer started meanwhile
			if (startedId !== null) void streamStop(startedId);
		};
	}, [current?.magnet, request.key, restart.n, nativeFailed]);

	// Native video: mpv draws under the page; the adapter stands in for <video>.
	useEffect(() => {
		if (!info || !native) return;
		const mv = new MpvVideo();
		const el = mv as unknown as HTMLVideoElement;
		let gone = false;
		document.documentElement.classList.add(NATIVE_CLASS);
		const onCue = () => setCueText(mv.activeCue);
		const onFail = () => {
			if (!gone) setNativeFailed(true);
		};
		mv.addEventListener("cuechange", onCue);
		mv.addEventListener("error", onFail);
		trackRef.current = null;
		mpvOpen(info.url, startAt)
			.then(() => {
				if (!gone) attachVideo(el);
			})
			.catch(onFail);
		return () => {
			gone = true;
			mv.removeEventListener("cuechange", onCue);
			mv.removeEventListener("error", onFail);
			mv.destroy();
			attachVideo(null);
			trackRef.current = null;
			setCueText(null);
			document.documentElement.classList.remove(NATIVE_CLASS);
			void mpvClose().catch(() => {});
		};
	}, [info, native, startAt, attachVideo]);

	// native files: jump to the saved position once metadata is in
	const onLoadedMetadata = useCallback(() => {
		const v = videoRef.current;
		const i = infoRef.current;
		if (v && pendingSeek.current !== null) {
			// back from a stall reload: same spot, keep playing
			v.currentTime = pendingSeek.current;
			pendingSeek.current = null;
			try {
				v.play()?.catch(() => {});
			} catch {
				// ignore
			}
			applyCues(v, trackRef, vtt, offset + autoOffset - (i?.remuxed ? i.time_offset : 0));
			return;
		}
		if (v && i && !i.remuxed && startAt > 0 && startAt < (duration() || Infinity) - 5) {
			// mpv already opened the file at startAt
			if (!(v instanceof MpvVideo)) v.currentTime = startAt;
			setResumedAt(startAt);
		}
		applyCues(
			videoRef.current,
			trackRef,
			vtt,
			offset + autoOffset - (i?.remuxed ? i.time_offset : 0)
		);
	}, [startAt, duration, vtt, offset, autoOffset]);

	// hide the "resumed" banner after a while
	useEffect(() => {
		if (!resumedAt) return;
		const t = setTimeout(() => setResumedAt(0), 8000);
		return () => clearTimeout(t);
	}, [resumedAt]);

	const startOver = useCallback(() => {
		setResumedAt(0);
		if (info?.remuxed) setRestart(r => ({ key: request.key, n: r.n + 1 }));
		else if (videoRef.current) videoRef.current.currentTime = 0;
	}, [info, request.key]);

	// save progress while playing
	useEffect(() => {
		if (!info) return;
		const id = setInterval(() => {
			if (videoRef.current && !videoRef.current.paused) persist();
		}, SAVE_EVERY_MS);
		return () => clearInterval(id);
	}, [info, persist]);

	// subtitles: listed right away so a translation can run while the film buffers
	useEffect(() => {
		let cancelled = false;
		setSubs(null);
		setSubId("");
		setVtt(null);
		setTranslation(null);
		setWaitedOut(false);
		setSkipWait(false);
		subtitlesList(request.imdbCode, request.season, request.episode)
			.then(list => {
				if (cancelled) return;
				const hasPt = list.some(t => t.lang === "por" || t.lang === "pob");
				const english = list.find(t => t.lang === "eng");
				const tracks =
					!hasPt && english
						? [
								{
									id: TRANSLATED_ID,
									lang: "por",
									label: "Português (traduzido do inglês)",
									url: english.url,
								},
								...list,
							]
						: list;
				setSubs(tracks);
				if (tracks[0]) setSubId(tracks[0].id);
			})
			.catch(() => {
				if (!cancelled) setSubs([]);
			});
		return () => {
			cancelled = true;
		};
	}, [request.imdbCode, request.season, request.episode, request.key]);

	// on-device translation of the English track, from the start point onward
	useEffect(() => {
		if (subId !== TRANSLATED_ID || !subs) return;
		const source = subs.find(s => s.id === TRANSLATED_ID);
		if (!source) return;
		let cancelled = false;
		let timer: ReturnType<typeof setTimeout> | null = null;
		setTranslation(null);
		setTranslateNote(null);
		const fallBackToEnglish = (msg: string) => {
			setTranslateNote(`Tradução indisponível — a usar inglês. ${msg}`);
			const english = subs.find(s => s.lang === "eng");
			setSubId(english?.id ?? "");
		};
		subtitleTranslateStart(source.url, startAt)
			.then(jobId => {
				const poll = () => {
					subtitleTranslateProgress(jobId)
						.then(p => {
							if (cancelled || !p) return;
							setTranslation(p);
							if (p.done > 0) {
								setVtt(p.vtt);
								setVttOwner(TRANSLATED_ID);
							}
							if (p.error) {
								if (p.done === 0) fallBackToEnglish(p.error);
								return;
							}
							if (!p.finished) timer = setTimeout(poll, TRANSLATE_POLL_MS);
						})
						.catch(() => {
							if (!cancelled) timer = setTimeout(poll, TRANSLATE_POLL_MS);
						});
				};
				if (!cancelled) poll();
			})
			.catch(e => {
				if (!cancelled) fallBackToEnglish(errorText(e));
			});
		return () => {
			cancelled = true;
			if (timer) clearTimeout(timer);
			void subtitleTranslateCancel();
		};
	}, [subId, subs, startAt]);

	// don't hold the film forever waiting for subtitles
	useEffect(() => {
		const t = setTimeout(() => setWaitedOut(true), MAX_WAIT_MS);
		return () => clearTimeout(t);
	}, [request.key]);

	// download the chosen subtitle (the translated one comes from its job)
	useEffect(() => {
		if (!subs || !subId || subId === TRANSLATED_ID) return;
		const track = subs.find(s => s.id === subId);
		if (!track) return;
		let cancelled = false;
		setSubError(null);
		subtitleVtt(track.url)
			.then(text => {
				if (!cancelled) {
					setVtt(text);
					setVttOwner(subId);
				}
			})
			.catch(() => {
				if (!cancelled) setSubError("Could not load that subtitle");
			});
		return () => {
			cancelled = true;
		};
	}, [subs, subId]);

	// a new subtitle starts in sync (translation updates keep the offset)
	useEffect(() => {
		if (subId) setOffset(0);
		setAutoOffset(0);
		setSyncNote(null);
	}, [subId]);

	// line the subtitle up with the file's own speech: subtitles are timed
	// for one release, and another release of the same episode (WEB vs
	// BluRay) runs seconds apart. Native files only (the remux URL is HLS).
	// 5 minutes from where playback starts; when that isn't conclusive (an
	// intro, credits) a 2nd and 3rd window join in as the film plays.
	const syncUrl = native && info && !info.remuxed ? info.url : null;
	// only once the text on screen is the chosen subtitle's own: a switch
	// used to analyse the previous subtitle while the new one downloaded
	const syncKey =
		vtt && vttOwner && (vttOwner === subId || vttOwner.startsWith("file:")) ? vttOwner : null;
	const vttRef = useRef(vtt);
	vttRef.current = vtt;
	useEffect(() => {
		if (!syncUrl || !syncKey) return;
		let cancelled = false;
		let timer: ReturnType<typeof setInterval> | null = null;
		const from = Math.max(0, Math.floor(startAt));
		const run = (windows: number) => {
			const text = vttRef.current;
			if (!text) return;
			setSyncNote("a sincronizar legendas…");
			const starts = Array.from({ length: windows }, (_, i) => from + SYNC_WINDOW_S * i);
			subtitleSync(syncUrl, text, starts)
				.then(fit => {
					if (cancelled) return;
					if (fit.shift !== null) {
						setAutoOffset(fit.shift);
						setSyncNote(
							`legendas sincronizadas ${fit.shift > 0 ? "+" : ""}${fit.shift.toFixed(1)}s`
						);
					} else if (fit.confidence >= SYNC_CONFIDENCE) {
						setSyncNote("legendas já estavam certas");
					} else if (windows >= SYNC_MAX_WINDOWS) {
						setSyncNote("não consegui confirmar a sincronização — usa ±0.5s");
					} else {
						// not clear yet: add the next 5 minutes once playback gets there
						setSyncNote("a sincronizar legendas…");
						timer = setInterval(() => {
							const t = videoRef.current?.currentTime ?? 0;
							if (t >= from + SYNC_WINDOW_S * windows) {
								if (timer) clearInterval(timer);
								timer = null;
								run(windows + 1);
							}
						}, 5000);
					}
				})
				.catch(() => {
					if (!cancelled) setSyncNote(null);
				});
		};
		run(1);
		return () => {
			cancelled = true;
			if (timer) clearInterval(timer);
		};
	}, [syncUrl, syncKey, startAt]);

	// (re)build cues whenever the text or the sync offset changes; remuxed
	// streams start at time_offset, so cues shift back by it
	useEffect(() => {
		applyCues(
			videoRef.current,
			trackRef,
			vtt,
			offset + autoOffset - (info?.remuxed ? info.time_offset : 0)
		);
	}, [vtt, offset, autoOffset, info]);

	// live download stats, also while the stream is still being prepared
	useEffect(() => {
		if (error) return;
		const id = setInterval(() => {
			streamStatus()
				.then(setStatus)
				.catch(() => {});
		}, 1000);
		return () => clearInterval(id);
	}, [error]);

	// next-episode countdown
	useEffect(() => {
		if (countdown === null || !next) return;
		if (countdown <= 0) {
			setCountdown(null);
			next.start();
			return;
		}
		const t = setTimeout(() => setCountdown(c => (c === null ? null : c - 1)), 1000);
		return () => clearTimeout(t);
	}, [countdown, next]);

	const onEnded = useCallback(() => {
		const d = duration();
		persist(d > 0 ? d : position());
		if (next) setCountdown(NEXT_COUNTDOWN);
	}, [duration, persist, position, next]);

	// the adapter has no JSX props: wire its events here
	useEffect(() => {
		if (!native || !videoEl) return;
		videoEl.addEventListener("loadedmetadata", onLoadedMetadata);
		videoEl.addEventListener("ended", onEnded);
		return () => {
			videoEl.removeEventListener("loadedmetadata", onLoadedMetadata);
			videoEl.removeEventListener("ended", onEnded);
		};
	}, [native, videoEl, onLoadedMetadata, onEnded]);

	// keep the picture between the top bar and the control bar
	useEffect(() => {
		if (!native || !videoEl) return;
		const apply = () => {
			const h = window.innerHeight || 1;
			const top = hideChrome ? 0 : (topBarRef.current?.offsetHeight ?? 0) / h;
			const bottom = hideChrome ? 0 : (bottomBarRef.current?.offsetHeight ?? 0) / h;
			void mpvSet("video-margin-ratio-top", top.toFixed(4)).catch(() => {});
			void mpvSet("video-margin-ratio-bottom", bottom.toFixed(4)).catch(() => {});
		};
		apply();
		window.addEventListener("resize", apply);
		return () => window.removeEventListener("resize", apply);
	}, [native, videoEl, hideChrome]);

	const nudge = useCallback((delta: number) => {
		setOffset(o => Math.round((o + delta) * 10) / 10);
	}, []);

	const vlc = useCallback(() => {
		if (!info) return;
		openInVlc(info.url, vtt ?? undefined).catch(e => setError(errorText(e)));
	}, [info, vtt]);

	const onDrop = useCallback((e: React.DragEvent) => {
		e.preventDefault();
		const file = e.dataTransfer.files[0];
		if (!file || !/\.(srt|vtt)$/i.test(file.name)) return;
		void file.text().then(text => {
			setSubId("");
			setVtt(srtToVtt(text));
			setVttOwner(`file:${file.name}`);
		});
	}, []);

	const playsHere = native ? !!info && !nativeFailed : info?.in_app && info.play_url && !videoError;

	// Hold playback until the subtitle is ready: a translation needs its first
	// batch (≈ the first minutes); meanwhile the film keeps buffering.
	const translationLead =
		translation !== null &&
		(translation.finished ||
			translation.error !== null ||
			translation.done >= Math.min(LEAD_CUES, translation.total) ||
			translation.ready_until >= startAt + LEAD_SECONDS);
	const subtitlesReady =
		subs !== null &&
		(subs.length === 0 ||
			subId === "" ||
			(subId === TRANSLATED_ID ? translationLead : vtt !== null || subError !== null));
	const gateOpen = !!playsHere && (subtitlesReady || waitedOut || skipWait);
	const gateOpenRef = useRef(false);
	useEffect(() => {
		const v = videoRef.current;
		if (gateOpen && !gateOpenRef.current && v) {
			gateOpenRef.current = true;
			try {
				// jsdom (tests) returns undefined here
				v.play()?.catch(() => {});
			} catch {
				// autoplay refused: the controls are there
			}
		}
		if (!gateOpen) gateOpenRef.current = false;
	}, [gateOpen]);

	// Stall watchdog: WebKit can freeze a remux that switched from "live" to a
	// finished video while paused. Playing but stuck for a few seconds → reload
	// the stream and come back to the same second.
	useEffect(() => {
		if (!info || !gateOpen || native) return;
		let last = -1;
		let stuck = 0;
		const id = setInterval(() => {
			const v = videoRef.current;
			if (!v || v.paused || v.ended || v.seeking) {
				stuck = 0;
				last = v?.currentTime ?? -1;
				return;
			}
			const end = (info.duration || 0) - (info.remuxed ? info.time_offset : 0);
			if (Math.abs(v.currentTime - last) < 0.05 && (end <= 0 || v.currentTime < end - 3)) stuck++;
			else stuck = 0;
			last = v.currentTime;
			if (stuck >= STALL_SECONDS) {
				stuck = 0;
				pendingSeek.current = v.currentTime;
				setReloadKey(k => k + 1);
			}
		}, 1000);
		return () => clearInterval(id);
	}, [info, gateOpen, native]);

	// ---- slow source → the next best one (2 reserves at most)
	const hasReserve = sourceIdx < sources.length - 1;
	const switchSource = useCallback(
		(why: string) => {
			const next = sources[sourceIdx + 1];
			if (!next) return;
			const at = info ? position() : startAt;
			persist(at > 0 ? at : undefined);
			setSwitchAt(at > 0 ? at : 0);
			setSwitchNote(`${why} — a passar para: ${next.label || "a fonte seguinte"}`);
			setSourceIdx(i => i + 1);
		},
		[sources, sourceIdx, info, position, startAt, persist]
	);
	useEffect(() => {
		if (!switchNote) return;
		const t = setTimeout(() => setSwitchNote(null), 12_000);
		return () => clearTimeout(t);
	}, [switchNote]);

	// stuck on "connecting to peers"
	useEffect(() => {
		if (info || error || !hasReserve) return;
		const t = setTimeout(
			() => switchSource("Sem peers a responder ao fim de 45 s"),
			STUCK_CONNECTING_MS
		);
		return () => clearTimeout(t);
	}, [info, error, hasReserve, switchSource]);

	// the source failed outright
	useEffect(() => {
		if (error && hasReserve) switchSource("Esta fonte falhou");
	}, [error, hasReserve, switchSource]);

	// too slow for this film's bitrate, and not much buffered
	const samples = useRef<{ t: number; bytes: number }[]>([]);
	const sourceStart = useRef(Date.now());
	useEffect(() => {
		samples.current = [];
		sourceStart.current = Date.now();
	}, [info]);
	useEffect(() => {
		if (!info || !status || !hasReserve) return;
		const now = Date.now();
		samples.current.push({ t: now, bytes: status.progress_bytes });
		samples.current = samples.current.filter(s => now - s.t <= SLOW_WINDOW_MS + 2000);
		if (now - sourceStart.current < SLOW_GRACE_MS) return;
		const first = samples.current[0];
		if (!first || now - first.t < SLOW_WINDOW_MS * 0.75) return;
		const speed = (status.progress_bytes - first.bytes) / ((now - first.t) / 1000);
		const need = neededRate(info.file_size, duration(), request.kind);
		const complete = status.total_bytes > 0 && status.progress_bytes >= status.total_bytes * 0.98;
		const v = videoRef.current;
		let ahead = 0;
		if (v) {
			try {
				const b = v.buffered;
				if (b && b.length > 0) ahead = b.end(b.length - 1) - v.currentTime;
			} catch {
				ahead = 0;
			}
		}
		if (!complete && speed < need * SLOW_FACTOR && ahead < AHEAD_OK_S) {
			switchSource(`Fonte lenta (${mbps(speed)}; este ficheiro precisa de ~${mbps(need)})`);
		}
	}, [status, info, hasReserve, duration, request.kind, switchSource]);

	const pct =
		status && status.total_bytes > 0 ? (status.progress_bytes / status.total_bytes) * 100 : 0;

	return (
		<div
			role="dialog"
			aria-label={`Playing ${request.title}`}
			data-pt-player
			className={`fixed inset-0 z-[100] flex flex-col text-white ${native ? "bg-transparent" : "bg-black"}`}
			onDragOver={e => e.preventDefault()}
			onDrop={onDrop}
			onMouseMove={wake}
			style={hideChrome ? { cursor: "none" } : undefined}
		>
			<div
				ref={topBarRef}
				data-pt-drag-region
				className="macos:pl-20 flex flex-wrap items-center gap-2 bg-black p-3 text-sm transition-opacity duration-300"
				style={hideChrome ? { opacity: 0, pointerEvents: "none" } : undefined}
			>
				<Button size="sm" variant="secondary" onClick={close}>
					✕ Close
				</Button>
				<span className="mr-auto truncate font-medium" data-pt-drag-region>
					{request.title}
				</span>
				{current?.label && (
					<span className="text-xs text-white/60" data-testid="source-label">
						{current.label}
					</span>
				)}
				{info?.engine && (
					<span
						className={`text-xs ${info.engine === "librqbit" ? "text-amber-300" : "text-white/40"}`}
						title={
							info.engine === "librqbit"
								? "libtorrent indisponível — a usar o motor de reserva (mais lento). brew install libtorrent-rasterbar"
								: "Motor de torrents"
						}
						data-testid="engine"
					>
						{info.engine === "librqbit" ? "⚠ motor de reserva" : "libtorrent"}
					</span>
				)}
				{hasReserve && (
					<Button
						size="sm"
						variant="secondary"
						onClick={() => switchSource("Mudaste de fonte")}
						title={sources[sourceIdx + 1]?.label}
					>
						⇄ Outra fonte
					</Button>
				)}
				{native && info && (
					<span
						className="rounded bg-white/10 px-2 py-0.5 text-xs text-white/70"
						title={info.file_name}
					>
						leitor nativo (mpv)
					</span>
				)}
				{info?.remuxed && (
					<span
						className="rounded bg-white/10 px-2 py-0.5 text-xs text-white/70"
						title={info.file_name}
					>
						mkv → conversão ao vivo
					</span>
				)}
				{status && (
					<span className="text-white/70">
						{status.peers} peers · {status.download_mbps.toFixed(1)} MB/s ·{" "}
						{mb(status.progress_bytes)} ({pct.toFixed(1)}%)
					</span>
				)}
				{subs && subs.length > 0 && (
					<select
						aria-label="Subtitles"
						className="rounded bg-white/10 px-2 py-1"
						value={subId}
						onChange={e => {
							setSubId(e.target.value);
							if (!e.target.value) setVtt(null);
						}}
					>
						<option value="">No subtitles</option>
						{subs.map(s => (
							<option key={s.id} value={s.id}>
								{s.label}
							</option>
						))}
					</select>
				)}
				{subId === TRANSLATED_ID &&
					translation &&
					!translation.finished &&
					!translation.error &&
					gateOpen && (
						<span className="text-xs text-white/60">
							tradução {translation.done}/{translation.total}
						</span>
					)}
				{subs && subs.length === 0 && (
					<span className="text-white/60">No subtitles found — drop a .srt</span>
				)}
				{vtt && (
					<span className="flex items-center gap-1">
						<Button size="sm" variant="secondary" onClick={() => nudge(-OFFSET_STEP)}>
							−0.5s
						</Button>
						<span className="w-14 text-center tabular-nums">
							{offset > 0 ? `+${offset}` : offset}s
						</span>
						<Button size="sm" variant="secondary" onClick={() => nudge(OFFSET_STEP)}>
							+0.5s
						</Button>
						{syncNote && (
							<span className="text-xs text-white/60" data-testid="sync-note">
								{syncNote}
							</span>
						)}
					</span>
				)}
				{next && (
					<Button size="sm" variant="secondary" onClick={next.start} title={next.label}>
						⏭ Próximo
					</Button>
				)}
				{info && (
					<Button size="sm" variant="secondary" onClick={vlc}>
						Open in VLC
					</Button>
				)}
				<Button
					size="sm"
					variant="secondary"
					onClick={toggleFullscreen}
					aria-pressed={fullscreen}
					title="Fullscreen (F)"
				>
					{fullscreen ? "⤡ Exit fullscreen" : "⤢ Fullscreen"}
				</Button>
			</div>
			{switchNote && (
				<p className="bg-black px-3 py-1 text-xs text-amber-300" data-testid="switch-note">
					{switchNote}
				</p>
			)}
			{subError && <p className="bg-black px-3 text-xs text-red-400">{subError}</p>}
			{translateNote && <p className="bg-black px-3 text-xs text-amber-300">{translateNote}</p>}

			<div className="relative flex min-h-0 flex-1 items-center justify-center">
				{error && <p className="max-w-lg p-6 text-center text-red-400">{error}</p>}
				{!error && !info && (
					<div className="absolute inset-0 flex flex-col items-center justify-center gap-1 bg-black text-center">
						<p className="text-white/70">A ligar aos peers e a preparar o vídeo…</p>
						{status && (
							<p className="text-xs text-white/50">
								{status.peers} peers · {status.download_mbps.toFixed(1)} MB/s
							</p>
						)}
					</div>
				)}
				{info && playsHere && native && (
					// biome-ignore lint/a11y/noStaticElementInteractions: double-click = fullscreen, like the <video>
					<div
						data-testid="native-video"
						className="absolute inset-0"
						onDoubleClick={e => {
							e.preventDefault();
							toggleFullscreen();
						}}
					>
						{gateOpen && cueText && (
							<p
								data-testid="native-cue"
								className="absolute right-0 bottom-[6%] left-0 mx-auto w-fit max-w-[80%] whitespace-pre-line rounded bg-black/55 px-3 py-1 text-center text-[clamp(18px,2.6vw,40px)] leading-snug"
								style={{ textShadow: "0 1px 3px #000" }}
							>
								{cueText}
							</p>
						)}
					</div>
				)}
				{info && playsHere && !native && (
					// biome-ignore lint/a11y/useMediaCaption: captions come from the subtitle picker
					<video
						ref={attachVideo}
						key={reloadKey}
						src={
							info.play_url
								? reloadKey > 0
									? `${info.play_url}${info.play_url.includes("?") ? "&" : "?"}r=${reloadKey}`
									: info.play_url
								: undefined
						}
						preload="auto"
						className="h-full w-full"
						style={gateOpen ? undefined : { visibility: "hidden" }}
						onDoubleClick={e => {
							e.preventDefault();
							toggleFullscreen();
						}}
						onError={() => setVideoError(true)}
						onLoadedMetadata={onLoadedMetadata}
						onEnded={onEnded}
					/>
				)}
				{info && playsHere && !gateOpen && (
					<div className="absolute inset-0 flex flex-col items-center justify-center gap-3 bg-black text-center">
						<p className="text-lg">A preparar o filme com legenda em português…</p>
						<ul className="flex flex-col gap-1 text-sm text-white/80">
							<li>
								✓ Vídeo pronto
								{status && ` · ${mb(status.progress_bytes)} em cache · ${status.peers} peers`}
							</li>
							<li>
								{subId === TRANSLATED_ID
									? translation
										? `⏳ A traduzir a legenda: ${Math.min(translation.done, LEAD_CUES)}/${Math.min(LEAD_CUES, translation.total)} falas`
										: "⏳ A traduzir a legenda…"
									: subs === null
										? "⏳ A procurar legendas…"
										: "⏳ A descarregar a legenda…"}
							</li>
						</ul>
						{subId === TRANSLATED_ID && translation && (
							<div className="h-1 w-64 overflow-hidden rounded bg-white/20">
								<div
									className="h-full bg-white transition-all"
									style={{
										width: `${Math.min(100, (translation.done / Math.max(1, Math.min(LEAD_CUES, translation.total))) * 100)}%`,
									}}
								/>
							</div>
						)}
						<Button size="sm" variant="secondary" onClick={() => setSkipWait(true)}>
							Começar já
						</Button>
					</div>
				)}
				{info && !playsHere && (
					<div className="flex max-w-lg flex-col items-center gap-3 p-6 text-center">
						<p>
							{videoError
								? "The built-in player can't decode this file (codec)."
								: info.remux_error
									? `Não deu para converter ${info.file_name}: ${info.remux_error}`
									: `${info.file_name} is not a format the built-in player supports.`}
						</p>
						{info.remux_error && (
							<p className="text-white/70">
								Fecha e escolhe outra fonte em “Fontes”, ou tenta no VLC.
							</p>
						)}
						<p className="text-white/70">
							It keeps streaming here — VLC plays it, with the chosen subtitle.
						</p>
						<Button onClick={vlc}>Open in VLC</Button>
					</div>
				)}
				{resumedAt > 0 && (
					<div className="absolute top-4 left-1/2 flex -translate-x-1/2 items-center gap-3 rounded-full bg-black/80 px-4 py-2 text-sm">
						<span>Retomado em {formatClock(resumedAt)}</span>
						<Button size="sm" variant="secondary" onClick={startOver}>
							⟲ Recomeçar
						</Button>
					</div>
				)}
				{countdown !== null && next && (
					<div className="absolute right-6 bottom-20 flex flex-col gap-2 rounded-xl bg-black/85 p-4 text-sm">
						<span className="text-white/70">A seguir, em {countdown}s</span>
						<span className="font-medium">{next.label}</span>
						<span className="flex gap-2">
							<Button
								size="sm"
								onClick={() => {
									setCountdown(null);
									next.start();
								}}
							>
								▶ Ver agora
							</Button>
							<Button size="sm" variant="secondary" onClick={() => setCountdown(null)}>
								Cancelar
							</Button>
						</span>
					</div>
				)}
			</div>
			<div
				ref={bottomBarRef}
				className={native ? "bg-black" : undefined}
				style={hideChrome ? { background: "transparent" } : undefined}
			>
				{info && playsHere && gateOpen && (
					<Controls
						video={videoEl}
						duration={info.duration}
						offset={info.remuxed ? info.time_offset : 0}
						hidden={hideChrome}
						onSeekNote={setSeekNote}
						rewindWindow={info.remuxed ? REWIND_WINDOW : undefined}
					/>
				)}
				{seekNote && <p className="px-4 pb-2 text-xs text-amber-300">{seekNote}</p>}
			</div>
		</div>
	);
}
