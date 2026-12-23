import { StrictMode } from "react";
import { createRoot, hydrateRoot } from "react-dom/client";
import { App } from "./App";
import "./styles/site.css";

const root = document.getElementById("root")!;
const app = (
  <StrictMode>
    <App />
  </StrictMode>
);
// the page is already painted from static HTML, so let the browser finish painting before React takes over
const start = () => (root.hasChildNodes() ? hydrateRoot(root, app) : createRoot(root).render(app));
if ("requestIdleCallback" in window) requestIdleCallback(start, { timeout: 2000 });
else setTimeout(start, 1);
