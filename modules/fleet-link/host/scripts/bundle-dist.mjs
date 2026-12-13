#!/usr/bin/env node
import { spawnSync } from "node:child_process";
import { chmod, copyFile, mkdir, mkdtemp, readFile, rm, stat, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { build } from "esbuild";

const hostRoot = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const bundleRoot = join(hostRoot, "bundle");
const bundleDist = join(bundleRoot, "dist");
const bundleVendor = join(bundleRoot, "vendor", "dsh-remote");

await rm(bundleRoot, { recursive: true, force: true });
await mkdir(bundleDist, { recursive: true });
await mkdir(bundleVendor, { recursive: true });

const cjsRequireBanner = [
  'import { createRequire as __oplCreateRequire } from "node:module";',
  "const require = __oplCreateRequire(import.meta.url);",
].join(" ");

await build({
  absWorkingDir: hostRoot,
  entryPoints: [
    join(hostRoot, "src", "cli.ts"),
    join(hostRoot, "src", "control.ts"),
    join(hostRoot, "src", "embedded.ts"),
  ],
  outdir: bundleDist,
  bundle: true,
  splitting: true,
  platform: "node",
  format: "esm",
  target: "node24",
  minify: true,
  keepNames: true,
  legalComments: "none",
  banner: { js: cjsRequireBanner },
  external: ["bufferutil", "utf-8-validate", "@roamhq/wrtc"],
});

// Ensure cli.js starts cleanly with a single shebang on line 1 and executable permissions.
const cliOut = join(bundleDist, "cli.js");
const rawCli = await readFile(cliOut, "utf8");
const strippedCli = rawCli.replace(/^(?:#![^\n]*\n)+/, "").replace(/\n# !\/usr\/bin\/env node\n/g, "\n").replace(/\n#!\/usr\/bin\/env node\n/g, "\n");
await writeFile(cliOut, `#!/usr/bin/env node\n${strippedCli}`, "utf8");
await chmod(cliOut, 0o755);

// Copy TypeScript declaration entrypoints for embedded consumers if present.
for (const dtsName of ["embedded.d.ts", "control.d.ts"]) {
  const srcDts = join(hostRoot, "dist", dtsName);
  const exists = await stat(srcDts).then(s => s.isFile()).catch(() => false);
  if (exists) await copyFile(srcDts, join(bundleDist, dtsName));
}

// Self-contain vendor/dsh-remote/*.mjs so zod & @deepseek-ai/dsh-client-connection require zero node_modules at runtime.
for (const vendorFile of ["host.mjs", "loopback.mjs", "rtc.mjs"]) {
  const sourceText = await readFile(join(hostRoot, "vendor", "dsh-remote", vendorFile), "utf8");
  const definesRequire = /\bconst\s+require\s*=/.test(sourceText);
  await build({
    absWorkingDir: hostRoot,
    entryPoints: [join(hostRoot, "vendor", "dsh-remote", vendorFile)],
    outfile: join(bundleVendor, vendorFile),
    bundle: true,
    platform: "node",
    format: "esm",
    target: "node24",
    minify: true,
    legalComments: "none",
    ...(definesRequire ? {} : { banner: { js: cjsRequireBanner } }),
    external: ["@roamhq/wrtc", "bufferutil", "utf-8-validate"],
  });
}

for (const metaFile of ["LICENSE", "provenance.json"]) {
  const srcMeta = join(hostRoot, "vendor", "dsh-remote", metaFile);
  const exists = await stat(srcMeta).then(s => s.isFile()).catch(() => false);
  if (exists) await copyFile(srcMeta, join(bundleVendor, metaFile));
}

const pkg = JSON.parse(await readFile(join(hostRoot, "package.json"), "utf8"));
const runtimePkg = {
  name: pkg.name,
  version: pkg.version,
  type: "module",
  license: pkg.license,
  engines: pkg.engines,
  bin: pkg.bin,
  exports: pkg.exports,
};
await writeFile(join(bundleRoot, "package.json"), `${JSON.stringify(runtimePkg, null, 2)}\n`, "utf8");

// Isolated zero-node_modules verification outside the repository tree.
const { cp } = await import("node:fs/promises");
const isolatedParent = await mkdtemp(join(tmpdir(), "opl-link-bundle-verify-"));
const isolatedBundle = join(isolatedParent, "link-host");
try {
  await cp(bundleRoot, isolatedBundle, { recursive: true });

  const helpRun = spawnSync(process.execPath, [join(isolatedBundle, "dist", "cli.js"), "--help"], {
    cwd: isolatedParent,
    encoding: "utf8",
    timeout: 10_000,
  });
  if (helpRun.status !== 0 || !helpRun.stdout.includes("Usage: opl-link-host")) {
    throw new Error(`Isolated cli.js --help failed (status=${helpRun.status}): ${helpRun.stderr || helpRun.stdout}`);
  }

  for (const rel of [
    "dist/control.js",
    "dist/embedded.js",
    "vendor/dsh-remote/host.mjs",
    "vendor/dsh-remote/loopback.mjs",
    "vendor/dsh-remote/rtc.mjs",
  ]) {
    const mod = await import(pathToFileURL(join(isolatedBundle, rel)).href);
    if (rel.endsWith("rtc.mjs")) {
      const factory = await mod.loadWeriftFactory({ routeTargets: [] });
      if (typeof factory?.create !== "function") {
        throw new Error("Bundled rtc.mjs loadWeriftFactory() did not return a valid WebRTC factory");
      }
    }
  }
} finally {
  await rm(isolatedParent, { recursive: true, force: true });
}

console.log(`Self-contained opl-link-host bundle verified at ${bundleRoot}`);
