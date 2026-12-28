// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {MerkleProof} from "@openzeppelin/contracts/utils/cryptography/MerkleProof.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";

/// @title TimeLockMerkleDropBase
/// @notice Strict time-locked Merkle claim vault. Non-token, non-pausable, non-upgradeable, no fees.
/// @dev The window, root and owner are fixed at construction. The concrete deployed contract is
///      `TimeLockMerkleDropH10`, which fixes them to Hour 10's constants and takes no arguments.
abstract contract TimeLockMerkleDropBase is ReentrancyGuard {
    struct ClaimRecord {
        address claimant;
        uint64 claimedAt;
        bytes32 leaf;
    }

    /// @notice The hour of the 24-hour series this drop belongs to.
    uint8 public immutable DROP_HOUR;
    /// @notice First second (inclusive) at which claims are accepted.
    uint64 public immutable UNLOCK_AT;
    /// @notice First second (exclusive end) at which claims are refused and sweeping is allowed.
    uint64 public immutable EXPIRES_AT;
    /// @notice Merkle root every claimed leaf must prove against.
    bytes32 public immutable MERKLE_ROOT;
    /// @notice The only account allowed to sweep native ETH after expiry.
    address private immutable _OWNER;

    /// @dev Packed claimed bitmap: bit (index % 256) of word (index / 256).
    mapping(uint256 => uint256) private _claimedBitmap;
    mapping(uint256 => ClaimRecord) private _records;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );
    event Swept(address indexed to, uint256 amount);
    event Received(address indexed from, uint256 amount);

    error NotYetUnlocked();
    error DropExpired();
    error AlreadyClaimed();
    error InvalidProof();
    error NotExpired();
    error NotOwner();
    error ZeroRecipient();
    error SelfRecipient();
    error SweepFailed();

    /// @dev Never reads block.timestamp, so construction can never revert on time.
    constructor(uint8 dropHour, uint64 unlockAt, uint64 expiresAt, bytes32 merkleRoot, address owner_) {
        DROP_HOUR = dropHour;
        UNLOCK_AT = unlockAt;
        EXPIRES_AT = expiresAt;
        MERKLE_ROOT = merkleRoot;
        _OWNER = owner_;
    }

    /// @notice Accepts optional native ETH; it can only leave through `sweepAfterExpiry`.
    receive() external payable {
        emit Received(msg.sender, msg.value);
    }

    // ------------------------------------------------------------------ views

    function symbol() external pure virtual returns (string memory);

    /// @notice This contract is not a token; it has no supply.
    function totalSupply() external pure returns (uint256) {
        return 0;
    }

    function owner() public view returns (address) {
        return _OWNER;
    }

    function isWindowOpen() public view returns (bool) {
        return block.timestamp >= UNLOCK_AT && block.timestamp < EXPIRES_AT;
    }

    function isClaimed(uint256 index) public view returns (bool) {
        uint256 word = _claimedBitmap[index / 256];
        uint256 mask = uint256(1) << (index % 256);
        return word & mask == mask;
    }

    function claimRecord(uint256 index) external view returns (address claimant, bytes32 leaf, uint64 claimedAt) {
        ClaimRecord storage r = _records[index];
        return (r.claimant, r.leaf, r.claimedAt);
    }

    function verifyLeaf(bytes32 leaf, bytes32[] calldata proof) public view returns (bool) {
        return MerkleProof.verify(proof, MERKLE_ROOT, leaf);
    }

    /// @notice The only leaf `account` may claim `index` with: the OpenZeppelin StandardMerkleTree
    ///         leaf of the values `(uint256 index, address account)`,
    ///         `keccak256(bytes.concat(keccak256(abi.encode(index, account))))`.
    /// @dev The double hash keeps a leaf from ever equalling a 64-byte interior node or the root.
    function leafFor(uint256 index, address account) public pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    // ---------------------------------------------------------------- actions

    /// @notice Claim `index` with `leaf` proven against MERKLE_ROOT, strictly inside the window.
    function claim(uint256 index, bytes32 leaf, bytes32[] calldata proof) external {
        if (block.timestamp < UNLOCK_AT) revert NotYetUnlocked();
        if (block.timestamp >= EXPIRES_AT) revert DropExpired();
        if (isClaimed(index)) revert AlreadyClaimed();
        // Bind the leaf to (index, msg.sender): refuses the root, interior nodes, a leaf replayed
        // under another index and a leaf copied by another sender.
        if (leaf != leafFor(index, msg.sender)) revert InvalidProof();
        if (!verifyLeaf(leaf, proof)) revert InvalidProof();

        _claimedBitmap[index / 256] |= uint256(1) << (index % 256);
        uint64 nowTs = uint64(block.timestamp);
        _records[index] = ClaimRecord({claimant: msg.sender, claimedAt: nowTs, leaf: leaf});

        emit DropClaimed(DROP_HOUR, index, msg.sender, leaf, nowTs);
    }

    /// @notice Owner-only: send the whole native ETH balance to `to`, only once the window has expired.
    function sweepAfterExpiry(address payable to) external nonReentrant {
        if (msg.sender != _OWNER) revert NotOwner();
        if (block.timestamp < EXPIRES_AT) revert NotExpired();
        if (to == address(0)) revert ZeroRecipient();
        if (to == address(this)) revert SelfRecipient();
        uint256 amount = address(this).balance;
        emit Swept(to, amount);
        (bool ok,) = to.call{value: amount}("");
        if (!ok) revert SweepFailed();
    }
}

/// @title TimeLockMerkleDropH10
/// @notice Secret Santa (#simsanta) hourly Time-Lock Merkle Drop for cee.wtf, Hour 10 of 24:
///         "Hour 10 — Strict Time-Lock: Zero Claims Before unlockAt, Zero After +24h".
///         Zero constructor arguments; every parameter is a baked-in constant.
contract TimeLockMerkleDropH10 is TimeLockMerkleDropBase {
    uint8 public constant HOUR = 10;
    /// @dev 2026-12-31T03:00:00Z
    uint64 public constant UNLOCK_TIMESTAMP = 1798686000;
    /// @dev 2027-01-01T03:00:00Z (UNLOCK_TIMESTAMP + 86400)
    uint64 public constant EXPIRY_TIMESTAMP = 1798772400;
    bytes32 public constant ROOT = 0xf4ebe276429b348f4b2eb4e5d3b7d809c5155843057b693f377181bce875988e;
    /// @dev The launch owner for this Sepolia launch.
    address public constant LAUNCH_OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    constructor() TimeLockMerkleDropBase(HOUR, UNLOCK_TIMESTAMP, EXPIRY_TIMESTAMP, ROOT, LAUNCH_OWNER) {}

    function symbol() external pure override returns (string memory) {
        return "TLMD10";
    }
}
