// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {MothHolderClaims} from "../src/MothHolderClaims.sol";
import {MockERC20} from "./utils/Mocks.sol";
import {Test} from "./utils/Test.sol";

/// A token that calls back into the claims contract while it pays out, to prove a claim cannot be re-entered.
contract ReentrantUsdg {
    mapping(address => uint256) public balanceOf;
    MothHolderClaims public target;
    uint256 public cumulative;
    bytes32[] public proof;
    bytes public reentryError;
    bool private _armed;

    function mint(address to, uint256 amount) external {
        balanceOf[to] += amount;
    }

    function arm(MothHolderClaims target_, uint256 cumulative_, bytes32[] calldata proof_) external {
        target = target_;
        cumulative = cumulative_;
        proof = proof_;
        _armed = true;
    }

    function transfer(address to, uint256 amount) external returns (bool) {
        balanceOf[msg.sender] -= amount;
        balanceOf[to] += amount;
        if (_armed) {
            _armed = false;
            (bool ok, bytes memory err) =
                address(target).call(abi.encodeCall(MothHolderClaims.claim, (cumulative, proof)));
            if (!ok) reentryError = err;
        }
        return true;
    }
}

contract MothHolderClaimsTest is Test {
    address constant OWNER = address(0x0E1);
    address constant NEW_OWNER = address(0x0E2);
    address constant STRANGER = address(0xBAD);
    address constant SINK = address(0x51);

    MockERC20 usdg;
    MothHolderClaims claims;
    string json;

    address a;
    address b;
    address c;
    uint256 amountA;
    uint256 amountB;
    uint256 amountC;
    bytes32 root;
    uint256 total;

    event RootSet(bytes32 indexed root, uint256 cumulativeTotal, uint256 nonce);
    event Claimed(address indexed wallet, uint256 amount, uint256 cumulative);
    event Swept(address indexed to, uint256 amount);

    function setUp() public {
        usdg = new MockERC20(6);
        claims = new MothHolderClaims(address(usdg), OWNER);
        json = vm.readFile(string.concat(vm.projectRoot(), "/test/fixtures/holder-claims-vector.json"));
        a = vm.parseJsonAddress(json, ".entries[0].wallet");
        b = vm.parseJsonAddress(json, ".entries[1].wallet");
        c = vm.parseJsonAddress(json, ".entries[2].wallet");
        amountA = vm.parseJsonUint(json, ".entries[0].cumulative");
        amountB = vm.parseJsonUint(json, ".entries[1].cumulative");
        amountC = vm.parseJsonUint(json, ".entries[2].cumulative");
        root = vm.parseJsonBytes32(json, ".root");
        total = vm.parseJsonUint(json, ".cumulativeTotal");
    }

    // ---------------------------------------------------------------- helpers

    function _leaf(address wallet, uint256 cumulative) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(wallet, cumulative))));
    }

    function _node(bytes32 x, bytes32 y) internal pure returns (bytes32) {
        return x < y ? keccak256(abi.encodePacked(x, y)) : keccak256(abi.encodePacked(y, x));
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory) {
        return vm.parseJsonBytes32Array(json, string.concat(".entries[", vm.toString(i), "].proof"));
    }

    /// Funds the contract with exactly the vector's total and posts the vector's root.
    function _postVector() internal {
        usdg.mint(address(claims), total);
        vm.prank(OWNER);
        claims.setRoot(root, total);
    }

    // ---------------------------------------------------------------- the plan's tests

    function test_claimPaysCumulativeOnce() public {
        _postVector();
        vm.expectEmit(true, false, false, true, address(claims));
        emit Claimed(a, amountA, amountA);
        vm.prank(a);
        uint256 paid = claims.claim(amountA, _proof(0));
        assertEq(paid, amountA, "paid");
        assertEq(usdg.balanceOf(a), amountA, "A's USDG");
        assertEq(claims.claimed(a), amountA, "claimed(A)");
        assertEq(claims.totalClaimed(), amountA, "totalClaimed");

        bytes32[] memory proofA = _proof(0);
        vm.prank(a);
        vm.expectRevert(MothHolderClaims.NothingToClaim.selector);
        claims.claim(amountA, proofA);
    }

    function test_raisedRootPaysOnlyTheDifference() public {
        _postVector();
        vm.prank(a);
        claims.claim(amountA, _proof(0));
        assertEq(amountA, 5e6, "the vector's A starts at 5 USDG");

        // The next batch moves A to 12 USDG and keeps B (a two-leaf tree), and is funded with the 7 USDG it adds.
        bytes32 leafA = _leaf(a, 12e6);
        bytes32 leafB = _leaf(b, amountB);
        usdg.mint(address(claims), 7e6);
        vm.prank(OWNER);
        claims.setRoot(_node(leafA, leafB), total + 7e6);

        bytes32[] memory proofA = new bytes32[](1);
        proofA[0] = leafB;
        vm.prank(a);
        uint256 paid = claims.claim(12e6, proofA);
        assertEq(paid, 7e6, "paid only the difference");
        assertEq(usdg.balanceOf(a), 12e6, "A holds its cumulative");
        assertEq(claims.claimed(a), 12e6, "claimed(A)");
    }

    function test_rejectsAnotherWalletsProof() public {
        _postVector();
        bytes32[] memory proofA = _proof(0);
        vm.prank(b);
        vm.expectRevert(MothHolderClaims.BadProof.selector);
        claims.claim(amountA, proofA);
        // Nor can B claim more than its own leaf says.
        bytes32[] memory proofB = _proof(1);
        vm.prank(b);
        vm.expectRevert(MothHolderClaims.BadProof.selector);
        claims.claim(amountB + 1, proofB);
    }

    function test_setRootRefusesUnderfunded() public {
        usdg.mint(address(claims), total - 1);
        vm.prank(OWNER);
        vm.expectRevert(MothHolderClaims.Underfunded.selector);
        claims.setRoot(root, total);

        // What was already claimed counts as covered: after A claims, a total that grows by the USDG added is fine.
        usdg.mint(address(claims), 1);
        vm.prank(OWNER);
        claims.setRoot(root, total);
        vm.prank(a);
        claims.claim(amountA, _proof(0));
        usdg.mint(address(claims), 3e6);
        vm.prank(OWNER);
        claims.setRoot(root, total + 3e6);
        vm.prank(OWNER);
        vm.expectRevert(MothHolderClaims.Underfunded.selector);
        claims.setRoot(root, total + 3e6 + 1);
    }

    function test_setRootRefusesTotalGoingDown() public {
        _postVector();
        vm.prank(OWNER);
        vm.expectRevert(MothHolderClaims.TotalWentDown.selector);
        claims.setRoot(root, total - 1);
    }

    function test_sweepOnlyTheSurplus() public {
        _postVector();
        usdg.mint(address(claims), 10e6); // 10 USDG above what the root owes
        vm.prank(OWNER);
        vm.expectRevert(MothHolderClaims.Underfunded.selector);
        claims.sweep(SINK, 10e6 + 1);

        vm.expectEmit(true, false, false, true, address(claims));
        emit Swept(SINK, 10e6);
        vm.prank(OWNER);
        claims.sweep(SINK, 10e6);
        assertEq(usdg.balanceOf(SINK), 10e6, "swept");

        // A claim lowers what is owed and the USDG held together, so the surplus stays zero.
        vm.prank(a);
        claims.claim(amountA, _proof(0));
        vm.prank(OWNER);
        vm.expectRevert(MothHolderClaims.Underfunded.selector);
        claims.sweep(SINK, 1);
    }

    function test_ownerOnlyAndPause() public {
        usdg.mint(address(claims), total);
        vm.prank(STRANGER);
        vm.expectRevert(MothHolderClaims.NotOwner.selector);
        claims.setRoot(root, total);
        vm.prank(STRANGER);
        vm.expectRevert(MothHolderClaims.NotOwner.selector);
        claims.sweep(SINK, 1);
        vm.prank(STRANGER);
        vm.expectRevert(MothHolderClaims.NotOwner.selector);
        claims.setPaused(true);

        vm.prank(OWNER);
        claims.setRoot(root, total);
        vm.prank(OWNER);
        claims.setPaused(true);
        bytes32[] memory proofA = _proof(0);
        vm.prank(a);
        vm.expectRevert(MothHolderClaims.Paused.selector);
        claims.claim(amountA, proofA);

        vm.prank(OWNER);
        claims.setPaused(false);
        vm.prank(a);
        claims.claim(amountA, proofA);
        assertEq(usdg.balanceOf(a), amountA, "claims again once unpaused");
    }

    function test_vectorRootMatches() public {
        // The contract's own hashing reproduces the vector's leaves.
        for (uint256 i = 0; i < 3; i++) {
            string memory k = string.concat(".entries[", vm.toString(i), "]");
            address w = vm.parseJsonAddress(json, string.concat(k, ".wallet"));
            uint256 amt = vm.parseJsonUint(json, string.concat(k, ".cumulative"));
            assertEq(claims.leaf(w, amt), vm.parseJsonBytes32(json, string.concat(k, ".leaf")), "leaf");
        }
        _postVector();
        assertEq(claims.root(), root, "root");
        assertEq(claims.cumulativeTotal(), total, "cumulativeTotal");
        vm.prank(a);
        claims.claim(amountA, _proof(0));
        vm.prank(b);
        claims.claim(amountB, _proof(1));
        vm.prank(c);
        claims.claim(amountC, _proof(2));
        assertEq(usdg.balanceOf(address(claims)), 0, "every wallet paid, nothing left");
        assertEq(claims.totalClaimed(), total, "totalClaimed");
    }

    /// The wide tree carries an odd node up on two levels, so a layout mistake in a tree builder shows here.
    function test_wideVectorRootMatches() public {
        bytes32 wideRoot = vm.parseJsonBytes32(json, ".wide.root");
        uint256 wideTotal;
        for (uint256 i = 0; i < 5; i++) {
            wideTotal += vm.parseJsonUint(json, string.concat(".wide.entries[", vm.toString(i), "].cumulative"));
        }
        usdg.mint(address(claims), wideTotal);
        vm.prank(OWNER);
        claims.setRoot(wideRoot, wideTotal);
        for (uint256 i = 0; i < 5; i++) {
            string memory k = string.concat(".wide.entries[", vm.toString(i), "]");
            address w = vm.parseJsonAddress(json, string.concat(k, ".wallet"));
            uint256 amt = vm.parseJsonUint(json, string.concat(k, ".cumulative"));
            bytes32[] memory p = vm.parseJsonBytes32Array(json, string.concat(k, ".proof"));
            vm.prank(w);
            assertEq(claims.claim(amt, p), amt, "wide claim");
        }
        assertEq(usdg.balanceOf(address(claims)), 0, "every wide wallet paid");
    }

    // ---------------------------------------------------------------- the rest of the contract

    function test_constructorRefusesZeroAddresses() public {
        vm.expectRevert(MothHolderClaims.ZeroAddress.selector);
        new MothHolderClaims(address(0), OWNER);
        vm.expectRevert(MothHolderClaims.ZeroAddress.selector);
        new MothHolderClaims(address(usdg), address(0));
        assertEq(claims.owner(), OWNER, "owner");
        assertEq(address(claims.usdg()), address(usdg), "usdg");
    }

    function test_setRootEmitsACountingNonce() public {
        usdg.mint(address(claims), total);
        vm.expectEmit(true, false, false, true, address(claims));
        emit RootSet(root, total, 1);
        vm.prank(OWNER);
        claims.setRoot(root, total);
        vm.expectEmit(true, false, false, true, address(claims));
        emit RootSet(root, total, 2);
        vm.prank(OWNER);
        claims.setRoot(root, total);
        assertEq(claims.nonce(), 2, "nonce");
    }

    /// A root whose leaves add up to more than the total it was posted with cannot pay past that total, so one
    /// wallet's claim never takes what the root owes another.
    function test_claimNeverPaysPastTheRootsTotal() public {
        usdg.mint(address(claims), 100e6);
        bytes32 leafA = _leaf(a, 60e6);
        bytes32 leafB = _leaf(b, 60e6);
        vm.prank(OWNER);
        claims.setRoot(_node(leafA, leafB), 100e6); // a faulty batch: the leaves sum to 120
        bytes32[] memory p = new bytes32[](1);
        p[0] = leafB;
        vm.prank(a);
        claims.claim(60e6, p);
        p[0] = leafA;
        vm.prank(b);
        vm.expectRevert(MothHolderClaims.Underfunded.selector);
        claims.claim(60e6, p);
    }

    function test_claimCannotBeReentered() public {
        ReentrantUsdg evil = new ReentrantUsdg();
        MothHolderClaims c2 = new MothHolderClaims(address(evil), OWNER);
        // A one-leaf tree for the token contract itself, so its re-entrant call would pass the proof check.
        bytes32[] memory none = new bytes32[](0);
        evil.mint(address(c2), 20e6);
        vm.prank(OWNER);
        c2.setRoot(_leaf(address(evil), 10e6), 10e6);
        evil.arm(c2, 10e6, none);
        vm.prank(address(evil));
        c2.claim(10e6, none);
        assertEq(bytes4(evil.reentryError()), MothHolderClaims.Reentrancy.selector, "re-entry refused");
        assertEq(c2.totalClaimed(), 10e6, "paid once");
    }

    function test_claimWorksWithATokenThatReturnsNothing() public {
        usdg.setReturnsNothing(true);
        _postVector();
        vm.prank(a);
        claims.claim(amountA, _proof(0));
        assertEq(usdg.balanceOf(a), amountA, "paid");
    }

    function test_sweepRefusesZeroAddress() public {
        usdg.mint(address(claims), 1e6);
        vm.prank(OWNER);
        vm.expectRevert(MothHolderClaims.ZeroAddress.selector);
        claims.sweep(address(0), 1e6);
    }

    function test_twoStepOwnership() public {
        vm.prank(OWNER);
        claims.transferOwnership(NEW_OWNER);
        assertEq(claims.owner(), OWNER, "still the old owner");
        vm.prank(STRANGER);
        vm.expectRevert(MothHolderClaims.NotOwner.selector);
        claims.acceptOwnership();
        vm.prank(NEW_OWNER);
        claims.acceptOwnership();
        assertEq(claims.owner(), NEW_OWNER, "new owner");
        assertEq(claims.pendingOwner(), address(0), "pending cleared");
        vm.prank(OWNER);
        vm.expectRevert(MothHolderClaims.NotOwner.selector);
        claims.setPaused(true);
    }
}
