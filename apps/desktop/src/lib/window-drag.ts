import { invoke } from "@tauri-apps/api/core";

/**
 * macOS 27 ignores Tauri's own window drag. On a left press over a
 * `data-pt-drag-region` the app follows the mouse itself (`window_drag`; on
 * older macOS it runs the normal drag). Our own attribute keeps Tauri's drag
 * script from moving the window at the same time.
 */
export function onDragRegionPress(e: MouseEvent) {
	if (e.button !== 0 || e.detail !== 1) return;
	const t = e.target;
	if (!(t instanceof Element) || !t.hasAttribute("data-pt-drag-region")) return;
	void invoke("window_drag").catch(() => {});
}

export function installWindowDrag(): () => void {
	document.addEventListener("mousedown", onDragRegionPress, true);
	return () => document.removeEventListener("mousedown", onDragRegionPress, true);
}
