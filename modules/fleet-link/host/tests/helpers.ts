import { mkdtemp, realpath, rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import type { TestContext } from "node:test";

export async function temporary(t: TestContext) {
  const directory = await realpath(await mkdtemp(join(process.platform === "win32" ? process.env.TEMP! : "/tmp", "olh-")));
  t.after(() => rm(directory, { recursive: true, force: true }));
  return directory;
}

export async function mockBinary(directory: string, name: string, script: string) {
  const binary = join(directory, name);
  await writeFile(binary, "#!/usr/bin/env node\n" + script, { mode: 0o700 });
  return binary;
}

export function ndjson(rows: unknown[]) { return rows.map(row => JSON.stringify(row)).join("\n") + "\n"; }

export function thread(id: string, cwd = "/work", updatedAt = 1) {
  return { id, name: id, preview: id, workspace: cwd, cwd, updatedAt, createdAt: 1,
    status: { type: "idle" }, archived: false, turns: [], harnessId: "codex", harnessKind: "codex" as const,
    harnessName: "Codex", readOnly: false };
}

