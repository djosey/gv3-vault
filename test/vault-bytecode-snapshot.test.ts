import { expect } from "chai";
import { createHash } from "node:crypto";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = join(dirname(fileURLToPath(import.meta.url)), "..");

const ARTIFACTS: Record<string, string> = {
  Vault: "artifacts/contracts/Vault.sol/Vault.json",
  VaultSleeveModule: "artifacts/contracts/VaultSleeveModule.sol/VaultSleeveModule.json",
  VaultFactory: "artifacts/contracts/VaultFactory.sol/VaultFactory.json",
  VaultBeacon: "artifacts/contracts/VaultBeacon.sol/VaultBeacon.json",
  VaultLogic: "artifacts/contracts/libraries/VaultLogic.sol/VaultLogic.json",
  VaultSleeveLogic: "artifacts/contracts/libraries/VaultSleeveLogic.sol/VaultSleeveLogic.json",
  VaultFeeLogic: "artifacts/contracts/libraries/VaultFeeLogic.sol/VaultFeeLogic.json",
};

function snapshotRows(): Array<{ name: string; bytes: number; hash: string }> {
  const markdown = readFileSync(join(repoRoot, "audit/DEPLOYMENT_SNAPSHOT.md"), "utf8");
  const rows: Array<{ name: string; bytes: number; hash: string }> = [];
  for (const line of markdown.split("\n")) {
    const match = line.match(/^\| `([^`]+)` \| (\d+) \| `([0-9a-f]{64})` \|$/);
    if (!match) continue;
    rows.push({ name: match[1], bytes: Number(match[2]), hash: match[3] });
  }
  return rows;
}

describe("Vault bytecode snapshot", () => {
  it("matches the frozen local audit artifacts", () => {
    const rows = snapshotRows();
    expect(rows.map((row) => row.name)).to.deep.equal(Object.keys(ARTIFACTS));

    for (const row of rows) {
      const artifact = JSON.parse(readFileSync(join(repoRoot, ARTIFACTS[row.name]), "utf8")) as {
        deployedBytecode: string;
      };
      const bytecode = artifact.deployedBytecode;
      const bytes = (bytecode.length - 2) / 2;
      const hash = createHash("sha256").update(bytecode).digest("hex");
      expect(bytes, `${row.name} byte length`).to.equal(row.bytes);
      expect(hash, `${row.name} deployedBytecode hash`).to.equal(row.hash);
    }
  });
});
