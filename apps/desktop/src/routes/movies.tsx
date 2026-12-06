import { Badge } from "@popcorntime/ui/components/badge";
import { Button, buttonVariants } from "@popcorntime/ui/components/button";
import { Dialog, DialogContent, DialogTitle } from "@popcorntime/ui/components/dialog";
import { Input } from "@popcorntime/ui/components/input";
import { cn } from "@popcorntime/ui/lib/utils";
import { openUrl } from "@tauri-apps/plugin-opener";
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import useInfiniteScroll from "react-infinite-scroll-hook";
import placeholderImg from "@/assets/placeholder.svg";
import { ContinueRow, WatchlistButton, WatchlistRow } from "@/components/library-rows";
import { Player, type PlayRequest } from "@/components/player";
import { Trailer } from "@/components/trailer";
import {
	formatClock,
	getProgress,
	movieKey,
	type ProgressEntry,
	resumePosition,
} from "@/lib/library";
import { type Candidate, pickBest, rankLive } from "@/lib/pick";
import { playSources } from "@/lib/play-sources";
import {
	type ExtraTorrent,
	extraSources,
	type FileHint,
	mergeYtsMovie,
	openMagnet,
	type TorrentHealth,
	torrentHealth,
	type YtsMovie,
	ytsListMovies,
	ytsMagnetUrl,
	ytsMovieDetails,
} from "@/tauri/yts";

// The YTS API silently ignores sort_by=seeds/peers (returns date_added order),
// so only sorts it really honours are offered.
const SORTS = [
	{ value: "download_count", label: "Popular", order: "desc" },
	{ value: "like_count", label: "Most liked", order: "desc" },
	{ value: "rating", label: "Rating", order: "desc" },
	{ value: "date_added", label: "Latest added", order: "desc" },
	{ value: "year", label: "Year", order: "desc" },
	{ value: "title", label: "Title A–Z", order: "asc" },
] as const;

const DEFAULT_SORT = "download_count";

// YTS `genre` values (verified against the live API), labelled in PT-PT.
const GENRES = [
	{ value: "", label: "Todos" },
	{ value: "action", label: "Ação" },
	{ value: "adventure", label: "Aventura" },
	{ value: "animation", label: "Animação" },
	{ value: "biography", label: "Biografia" },
	{ value: "comedy", label: "Comédia" },
	{ value: "crime", label: "Crime" },
	{ value: "documentary", label: "Documentário" },
	{ value: "drama", label: "Drama" },
	{ value: "family", label: "Família" },
	{ value: "fantasy", label: "Fantasia" },
	{ value: "sci-fi", label: "Ficção científica" },
	{ value: "film-noir", label: "Film-noir" },
	{ value: "war", label: "Guerra" },
	{ value: "history", label: "História" },
	{ value: "mystery", label: "Mistério" },
	{ value: "music", label: "Música" },
	{ value: "musical", label: "Musical" },
	{ value: "romance", label: "Romance" },
	{ value: "sport", label: "Desporto" },
	{ value: "thriller", label: "Suspense" },
	{ value: "horror", label: "Terror" },
	{ value: "western", label: "Western" },
] as const;
const orderFor = (sortBy: string) => SORTS.find(s => s.value === sortBy)?.order ?? "desc";

const QUALITIES = ["", "480p", "720p", "1080p", "1080p.x265", "2160p", "3D"] as const;

const PAGE_SIZE = 20;

/** Poster with fallback chain: medium → small → large → placeholder. */
function CoverImg({ movie }: { movie: YtsMovie }) {
	const candidates = [
		movie.medium_cover_image,
		movie.small_cover_image,
		movie.large_cover_image,
	].filter(Boolean);
	const [index, setIndex] = useState(0);
	const src = index < candidates.length ? candidates[index] : placeholderImg;

	return (
		<img
			src={src}
			alt={movie.title}
			loading="lazy"
			className="aspect-[2/3] w-full object-cover"
			onError={() => setIndex(i => i + 1)}
		/>
	);
}

type OnPlay = (magnet: string, title: string, hint?: FileHint) => void;

function TorrentRow({
	torrent,
	movieTitle,
	onPlay,
}: {
	torrent: YtsMovie["torrents"][number];
	movieTitle: string;
	onPlay: OnPlay;
}) {
	return (
		<div className="flex flex-wrap items-center gap-2 rounded-lg border p-2 text-sm">
			<Badge variant="secondary">{torrent.quality}</Badge>
			<span className="text-muted-foreground">{torrent.type}</span>
			<span>{torrent.size}</span>
			<span className="text-muted-foreground">
				{torrent.seeds} seeds / {torrent.peers} peers
			</span>
			<MagnetButtons hash={torrent.hash} name={movieTitle} onPlay={onPlay} />
		</div>
	);
}

function MagnetButtons({
	hash,
	name,
	onPlay,
	hint,
}: {
	hash: string;
	name: string;
	onPlay: OnPlay;
	hint?: FileHint;
}) {
	const [copied, setCopied] = useState(false);
	const [error, setError] = useState<string | null>(null);
	const copy = useCallback(async () => {
		try {
			await navigator.clipboard.writeText(await ytsMagnetUrl(hash, name));
			setCopied(true);
			setTimeout(() => setCopied(false), 2000);
		} catch {
			setError("Failed to build magnet link");
		}
	}, [hash, name]);
	const open = useCallback(async () => {
		try {
			await openMagnet(await ytsMagnetUrl(hash, name));
		} catch {
			setError("No torrent app handled the magnet link — copy it instead");
		}
	}, [hash, name]);
	const play = useCallback(async () => {
		try {
			onPlay(await ytsMagnetUrl(hash, name), name, hint);
		} catch {
			setError("Failed to build magnet link");
		}
	}, [hash, name, onPlay, hint]);
	return (
		<span className="ml-auto flex flex-wrap items-center gap-2">
			<Button size="sm" onClick={play}>
				▶ Play
			</Button>
			<Button size="sm" variant="outline" onClick={copy}>
				{copied ? "Copied!" : "Copy magnet"}
			</Button>
			<Button size="sm" variant="outline" onClick={open}>
				Torrent app
			</Button>
			{error && <span className="w-full text-xs text-red-500">{error}</span>}
		</span>
	);
}

/** Torrentio (multi-indexer) + The Pirate Bay + Kickass, deduped against the YTS list. */
export function ExtraSources({
	items,
	failed,
	knownHashes,
	onPlay,
	title = "Mais fontes (Torrentio · Pirate Bay · Kickass · Knaben · Torrentz)",
}: {
	items: ExtraTorrent[] | null;
	failed: boolean;
	knownHashes: string[];
	onPlay: OnPlay;
	title?: string;
}) {
	const [showAll, setShowAll] = useState(false);
	const known = useMemo(() => new Set(knownHashes.map(h => h.toLowerCase())), [knownHashes]);
	const fresh = (items ?? []).filter(t => !known.has(t.hash));
	const visible = showAll ? fresh : fresh.slice(0, 8);
	// what the trackers say right now for the rows on screen
	const [health, setHealth] = useState<Map<string, TorrentHealth>>(new Map());
	const visibleKey = visible.map(t => t.hash).join(",");
	useEffect(() => {
		if (!visibleKey) return;
		let cancelled = false;
		torrentHealth(visibleKey.split(","))
			.then(list => {
				if (cancelled) return;
				setHealth(prev => {
					const next = new Map(prev);
					for (const h of list ?? []) if (h.trackers > 0) next.set(h.hash.toLowerCase(), h);
					return next;
				});
			})
			.catch(() => {});
		return () => {
			cancelled = true;
		};
	}, [visibleKey]);

	return (
		<div className="flex flex-col gap-2">
			<span className="text-sm font-medium">{title}</span>
			{items === null && !failed && (
				<p className="text-muted-foreground text-sm">Searching other sources…</p>
			)}
			{failed && (
				<p className="text-muted-foreground text-sm">Other sources are unreachable right now.</p>
			)}
			{items !== null && fresh.length === 0 && (
				<p className="text-muted-foreground text-sm">No extra torrents found.</p>
			)}
			{visible.map(t => {
				const live = health.get(t.hash.toLowerCase());
				const dead = live !== undefined && live.seeds === 0;
				return (
					<div
						key={t.hash}
						data-testid={`source-${t.hash}`}
						className={`flex flex-wrap items-center gap-2 rounded-lg border p-2 text-sm ${dead ? "opacity-45" : ""}`}
					>
						{t.quality && <Badge variant="secondary">{t.quality}</Badge>}
						<span className="min-w-0 flex-1 truncate" title={t.file_name ?? t.title}>
							{t.file_name ?? t.title}
						</span>
						<span className="text-muted-foreground w-full text-xs">
							{t.source} · {t.size || "?"} ·{" "}
							{live ? (
								dead ? (
									<span title={`${live.leechers} a descarregar, ninguém com o ficheiro completo`}>
										⚪ sem seeds agora
									</span>
								) : (
									<span title="Perguntado aos trackers agora">
										🟢 {live.seeds} seeds agora · {live.leechers} a partilhar
									</span>
								)
							) : (
								`${t.seeds} seeds`
							)}
						</span>
						<MagnetButtons
							hash={t.hash}
							name={t.title}
							onPlay={onPlay}
							hint={{ file_idx: t.file_idx ?? null, file_name: t.file_name ?? null }}
						/>
					</div>
				);
			})}
			{fresh.length > visible.length && (
				<Button size="sm" variant="outline" onClick={() => setShowAll(true)}>
					Show all {fresh.length}
				</Button>
			)}
		</div>
	);
}

export function toCandidates(extra: ExtraTorrent[]): Candidate[] {
	return extra.map(t => ({
		hash: t.hash,
		title: t.title,
		quality: t.quality,
		seeds: t.seeds,
		size: t.size,
		source: t.source,
		fileIdx: t.file_idx,
		fileName: t.file_name,
	}));
}

function MovieDialog({ movie, onPlay }: { movie: YtsMovie; onPlay: (req: PlayRequest) => void }) {
	const [details, setDetails] = useState<YtsMovie | null>(null);
	const [extras, setExtras] = useState<ExtraTorrent[] | null>(null);
	const [extrasFailed, setExtrasFailed] = useState(false);
	const [autoError, setAutoError] = useState<string | null>(null);

	useEffect(() => {
		let cancelled = false;
		setDetails(null);
		ytsMovieDetails({ movieId: movie.id, withCast: true })
			.then(res => {
				if (!cancelled && res.status === "ok") setDetails(res.data.movie);
			})
			.catch(console.error);
		return () => {
			cancelled = true;
		};
	}, [movie.id]);

	const shown = useMemo(() => mergeYtsMovie(movie, details), [movie, details]);
	// Plot fallback chain: many fresh uploads ship an empty synopsis,
	// but description/summary usually carry the text.
	const plot = shown.synopsis || shown.description_full || shown.description_intro || shown.summary;
	const imdbUrl = shown.imdb_code ? `https://www.imdb.com/title/${shown.imdb_code}/` : null;
	const screenshots = [
		shown.medium_screenshot_image1,
		shown.medium_screenshot_image2,
		shown.medium_screenshot_image3,
	].filter(Boolean);
	const topCast = (shown.cast ?? []).slice(0, 6);
	const key = movieKey(shown.imdb_code);
	const progress = getProgress(key);
	const resumeAt = resumePosition(progress);
	const displayTitle = shown.title_long || shown.title;
	const playTorrent = useCallback<OnPlay>(
		(magnet, _title, hint) =>
			onPlay({
				key,
				kind: "movie",
				magnet,
				hint,
				title: displayTitle,
				imdbCode: shown.imdb_code,
				poster: shown.medium_cover_image || shown.small_cover_image,
				startAt: resumeAt,
			}),
		[
			onPlay,
			key,
			displayTitle,
			shown.imdb_code,
			shown.medium_cover_image,
			shown.small_cover_image,
			resumeAt,
		]
	);

	// extra sources load once per movie; the auto-play uses them too
	useEffect(() => {
		if (!movie.imdb_code) return;
		let cancelled = false;
		setExtras(null);
		setExtrasFailed(false);
		extraSources(movie.imdb_code, movie.title, movie.year)
			.then(res => {
				if (!cancelled) setExtras(res ?? []);
			})
			.catch(() => {
				if (!cancelled) setExtrasFailed(true);
			});
		return () => {
			cancelled = true;
		};
	}, [movie.imdb_code, movie.title, movie.year]);

	const candidates = useMemo(() => {
		const yts: Candidate[] = shown.torrents.map(t => ({
			hash: t.hash,
			title: `${shown.title} ${t.quality} ${t.type} x264`,
			quality: t.quality,
			seeds: t.seeds,
			size: t.size,
			source: "YTS",
		}));
		return [...yts, ...toCandidates(extras ?? [])];
	}, [shown.torrents, shown.title, extras]);

	// published seeds can be days old: re-rank with what the trackers say now
	const [liveRanked, setLiveRanked] = useState<Candidate[] | null>(null);
	useEffect(() => {
		let cancelled = false;
		setLiveRanked(null);
		if (extras === null || candidates.length === 0) return;
		rankLive(candidates, torrentHealth)
			.then(r => {
				if (!cancelled) setLiveRanked(r);
			})
			.catch(() => {});
		return () => {
			cancelled = true;
		};
	}, [candidates, extras]);
	const best = liveRanked ? (liveRanked[0] ?? null) : pickBest(candidates);

	const playBest = useCallback(async () => {
		setAutoError(null);
		const ranked = liveRanked ?? (await rankLive(candidates, torrentHealth));
		const [first, ...reserves] = await playSources(ranked);
		if (!first) {
			setAutoError("Ainda sem fontes com seeds — tenta daqui a pouco ou escolhe uma abaixo.");
			return;
		}
		onPlay({
			key,
			kind: "movie",
			magnet: first.magnet,
			hint: first.hint,
			sourceLabel: first.label,
			fallbacks: reserves,
			title: displayTitle,
			imdbCode: shown.imdb_code,
			poster: shown.medium_cover_image || shown.small_cover_image,
			startAt: resumeAt,
		});
	}, [
		liveRanked,
		candidates,
		onPlay,
		key,
		displayTitle,
		shown.imdb_code,
		shown.medium_cover_image,
		shown.small_cover_image,
		resumeAt,
	]);

	return (
		<>
			<DialogTitle className="sr-only">{shown.title_long || shown.title}</DialogTitle>
			{shown.background_image && (
				<img
					src={shown.background_image}
					alt=""
					className="-mx-6 -mt-6 mb-2 h-40 w-[calc(100%+3rem)] object-cover"
				/>
			)}
			<div className="flex flex-col gap-3">
				<div>
					<h2 className="text-xl font-semibold">{shown.title_long || shown.title}</h2>
					<p className="text-muted-foreground text-sm">
						{shown.year} · ⭐ {shown.rating} · {shown.runtime} min · {shown.mpa_rating}
					</p>
					<div className="mt-1 flex flex-wrap gap-1">
						{shown.genres.map(g => (
							<Badge key={g} variant="outline">
								{g}
							</Badge>
						))}
					</div>
				</div>
				<div className="flex flex-wrap items-center gap-2">
					<Button onClick={() => void playBest()} disabled={!best && extras === null}>
						{resumeAt > 0 ? `▶ Continuar (${formatClock(resumeAt)})` : "▶ Play"}
					</Button>
					{best && (
						<span className="text-muted-foreground text-xs" title={best.title}>
							melhor fonte: {best.quality || "?"} · {best.source} ·{" "}
							{best.live ? `🟢 ${best.seeds} seeds agora` : `${best.seeds} seeds`} ·{" "}
							{best.size || "?"}
						</span>
					)}
					<span className="ml-auto flex items-center gap-2">
						{shown.imdb_code && (
							<WatchlistButton
								item={{
									kind: "movie",
									imdb: shown.imdb_code,
									title: shown.title,
									poster: shown.medium_cover_image || shown.small_cover_image,
									year: String(shown.year),
								}}
							/>
						)}
						<Trailer youtubeId={shown.yt_trailer_code} />
					</span>
				</div>
				{autoError && <p className="text-sm text-red-500">{autoError}</p>}
				{plot && <p className="text-sm">{plot}</p>}
				<div className="flex flex-wrap items-center gap-x-3 gap-y-1 text-sm">
					<span title="IMDb rating">⭐ {shown.rating}</span>
					{imdbUrl && (
						<button
							type="button"
							className="text-blue-500 underline"
							onClick={() => void openUrl(imdbUrl)}
						>
							IMDb: {shown.imdb_code}
						</button>
					)}
					{shown.like_count > 0 && <span>👍 {shown.like_count.toLocaleString()}</span>}
					{shown.download_count > 0 && <span>⬇ {shown.download_count.toLocaleString()}</span>}
				</div>
				{screenshots.length > 0 && (
					<div className="flex gap-2 overflow-x-auto">
						{screenshots.map(src => (
							<img
								key={src}
								src={src}
								alt=""
								loading="lazy"
								className="h-24 rounded-lg object-cover"
								onError={e => {
									(e.target as HTMLImageElement).style.display = "none";
								}}
							/>
						))}
					</div>
				)}
				{topCast.length > 0 && (
					<div className="flex flex-col gap-1">
						<span className="text-sm font-medium">Cast</span>
						<div className="flex gap-3 overflow-x-auto">
							{topCast.map(c => (
								<div
									key={`${c.name}-${c.character_name}`}
									className="flex w-20 shrink-0 flex-col items-center gap-1 text-center"
								>
									{c.url_small_image ? (
										<img
											src={c.url_small_image}
											alt={c.name}
											loading="lazy"
											className="h-20 w-20 rounded-full object-cover"
											onError={e => {
												(e.target as HTMLImageElement).style.display = "none";
											}}
										/>
									) : (
										<div className="bg-muted flex h-20 w-20 items-center justify-center rounded-full text-lg">
											{c.name.charAt(0)}
										</div>
									)}
									<span className="text-xs font-medium">{c.name}</span>
									{c.character_name && (
										<span className="text-muted-foreground text-[11px]">{c.character_name}</span>
									)}
								</div>
							))}
						</div>
					</div>
				)}
				<div className="flex flex-col gap-2">
					{shown.torrents.map(t => (
						<TorrentRow
							key={t.hash}
							torrent={t}
							movieTitle={shown.title_long || shown.title}
							onPlay={playTorrent}
						/>
					))}
					{shown.torrents.length === 0 && (
						<p className="text-muted-foreground text-sm">No torrents listed for this movie.</p>
					)}
				</div>
				{shown.imdb_code && (
					<ExtraSources
						items={extras}
						failed={extrasFailed}
						knownHashes={shown.torrents.map(t => t.hash)}
						onPlay={playTorrent}
					/>
				)}
			</div>
		</>
	);
}

export function MoviesRoute() {
	const [query, setQuery] = useState("");
	const [sortBy, setSortBy] = useState<string>(DEFAULT_SORT);
	const [quality, setQuality] = useState<string>("");
	const [movies, setMovies] = useState<YtsMovie[]>([]);
	const [movieCount, setMovieCount] = useState(0);
	const [page, setPage] = useState(1);
	const [isLoading, setIsLoading] = useState(false);
	const [error, setError] = useState<string | null>(null);
	const [selected, setSelected] = useState<YtsMovie | null>(null);
	const [playing, setPlaying] = useState<{ req: PlayRequest; movie: YtsMovie | null } | null>(null);
	// Filters actually applied to the accumulated list (set on Search).
	const [applied, setApplied] = useState({
		query: "",
		sortBy: DEFAULT_SORT,
		quality: "",
		genre: "",
	});
	const requestId = useRef(0);

	const loadPage = useCallback(
		async (pageNumber: number, filters: typeof applied, append: boolean) => {
			const id = ++requestId.current;
			setIsLoading(true);
			setError(null);
			try {
				const res = await ytsListMovies({
					limit: PAGE_SIZE,
					page: pageNumber,
					queryTerm: filters.query || undefined,
					sortBy: filters.sortBy,
					orderBy: orderFor(filters.sortBy),
					quality: filters.quality || undefined,
					genre: filters.genre || undefined,
				});
				if (id !== requestId.current) return;
				if (res.status !== "ok") throw new Error(res.status_message);
				setMovies(prev =>
					append ? [...prev, ...(res.data.movies ?? [])] : (res.data.movies ?? [])
				);
				setMovieCount(res.data.movie_count ?? 0);
				setPage(res.data.page_number || pageNumber);
			} catch (e) {
				if (id !== requestId.current) return;
				setError(e instanceof Error ? e.message : "Failed to load movies");
			} finally {
				if (id === requestId.current) setIsLoading(false);
			}
		},
		[]
	);

	// Fresh search whenever applied filters change.
	useEffect(() => {
		setSelected(null);
		void loadPage(1, applied, false);
	}, [applied, loadPage]);

	const hasNextPage = movies.length < movieCount;

	const resume = useCallback((p: ProgressEntry) => {
		setPlaying({
			movie: null,
			req: {
				key: p.key,
				kind: "movie",
				magnet: p.magnet,
				hint: p.hint,
				title: p.title,
				imdbCode: p.imdb,
				poster: p.poster,
				startAt: resumePosition(p),
			},
		});
	}, []);

	const openSaved = useCallback(async (imdb: string) => {
		try {
			const res = await ytsListMovies({ limit: 1, queryTerm: imdb });
			const found = res.data.movies?.[0];
			if (found) setSelected(found);
			else setError("Esse filme já não está no YTS.");
		} catch (e) {
			setError(e instanceof Error ? e.message : "Failed to load movie");
		}
	}, []);

	const onLoadMore = useCallback(() => {
		if (!isLoading && hasNextPage) {
			void loadPage(page + 1, applied, true);
		}
	}, [isLoading, hasNextPage, loadPage, page, applied]);

	const [sentryRef] = useInfiniteScroll({
		loading: isLoading,
		hasNextPage,
		onLoadMore,
		rootMargin: "0px 0px 500px 0px",
	});

	return (
		<div className="flex flex-col gap-4 p-4">
			<div className="flex flex-wrap items-center gap-2">
				<h1 className="mr-auto text-2xl font-semibold">Filmes</h1>
				<span className="text-muted-foreground text-sm">
					{movieCount > 0
						? `${movies.length.toLocaleString()} / ${movieCount.toLocaleString()} movies`
						: "no account needed"}
				</span>
			</div>

			<ContinueRow kind="movie" onResume={resume} />
			<WatchlistRow kind="movie" onOpen={w => void openSaved(w.imdb)} />

			<form
				className="flex flex-wrap gap-2"
				onSubmit={e => {
					e.preventDefault();
					setApplied(a => ({ ...a, query, sortBy, quality }));
				}}
			>
				<Input
					className="max-w-xs"
					placeholder="Search title, actor, director, IMDb id…"
					value={query}
					onChange={e => setQuery(e.target.value)}
				/>
				<select
					className={cn(buttonVariants({ variant: "outline", size: "default" }), "cursor-pointer")}
					value={sortBy}
					onChange={e => {
						setSortBy(e.target.value);
						setApplied(a => ({ ...a, query, sortBy: e.target.value, quality }));
					}}
					aria-label="Sort by"
				>
					{SORTS.map(s => (
						<option key={s.value} value={s.value}>
							{s.label}
						</option>
					))}
				</select>
				<select
					className={cn(buttonVariants({ variant: "outline", size: "default" }), "cursor-pointer")}
					value={quality}
					onChange={e => {
						setQuality(e.target.value);
						setApplied(a => ({ ...a, query, sortBy, quality: e.target.value }));
					}}
					aria-label="Quality"
				>
					{QUALITIES.map(q => (
						<option key={q} value={q}>
							{q || "All qualities"}
						</option>
					))}
				</select>
				<Button type="submit" disabled={isLoading}>
					{isLoading ? "Loading…" : "Search"}
				</Button>
			</form>

			<fieldset className="m-0 flex flex-wrap gap-2 border-0 p-0" aria-label="Genres">
				{GENRES.map(g => (
					<Button
						key={g.value || "all"}
						type="button"
						size="sm"
						variant={applied.genre === g.value ? "default" : "outline"}
						aria-pressed={applied.genre === g.value}
						onClick={() => setApplied(a => ({ ...a, genre: g.value }))}
					>
						{g.label}
					</Button>
				))}
			</fieldset>

			{error && <p className="text-sm text-red-500">{error}</p>}

			<div className="grid grid-cols-2 gap-4 sm:grid-cols-3 md:grid-cols-4 lg:grid-cols-5">
				{movies.map(m => (
					<button
						key={m.id}
						type="button"
						onClick={() => setSelected(prev => (prev?.id === m.id ? null : m))}
						className="group flex flex-col overflow-hidden rounded-xl border text-left transition hover:ring-2 hover:ring-accent"
					>
						<CoverImg movie={m} />
						<div className="flex flex-col gap-1 p-2">
							<span className="truncate text-sm font-medium">{m.title}</span>
							<span className="text-muted-foreground text-xs">
								{m.year} · ⭐ {m.rating}
							</span>
						</div>
					</button>
				))}
			</div>

			{movies.length === 0 && !isLoading && !error && (
				<p className="text-muted-foreground text-sm">No movies found.</p>
			)}

			{/* Infinite-scroll sentinel: appends the next page as it nears the viewport. */}
			{(hasNextPage || isLoading) && (
				<div ref={sentryRef} className="flex justify-center py-4">
					<span className="text-muted-foreground text-sm">
						{isLoading ? "Loading more…" : "Scroll for more"}
					</span>
				</div>
			)}

			{/* Suspended window: one click opens, clicking the same cover (or X/backdrop) closes. */}
			<Dialog
				open={selected !== null}
				onOpenChange={open => {
					if (!open) setSelected(null);
				}}
			>
				<DialogContent className="max-h-[85vh] grid-cols-[minmax(0,1fr)] overflow-x-hidden overflow-y-auto sm:max-w-2xl">
					{selected && (
						<MovieDialog
							key={selected.id}
							movie={selected}
							onPlay={req => {
								setPlaying({ req, movie: selected });
								setSelected(null);
							}}
						/>
					)}
				</DialogContent>
			</Dialog>
			{playing && (
				<Player
					request={playing.req}
					onClose={() => {
						// back to the movie window the user came from
						if (playing.movie) setSelected(playing.movie);
						setPlaying(null);
					}}
				/>
			)}
		</div>
	);
}
