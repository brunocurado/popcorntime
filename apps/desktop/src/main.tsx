import ReactDOM from "react-dom/client";
import { App } from "@/app";
import { installWindowDrag } from "@/lib/window-drag";

// macOS 27: the app moves the window itself (see lib/window-drag.ts)
installWindowDrag();

ReactDOM.createRoot(document.getElementById("root") as HTMLElement).render(<App />);
