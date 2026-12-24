#!/usr/bin/env node
/** Merge VaultSleeveModule ABI entrypoints into Vault.json for Hardhat/ethers tests. */
import { readFileSync, writeFileSync, existsSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const artifactsRoot = process.env.VAULT_ARTIFACTS_ROOT ?? path.join(root, "artifacts", "contracts");

function abiEntryKey(entry) {
  if (entry.type === "function") {
    const inputs = entry.inputs.map((i) => i.type).join(",");
    return `function:${entry.name}(${inputs})`;
  }
  if (entry.type === "event") {
    const inputs = entry.inputs.map((i) => i.type).join(",");
    return `event:${entry.name}(${inputs})`;
  }
  if (entry.type === "error") {
    const inputs = entry.inputs.map((i) => i.type).join(",");
    return `error:${entry.name}(${inputs})`;
  }
  return `${entry.type}:${entry.name ?? ""}`;
}

const vaultPath = path.join(artifactsRoot, "Vault.sol", "Vault.json");
const modulePath = path.join(artifactsRoot, "VaultSleeveModule.sol", "VaultSleeveModule.json");
if (!existsSync(vaultPath) || !existsSync(modulePath)) {
  console.error("Vault or VaultSleeveModule artifact missing; run compile first");
  process.exit(1);
}

const vault = JSON.parse(readFileSync(vaultPath, "utf8"));
const module = JSON.parse(readFileSync(modulePath, "utf8"));
const keys = new Set(vault.abi.map(abiEntryKey));

for (const entry of module.abi) {
  if (entry.type === "constructor") continue;
  const key = abiEntryKey(entry);
  if (keys.has(key)) continue;
  vault.abi.push(entry);
  keys.add(key);
}

writeFileSync(vaultPath, `${JSON.stringify(vault, null, 2)}\n`);
console.log("Merged VaultSleeveModule ABI into Vault.json");