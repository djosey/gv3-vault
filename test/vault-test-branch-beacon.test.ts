import { expect } from "chai";
import pkg from "hardhat";
import { deployCustodyVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

describe("Test-branch vault proxies", () => {
  it("creates beacon-proxy vaults rather than clone implementations", async () => {
    const [deployer] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const { vaultFactory, vaultBeacon } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);

    await vaultFactory.createCustodyVault(
      await token.getAddress(),
      defaultVaultParams({ minDeposit: ethers.parseEther("1") }),
      "Beacon Branch Vault",
      "packages/npm-oracle",
      "",
    );

    const vaultAddress = await vaultFactory.vaults(0n);
    const vaultCode = await ethers.provider.getCode(vaultAddress);
    const implementation = await vaultBeacon.implementation();
    const implementationCode = await ethers.provider.getCode(implementation);

    expect(await vaultFactory.vaultBeacon()).to.equal(await vaultBeacon.getAddress());
    expect(implementation).to.not.equal(vaultAddress);
    expect((vaultCode.length - 2) / 2).to.be.lessThan(1024);
    expect((implementationCode.length - 2) / 2).to.be.greaterThan(10_000);
    expect(vaultCode).to.not.equal(implementationCode);
  });
});
