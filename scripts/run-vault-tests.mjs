#!/usr/bin/env node
import { spawnSync } from "node:child_process";
import { readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const pkgRoot = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const repoRoot = path.join(pkgRoot, "../..");
const testFiles = readdirSync(path.join(pkgRoot, "test"))
  .filter((f) => f.endsWith(".test.ts"))
  .sort();

if (testFiles.length === 0) {
  console.error("No vault package tests found");
  process.exit(1);
}

const args = [
  "hardhat",
  "test",
  "--config",
  "packages/contracts-vault/hardhat.test.config.mjs",
  "--no-compile",
  ...testFiles.map((f) => path.join("packages/contracts-vault/test", f)),
];

const result = spawnSync("npx", args, { cwd: repoRoot, stdio: "inherit", shell: false });
process.exit(result.status ?? 1);
