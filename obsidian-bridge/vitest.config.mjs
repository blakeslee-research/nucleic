import { fileURLToPath } from "node:url";
import { defineConfig } from "vitest/config";

export default defineConfig({
  server: { host: "127.0.0.1" },
  resolve: {
    alias: {
      // The `obsidian` package ships types only (`"main": ""`), so modules importing runtime
      // values from it are unloadable under vitest without a stand-in. esbuild keeps `obsidian`
      // external, so this alias never reaches the shipped bundle.
      obsidian: fileURLToPath(new URL("./src/testing/obsidian-stub.ts", import.meta.url)),
    },
  },
  test: {
    environment: "node",
    pool: "forks",
    api: { host: "127.0.0.1" },
  },
});
