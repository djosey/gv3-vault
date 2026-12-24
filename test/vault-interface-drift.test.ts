import { expect } from "chai";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const repoRoot = join(dirname(fileURLToPath(import.meta.url)), "..");

describe("Vault interface drift", () => {
  it("documents reward and epoch hooks on IVault", () => {
    const src = readFileSync(join(repoRoot, "contracts/interfaces/IVault.sol"), "utf8");
    expect(src).to.include("function onRewardsReceived(uint256 epochId, uint256 amount) external;");
    expect(src).to.include("function onRewardsReceivedImmediate(uint256 epochId, uint256 amount) external;");
    expect(src).to.include("function onEpochClose(uint256 epochId) external;");
  });
});
