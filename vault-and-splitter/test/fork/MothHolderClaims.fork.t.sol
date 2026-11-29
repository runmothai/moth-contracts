// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {RobinhoodFork, IERC20Like} from "./RobinhoodFork.sol";
import {MothHolderClaims} from "../../src/MothHolderClaims.sol";

/// The vault's owner-only withdraw, the one call the daily batch makes on it.
interface IVaultWithdraw {
    function withdraw(address asset, address to, uint256 amount) external returns (uint256 sent);
}

/// The claims contract against the live chain: real USDG, and the live vault funding it through the owner's own
/// `withdraw`, as the owner's daily batch does. Without FORK_URL each test returns early.
contract MothHolderClaimsForkTest is RobinhoodFork {
    IVaultWithdraw internal vault = IVaultWithdraw(MOTH_VAULT);
    MothHolderClaims internal claims;
    string internal json;
    bytes32 internal root;
    uint256 internal total;

    function setUp() public override {
        super.setUp();
        json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/holder-claims-vector.json"));
        root = vm.parseJsonBytes32(json, ".root");
        total = vm.parseJsonUint(json, ".cumulativeTotal");
        if (!forked) return;
        claims = new MothHolderClaims(USDG, VAULT_OWNER);
        // At an old fork block the vault may hold less than the vector's total; top it up so the batch can run.
        if (IERC20Like(USDG).balanceOf(MOTH_VAULT) < total) fund(USDG, MOTH_VAULT, total);
    }

    function usdgOf(address who) internal view returns (uint256) {
        return IERC20Like(USDG).balanceOf(who);
    }

    /// The batch: the owner moves the total from the vault and posts the root; then every wallet claims.
    function test_vaultFundsTheBatchAndEveryWalletClaims() public {
        if (!forked) return;
        uint256 vaultBefore = usdgOf(MOTH_VAULT);
        vm.startPrank(VAULT_OWNER);
        vault.withdraw(USDG, address(claims), total);
        claims.setRoot(root, total);
        vm.stopPrank();
        assertEq(usdgOf(MOTH_VAULT), vaultBefore - total, "the vault paid the batch");
        assertEq(usdgOf(address(claims)), total, "the claims contract holds it");

        for (uint256 i = 0; i < 3; i++) {
            string memory k = string.concat(".entries[", vm.toString(i), "]");
            address wallet = vm.parseJsonAddress(json, string.concat(k, ".wallet"));
            uint256 amount = vm.parseJsonUint(json, string.concat(k, ".cumulative"));
            bytes32[] memory proof = vm.parseJsonBytes32Array(json, string.concat(k, ".proof"));
            uint256 before = usdgOf(wallet);
            vm.prank(wallet);
            assertEq(claims.claim(amount, proof), amount, "paid");
            assertEq(usdgOf(wallet) - before, amount, "real USDG arrived in the wallet");
        }
        assertEq(usdgOf(address(claims)), 0, "nothing left");
        assertEq(claims.totalClaimed(), total, "totalClaimed");
    }

    /// A batch the vault did not fund cannot post its root.
    function test_unfundedBatchCannotPostItsRoot() public {
        if (!forked) return;
        vm.startPrank(VAULT_OWNER);
        vault.withdraw(USDG, address(claims), total - 1);
        vm.expectRevert(MothHolderClaims.Underfunded.selector);
        claims.setRoot(root, total);
        vm.stopPrank();
    }
}
