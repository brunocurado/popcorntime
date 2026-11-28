import { Button } from "@popcorntime/ui/components/button";
import { useCallback, useEffect, useState } from "react";
import { formatClock } from "@/lib/library";

/**
 * Our own controls. While the remux is still converting, WebKit treats the
 * HLS as a *live* stream (duration = Infinity, the bar ends wherever the
 * conversion is, and pausing re-labels it) — which looked like the episode
 * shrinking. Here the total comes from ffprobe and never changes; the part
 * not converted yet is shown and seeking stops at it.
 */
export interface ControlsProps {
	video: HTMLVideoElement | null;
	/** real length of the film in seconds (ffprobe), 0 if unknown */
	duration: number;
	/** seconds of film before the stream's 0 (remux started at a resume point) */
	offset: number;
	hidden: boolean;
	onSeekNote?: (note: string | null) => void;
	/** seconds you can go back from the furthest point reached (the remux
	 * deletes older segments); undefined = no limit */
	rewindWindow?: number;
}

interface Clock {
	t: number;
	ready: number;
	paused: boolean;
	volume: number;
	muted: boolean;
}

function readClock(v: HTMLVideoElement, offset: number): Clock {
	const s = v.seekable;
	const b = v.buffered;
	const end = Math.max(
		s.length ? s.end(s.length - 1) : 0,
		b.length ? b.end(b.length - 1) : 0,
		Number.isFinite(v.duration) ? v.duration : 0
	);
	return {
		t: v.currentTime + offset,
		ready: end + offset,
		paused: v.paused,
		volume: v.volume,
		muted: v.muted,
	};
}

export function Controls({
	video,
	duration,
	offset,
	hidden,
	onSeekNote,
	rewindWindow,
}: ControlsProps) {
	const [clock, setClock] = useState<Clock>({
		t: offset,
		ready: offset,
		paused: true,
		volume: 1,
		muted: false,
	});
	const [furthest, setFurthest] = useState(offset);
	useEffect(() => setFurthest(f => Math.max(f, clock.t)), [clock.t]);

	useEffect(() => {
		if (!video) return;
		const update = () => setClock(readClock(video, offset));
		const events = [
			"timeupdate",
			"progress",
			"play",
			"pause",
			"volumechange",
			"durationchange",
			"loadedmetadata",
		];
		for (const e of events) video.addEventListener(e, update);
		update();
		// the live playlist grows without events while paused
		const id = setInterval(update, 1000);
		return () => {
			for (const e of events) video.removeEventListener(e, update);
			clearInterval(id);
		};
	}, [video, offset]);

	const total = duration > 0 ? duration : Math.max(clock.ready, clock.t);
	const converting = duration > 0 && clock.ready < duration - 5;

	const seekTo = useCallback(
		(filmTime: number) => {
			if (!video) return;
			const earliest =
				rewindWindow !== undefined ? Math.max(offset, furthest - rewindWindow) : offset;
			let target = Math.max(offset, Math.min(filmTime, total));
			if (target > clock.ready - 2) {
				target = Math.max(offset, clock.ready - 2);
				onSeekNote?.(`Ainda a converter — por agora só até ${formatClock(clock.ready)}`);
			} else if (target < earliest) {
				target = earliest;
				onSeekNote?.(
					`Só dá para recuar até ${formatClock(earliest)} (a conversão guarda os últimos 5 min)`
				);
			} else {
				onSeekNote?.(null);
			}
			video.currentTime = target - offset;
		},
		[video, offset, total, clock.ready, onSeekNote, rewindWindow, furthest]
	);

	// arrow keys: ±10 s
	useEffect(() => {
		const onKey = (e: KeyboardEvent) => {
			if (e.target instanceof HTMLInputElement || e.target instanceof HTMLSelectElement) return;
			if (e.key === "ArrowRight") {
				e.preventDefault();
				seekTo(clock.t + 10);
			} else if (e.key === "ArrowLeft") {
				e.preventDefault();
				seekTo(clock.t - 10);
			}
		};
		window.addEventListener("keydown", onKey);
		return () => window.removeEventListener("keydown", onKey);
	}, [seekTo, clock.t]);

	if (!video) return null;
	const pct = (x: number) => `${total > 0 ? Math.min(100, Math.max(0, (x / total) * 100)) : 0}%`;

	return (
		<div
			className="flex items-center gap-3 px-4 py-3 text-sm transition-opacity duration-300"
			style={hidden ? { opacity: 0, pointerEvents: "none" } : undefined}
		>
			<Button
				size="sm"
				variant="secondary"
				aria-label={clock.paused ? "Play" : "Pause"}
				onClick={() => {
					if (video.paused) {
						try {
							video.play()?.catch(() => {});
						} catch {
							// ignore
						}
					} else video.pause();
				}}
			>
				{clock.paused ? "▶" : "❚❚"}
			</Button>
			<span className="w-28 shrink-0 text-right tabular-nums" data-testid="clock">
				{formatClock(clock.t)} / {formatClock(total)}
			</span>
			<div className="relative flex h-6 min-w-0 flex-1 items-center">
				<div className="absolute right-0 left-0 h-1.5 rounded bg-white/15" />
				<div
					className="absolute left-0 h-1.5 rounded bg-white/35"
					style={{ width: pct(clock.ready) }}
					title={converting ? `Convertido até ${formatClock(clock.ready)}` : undefined}
				/>
				<div className="absolute left-0 h-1.5 rounded bg-red-500" style={{ width: pct(clock.t) }} />
				<input
					type="range"
					aria-label="Posição"
					min={0}
					max={Math.max(1, Math.floor(total))}
					step={1}
					value={Math.floor(clock.t)}
					onChange={e => seekTo(Number(e.target.value))}
					className="absolute inset-0 w-full cursor-pointer opacity-0"
				/>
			</div>
			{converting && (
				<span className="shrink-0 text-xs text-white/60">
					convertido até {formatClock(clock.ready)}
				</span>
			)}
			<Button
				size="sm"
				variant="secondary"
				aria-label={clock.muted ? "Ligar som" : "Sem som"}
				onClick={() => {
					video.muted = !video.muted;
				}}
			>
				{clock.muted || clock.volume === 0 ? "🔇" : "🔊"}
			</Button>
			<input
				type="range"
				aria-label="Volume"
				min={0}
				max={1}
				step={0.05}
				value={clock.muted ? 0 : clock.volume}
				onChange={e => {
					video.volume = Number(e.target.value);
					video.muted = Number(e.target.value) === 0;
				}}
				className="w-20"
			/>
		</div>
	);
}
