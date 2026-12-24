import { expect } from "chai";
import pkg from "hardhat";
import { deployCustodyVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

describe("VaultFactory custody create", () => {
  it("creates a custody-only vault that can deposit and redeem with no epoch modules", async () => {
    const [deployer, user] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");
    await token.waitForDeployment();

    const { vaultFactory } = await deployCustodyVaultFactoryWithBeacon(deployer.address);
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);

    const params = defaultVaultParams({ minDeposit: ethers.parseEther("1") });
    const tx = await vaultFactory.createCustodyVault(
      await token.getAddress(),
      params,
      "Custody Factory Vault",
      "packages/npm-oracle",
      "",
    );
    await tx.wait();

    const vaultAddress = await vaultFactory.vaults(0n);
    await vaultFactory.approveVault(vaultAddress);
    const vault = await ethers.getContractAt("Vault", vaultAddress);

    expect(await vault.epochController()).to.equal(ethers.ZeroAddress);
    expect(await vault.rewardsPool()).to.equal(ethers.ZeroAddress);

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(vaultAddress, depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);

    const shares = await vault.balanceOf(user.address);
    expect(shares).to.be.gt(0n);
    await vault.connect(user).redeem(shares, user.address, user.address);
    expect(await vault.balanceOf(user.address)).to.equal(0n);
    expect(await token.balanceOf(user.address)).to.equal(depositAmount);
  });
});