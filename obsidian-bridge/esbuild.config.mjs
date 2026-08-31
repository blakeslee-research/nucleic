import { builtinModules } from "node:module";
import { copyFile, mkdir, readFile, writeFile } from "node:fs/promises";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import esbuild from "esbuild";

const projectDirectory = dirname(fileURLToPath(import.meta.url));
const outputDirectory = resolve(
  projectDirectory,
  "../Sources/NucleicApp/Resources/ObsidianBridge",
);

/**
 * The host refuses to talk to a bridge older than `ObsidianManager.minimumBridgeVersion`, and it
 * compares against the version the *manifest* advertises while every runtime reply carries
 * `BRIDGE_VERSION`. They drifted once already; fail the build rather than ship them disagreeing.
 */
const manifest = JSON.parse(await readFile(resolve(projectDirectory, "manifest.json"), "utf8"));
const protocolSource = await readFile(resolve(projectDirectory, "src/protocol.ts"), "utf8");
const declaredVersion = /BRIDGE_VERSION\s*=\s*"([^"]+)"/.exec(protocolSource)?.[1];
if (manifest.version !== declaredVersion) {
  throw new Error(
    `manifest.json version ${manifest.version} does not match BRIDGE_VERSION ${declaredVersion}`,
  );
}

/**
 * Emit the declared flag table so `ObsidianCoreTests.swift` can assert the flags the Swift manager
 * sends against the flags the bridge actually declares. `src/contract.ts` is pure data with only
 * type-only imports, so it bundles standalone and can be evaluated here without a temp file.
 */
const contractBundle = await esbuild.build({
  entryPoints: [resolve(projectDirectory, "src/contract.ts")],
  bundle: true,
  platform: "node",
  format: "cjs",
  target: "es2022",
  write: false,
  logLevel: "warning",
});
const contractText = contractBundle.outputFiles[0]?.text;
if (contractText === undefined) throw new Error("Could not bundle src/contract.ts");
const contractModule = { exports: {} };
new Function("module", "exports", contractText)(contractModule, contractModule.exports);
await mkdir(resolve(projectDirectory, "contract"), { recursive: true });
await writeFile(
  resolve(projectDirectory, "contract/verbs.json"),
  `${JSON.stringify(contractModule.exports.contractManifest(), null, 2)}\n`,
  "utf8",
);

await mkdir(outputDirectory, { recursive: true });
await Promise.all(
  ["manifest.json", "styles.css"].map((name) =>
    copyFile(resolve(projectDirectory, name), resolve(outputDirectory, name)),
  ),
);

await esbuild.build({
  entryPoints: [resolve(projectDirectory, "src/main.ts")],
  outfile: resolve(outputDirectory, "main.js"),
  bundle: true,
  platform: "node",
  format: "cjs",
  target: "es2022",
  sourcemap: false,
  minify: false,
  external: [
    "obsidian",
    "electron",
    ...builtinModules,
    ...builtinModules.map((name) => `node:${name}`),
  ],
  logLevel: "info",
});
