import { invoke } from "@tauri-apps/api/core";

/**
 * macOS 27 ignores Tauri's own window drag. On a left press over a
 * `data-tauri-drag-region`, ask the app to follow the mouse itself
 * (`window_drag`; a no-op on systems where the normal drag works).
 */
export function onDragRegionPress(e: MouseEvent) {
	if (e.button !== 0 || e.detail !== 1) return;
	const t = e.target;
	if (!(t instanceof Element) || !t.hasAttribute("data-tauri-drag-region")) return;
	void invoke("window_drag").catch(() => {});
}

export function installWindowDrag(): () => void {
	document.addEventListener("mousedown", onDragRegionPress, true);
	return () => document.removeEventListener("mousedown", onDragRegionPress, true);
}
