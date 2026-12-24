import { expect } from "chai";
import pkg from "hardhat";
import { time } from "@nomicfoundation/hardhat-network-helpers";
import { assertAccountingInvariant, deployVaultClone } from "../scripts/test-helpers.ts";

const { ethers } = pkg;

const EPOCH_SECONDS = 7 * 24 * 60 * 60;

describe("Vault pool and reserve consistency", () => {
  it("keeps vault token balance consistent with rewardsReserve after a received streaming reward", async () => {
    const [deployer, user] = await ethers.getSigners();

    const MockERC20 = await ethers.getContractFactory("MockERC20");
    const token = await MockERC20.deploy("GV3 Test Token", "GV3T");

    const EpochController = await ethers.getContractFactory("EpochController");
    const epochController = await EpochController.deploy();

    const RewardsPool = await ethers.getContractFactory("RewardsPool");
    const rewardsPool = await RewardsPool.deploy(await token.getAddress(), await epochController.getAddress());

    const vault = await deployVaultClone(
      deployer,
      await token.getAddress(),
      await epochController.getAddress(),
      await rewardsPool.getAddress(),
      {
        minDeposit: ethers.parseEther("1"),
        entryManagerBps: 0,
        exitVaultBps: 0,
        injectionManagerBps: 0,
        managementManagerBps: 0,
      },
      "Consistency Vault",
      "CSV",
    );

    const start = (await ethers.provider.getBlock("latest"))!.timestamp + 1;
    await epochController.initializeWithPendingEpoch(start, start + EPOCH_SECONDS);
    await epochController.activatePendingEpoch();

    const depositAmount = ethers.parseEther("100");
    await token.mint(user.address, depositAmount);
    await token.connect(user).approve(await vault.getAddress(), depositAmount);
    await vault.connect(user).deposit(depositAmount, user.address);

    await time.increase(EPOCH_SECONDS + 1);
    await epochController.closeEpoch();

    const vaultAddress = await vault.getAddress();
    const reward = ethers.parseEther("25");
    await token.mint(vaultAddress, reward);

    const rewardsPoolAddress = await rewardsPool.getAddress();
    await ethers.provider.send("hardhat_impersonateAccount", [rewardsPoolAddress]);
    await ethers.provider.send("hardhat_setBalance", [
      rewardsPoolAddress,
      ethers.toQuantity(ethers.parseEther("1")),
    ]);
    const poolSigner = await ethers.getSigner(rewardsPoolAddress);
    const vaultFromPool = await ethers.getContractAt("Vault", vaultAddress, poolSigner);
    await vaultFromPool.onRewardsReceived(1, reward);
    await ethers.provider.send("hardhat_stopImpersonatingAccount", [rewardsPoolAddress]);

    expect(await token.balanceOf(vaultAddress)).to.equal(depositAmount + reward);
    expect(await vault.rewardsReserve()).to.equal(reward);
    await assertAccountingInvariant(vault, "after received streaming reward");
  });
});
