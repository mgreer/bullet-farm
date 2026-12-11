/// <reference types="vitest/config" />
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { defineConfig, type Plugin } from "vite";
import react from "@vitejs/plugin-react";

// The icons live once, in images/ at the repo root (the installer exports that folder next to scripts/). The build copies
// the ones the page uses into assets/, the only folder the Python server serves besides index.html, and adds their
// <link> tags (the set images/favicons/README.txt lists, with /assets/ in front).
const ICONS = ["favicon.ico", "favicon.svg", "favicon-16x16.png", "favicon-32x32.png", "apple-touch-icon.png", "site.webmanifest",
  "android-chrome-192x192.png", "android-chrome-512x512.png"];
const icons = (): Plugin => ({
  name: "bullet-farm-icons",
  generateBundle() {
    for (const f of ICONS) this.emitFile({ type: "asset", fileName: `assets/${f}`, source: readFileSync(resolve(__dirname, "../../../images/favicons", f)) });
  },
  transformIndexHtml: () => [
    { tag: "link", attrs: { rel: "icon", href: "/assets/favicon.ico", sizes: "48x48" }, injectTo: "head" },
    { tag: "link", attrs: { rel: "icon", href: "/assets/favicon.svg", type: "image/svg+xml" }, injectTo: "head" },
    { tag: "link", attrs: { rel: "icon", href: "/assets/favicon-32x32.png", type: "image/png", sizes: "32x32" }, injectTo: "head" },
    { tag: "link", attrs: { rel: "icon", href: "/assets/favicon-16x16.png", type: "image/png", sizes: "16x16" }, injectTo: "head" },
    { tag: "link", attrs: { rel: "apple-touch-icon", href: "/assets/apple-touch-icon.png" }, injectTo: "head" },
    { tag: "link", attrs: { rel: "manifest", href: "/assets/site.webmanifest" }, injectTo: "head" },
  ],
});

// The build goes to scripts/dashboard/dist, which the Python server serves (nothing else is served).
// The dev server (port 5181) proxies the API and the socket to a running dashboard.
const target = "http://127.0.0.1:27272";
export default defineConfig({
  plugins: [react(), icons()],
  build: { outDir: "../dist", emptyOutDir: true, assetsInlineLimit: 0, modulePreload: { polyfill: false }, chunkSizeWarningLimit: 1200 },
  server: { proxy: { "/api": target, "/ws": { target, ws: true } } },
  test: { environment: "jsdom", globals: true, setupFiles: ["./src/test-setup.ts"], css: false },
});
