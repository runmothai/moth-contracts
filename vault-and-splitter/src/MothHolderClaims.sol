// SPDX-License-Identifier: MIT
pragma solidity 0.8.35;

import {IERC20Minimal} from "./interfaces/IERC20Minimal.sol";

/// @title MothHolderClaims
/// @notice Pays out the Moth balance people chose to withdraw as USDG. Each person claims for themselves, from their
/// own wallet, with a Merkle proof; nobody else can move their money (founder, 2026-11-28).
/// @dev The owner's daily batch funds this contract from the vault and posts a root over leaves of
/// `(wallet, cumulativeMicros)`: everything that wallet has ever been granted, so a later root keeps every earlier
/// amount and `claim` pays only what is new. Leaf: `keccak256(bytes.concat(keccak256(abi.encode(wallet,
/// cumulative))))`, OpenZeppelin's standard leaf. Node: the sorted pair `keccak256(abi.encodePacked(min, max))`.
/// The contract never promises more than it holds: a root's total may not exceed the USDG held plus the USDG
/// already claimed, and the owner can sweep only the USDG above what the current root still owes. It holds USDG
/// only. Not upgradeable.
contract MothHolderClaims {
    /// @notice USDG, 6 decimals, so one unit is one micro-dollar.
    IERC20Minimal public immutable usdg;

    address public owner;
    address public pendingOwner;
    bool public paused;

    /// @notice The current root, the cumulative total it was posted with, and how many roots have been posted.
    bytes32 public root;
    uint256 public cumulativeTotal;
    uint256 public nonce;

    /// @notice What each wallet has been paid in all, and what every wallet has been paid together.
    mapping(address => uint256) public claimed;
    uint256 public totalClaimed;

    uint256 private _locked = 1;

    event RootSet(bytes32 indexed root, uint256 cumulativeTotal, uint256 nonce);
    event Claimed(address indexed wallet, uint256 amount, uint256 cumulative);
    event Swept(address indexed to, uint256 amount);
    event PausedChanged(bool paused);
    event OwnershipTransferStarted(address indexed previousOwner, address indexed newOwner);
    event OwnershipTransferred(address indexed previousOwner, address indexed newOwner);

    error NotOwner();
    error Paused();
    error BadProof();
    error NothingToClaim();
    error Underfunded();
    error TotalWentDown();
    error ZeroAddress();
    error Reentrancy();
    error TransferFailed();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    modifier nonReentrant() {
        if (_locked != 1) revert Reentrancy();
        _locked = 2;
        _;
        _locked = 1;
    }

    /// @param usdg_ USDG on Robinhood Chain.
    /// @param owner_ The owner wallet, the one that signs the daily batch.
    constructor(address usdg_, address owner_) {
        if (usdg_ == address(0) || owner_ == address(0)) revert ZeroAddress();
        usdg = IERC20Minimal(usdg_);
        owner = owner_;
        emit OwnershipTransferred(address(0), owner_);
    }

    // ---------------------------------------------------------------- holders

    /// @notice Pays the caller what their leaf grants beyond what they were already paid. Only the wallet in the
    /// leaf can claim it, and the USDG goes to that wallet.
    /// @param cumulative Everything the caller's wallet has been granted, as the current root's leaf says.
    /// @param proof The leaf's sibling hashes, from the leaf up.
    function claim(uint256 cumulative, bytes32[] calldata proof) external nonReentrant returns (uint256 paid) {
        if (paused) revert Paused();
        if (!_verify(proof, leaf(msg.sender, cumulative))) revert BadProof();
        uint256 before = claimed[msg.sender];
        if (cumulative <= before) revert NothingToClaim();
        paid = cumulative - before;
        // A faulty root whose leaves add up to more than its total still cannot pay past that total.
        if (totalClaimed + paid > cumulativeTotal) revert Underfunded();
        claimed[msg.sender] = cumulative;
        totalClaimed += paid;
        _transfer(msg.sender, paid);
        emit Claimed(msg.sender, paid, cumulative);
    }

    // ---------------------------------------------------------------- owner

    /// @notice Posts the batch's root. `cumulativeTotal_` is the sum of every leaf: it never goes down, and it
    /// may not exceed the USDG held plus the USDG already claimed, so the contract can always pay every leaf.
    function setRoot(bytes32 root_, uint256 cumulativeTotal_) external onlyOwner {
        if (cumulativeTotal_ < cumulativeTotal) revert TotalWentDown();
        if (cumulativeTotal_ > usdg.balanceOf(address(this)) + totalClaimed) revert Underfunded();
        root = root_;
        cumulativeTotal = cumulativeTotal_;
        uint256 n = ++nonce;
        emit RootSet(root_, cumulativeTotal_, n);
    }

    /// @notice Sends `amount` USDG to `to`, only from the USDG above what the current root still owes.
    function sweep(address to, uint256 amount) external onlyOwner nonReentrant {
        if (to == address(0)) revert ZeroAddress();
        uint256 owed = cumulativeTotal - totalClaimed;
        if (usdg.balanceOf(address(this)) < owed + amount) revert Underfunded();
        _transfer(to, amount);
        emit Swept(to, amount);
    }

    /// @notice Stops claims. Posting roots and sweeping the surplus still work.
    function setPaused(bool paused_) external onlyOwner {
        paused = paused_;
        emit PausedChanged(paused_);
    }

    /// @notice Starts a two-step transfer. The new owner must call `acceptOwnership`; zero cancels.
    function transferOwnership(address newOwner) external onlyOwner {
        pendingOwner = newOwner;
        emit OwnershipTransferStarted(owner, newOwner);
    }

    function acceptOwnership() external {
        if (msg.sender != pendingOwner) revert NotOwner();
        emit OwnershipTransferred(owner, msg.sender);
        owner = msg.sender;
        pendingOwner = address(0);
    }

    // ---------------------------------------------------------------- views

    /// @notice The leaf for `wallet` and its cumulative amount, as the API and the Console build it.
    function leaf(address wallet, uint256 cumulative) public pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(wallet, cumulative))));
    }

    // ---------------------------------------------------------------- internal

    function _verify(bytes32[] calldata proof, bytes32 node) private view returns (bool) {
        for (uint256 i = 0; i < proof.length; i++) {
            bytes32 sibling = proof[i];
            node = node < sibling
                ? keccak256(abi.encodePacked(node, sibling))
                : keccak256(abi.encodePacked(sibling, node));
        }
        return node == root;
    }

    /// @dev A low-level call, so a token that returns nothing from `transfer` works too.
    function _transfer(address to, uint256 amount) private {
        (bool ok, bytes memory data) = address(usdg).call(abi.encodeCall(IERC20Minimal.transfer, (to, amount)));
        if (!ok || (data.length != 0 && !abi.decode(data, (bool)))) revert TransferFailed();
    }
}
