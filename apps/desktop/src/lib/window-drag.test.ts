import { clearMocks, mockIPC } from "@tauri-apps/api/mocks";
import { afterEach, expect, it } from "vitest";
import { installWindowDrag } from "@/lib/window-drag";

afterEach(() => clearMocks());

it("asks the app to follow a press on a drag region, and only there", async () => {
	const calls: string[] = [];
	mockIPC(cmd => {
		calls.push(cmd);
		return null;
	});
	const region = document.createElement("div");
	region.setAttribute("data-pt-drag-region", "");
	const button = document.createElement("button");
	// a toolbar: drag on its background and its title, never on its buttons
	const bar = document.createElement("div");
	bar.setAttribute("data-pt-drag-region", "");
	const title = document.createElement("span");
	const close = document.createElement("button");
	bar.append(title, close);
	document.body.append(region, button, bar);
	const off = installWindowDrag();

	region.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 }));
	button.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 }));
	region.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 2, detail: 1 }));
	region.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 2 }));
	await Promise.resolve();
	expect(calls).toEqual(["window_drag"]);

	title.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 }));
	close.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 }));
	await Promise.resolve();
	expect(calls).toEqual(["window_drag", "window_drag"]);

	off();
	region.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 }));
	await Promise.resolve();
	expect(calls).toEqual(["window_drag", "window_drag"]);
	bar.remove();
	region.remove();
	button.remove();
});
