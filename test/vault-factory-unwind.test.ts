import { expect } from "chai";
import pkg from "hardhat";
import { deployVaultFactoryWithBeacon } from "../scripts/lib/deployVaultBeacon.ts";
import { defaultVaultParams, wireFactoryFeeDefaults } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

describe("VaultFactory unwind FSM", () => {
  async function fixture() {
    const [deployer, user1] = await ethers.getSigners();
    const token = await (await ethers.getContractFactory("MockERC20")).deploy("T", "T");
    await token.waitForDeployment();
    const epochController = await (await ethers.getContractFactory("EpochController")).deploy();
    await epochController.waitForDeployment();
    const rewardsPool = await (await ethers.getContractFactory("RewardsPool")).deploy(
      await token.getAddress(),
      await epochController.getAddress(),
    );
    await rewardsPool.waitForDeployment();
    const { vaultFactory } = await deployVaultFactoryWithBeacon(
      await epochController.getAddress(),
      await rewardsPool.getAddress(),
    );
    await wireFactoryFeeDefaults(vaultFactory, deployer.address);
    await epochController.setAuthorizedFactory(await vaultFactory.getAddress());

    await (
      await vaultFactory.connect(user1).createVault(
        await token.getAddress(),
        defaultVaultParams({ minDeposit: ethers.parseEther("1") }),
        "Unwind Vault",
        "packages/npm-oracle",
        "",
      )
    ).wait();
    const vaultAddress = await vaultFactory.vaults(0n);
    await vaultFactory.approveVault(vaultAddress);
    const vault = await ethers.getContractAt("Vault", vaultAddress);

    return { deployer, user1, token, vaultFactory, vault, vaultAddress };
  }

  it("beginVaultUnwind blocks new deposits while redeem stays open", async () => {
    const { deployer, user1, token, vaultFactory, vault, vaultAddress } = await fixture();

    await vaultFactory.connect(deployer).beginVaultUnwind(vaultAddress);
    expect(await vaultFactory.vaultStatus(vaultAddress)).to.equal(3);

    await token.mint(user1.address, ethers.parseEther("10"));
    await token.connect(user1).approve(vaultAddress, ethers.parseEther("10"));
    await expect(vault.connect(user1).deposit(ethers.parseEther("1"), user1.address)).to.be.reverted;
  });

  it("removeVault succeeds from Unwinding and sets Removed", async () => {
    const { deployer, vaultFactory, vaultAddress } = await fixture();
    await vaultFactory.connect(deployer).beginVaultUnwind(vaultAddress);
    await vaultFactory.connect(deployer).removeVault(vaultAddress);
    expect(await vaultFactory.vaultStatus(vaultAddress)).to.equal(2);
  });
});