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
	region.setAttribute("data-tauri-drag-region", "");
	const button = document.createElement("button");
	document.body.append(region, button);
	const off = installWindowDrag();

	region.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 }));
	button.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 }));
	region.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 2, detail: 1 }));
	region.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 2 }));
	await Promise.resolve();
	expect(calls).toEqual(["window_drag"]);

	off();
	region.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0, detail: 1 }));
	await Promise.resolve();
	expect(calls).toEqual(["window_drag"]);
	region.remove();
	button.remove();
});
