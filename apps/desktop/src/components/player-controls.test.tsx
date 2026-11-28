import { act, fireEvent, render, screen } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";
import { Controls } from "@/components/player-controls";

/** A <video> whose state we control, like WebKit during a live remux. */
function fakeVideo(opts: { currentTime: number; seekableEnd: number; duration: number }) {
	const v = document.createElement("video");
	let t = opts.currentTime;
	Object.defineProperty(v, "currentTime", {
		get: () => t,
		set: x => {
			t = x;
		},
		configurable: true,
	});
	Object.defineProperty(v, "duration", { get: () => opts.duration, configurable: true });
	const range = (end: number) => ({ length: 1, start: () => 0, end: () => end });
	Object.defineProperty(v, "seekable", { get: () => range(opts.seekableEnd), configurable: true });
	Object.defineProperty(v, "buffered", { get: () => range(opts.seekableEnd), configurable: true });
	Object.defineProperty(v, "paused", { get: () => true, configurable: true });
	return v;
}

describe("Controls", () => {
	it("shows the real length while WebKit thinks the remux is live, and seeks only into what is converted", async () => {
		// 26:00 into a 48:54 episode, 31:00 converted, duration = Infinity (live)
		const v = fakeVideo({ currentTime: 1560, seekableEnd: 1860, duration: Infinity });
		const note = vi.fn();
		const r = render(
			<Controls video={v} duration={2934.5} offset={0} hidden={false} onSeekNote={note} />
		);
		await act(async () => {});
		expect(screen.getByTestId("clock")).toHaveTextContent("26:00 / 48:54");
		expect(screen.getByText("convertido até 31:00")).toBeInTheDocument();

		// try to jump to 45:00: clamped just before the converted end
		fireEvent.change(screen.getByLabelText("Posição"), { target: { value: "2700" } });
		expect(v.currentTime).toBe(1858);
		expect(note).toHaveBeenLastCalledWith("Ainda a converter — por agora só até 31:00");

		// a jump inside the converted part is exact
		fireEvent.change(screen.getByLabelText("Posição"), { target: { value: "600" } });
		expect(v.currentTime).toBe(600);
		expect(note).toHaveBeenLastCalledWith(null);
		r.unmount();
	});

	it("adds the resume offset of a remux that started mid-film", async () => {
		// remux started at 10:00 (offset), stream time 5:00 → film 15:00
		const v = fakeVideo({ currentTime: 300, seekableEnd: 2400, duration: 2400 });
		const r = render(<Controls video={v} duration={3000} offset={600} hidden={false} />);
		await act(async () => {});
		expect(screen.getByTestId("clock")).toHaveTextContent("15:00 / 50:00");
		fireEvent.change(screen.getByLabelText("Posição"), { target: { value: "1200" } });
		expect(v.currentTime).toBe(600); // film 20:00 = stream 10:00
		r.unmount();
	});

	it("limits rewinding to what the remux still keeps", async () => {
		const v = fakeVideo({ currentTime: 1800, seekableEnd: 2400, duration: Infinity });
		const note = vi.fn();
		const r = render(
			<Controls
				video={v}
				duration={2934}
				offset={0}
				hidden={false}
				onSeekNote={note}
				rewindWindow={280}
			/>
		);
		await act(async () => {});
		fireEvent.change(screen.getByLabelText("Posição"), { target: { value: "60" } });
		expect(v.currentTime).toBe(1520); // 30:00 − 4:40
		expect(note).toHaveBeenLastCalledWith(
			"Só dá para recuar até 25:20 (a conversão guarda os últimos 5 min)"
		);
		r.unmount();
	});
});
