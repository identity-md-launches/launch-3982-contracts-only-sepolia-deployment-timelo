// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {TimeLockMerkleDropH10} from "../src/TimeLockMerkleDropH10.sol";
import {DropFixture} from "./helpers/DropFixture.sol";

contract Feeder {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}

/// @notice Drives the drop with random claims, donations and sweeps while time only moves forward.
/// @dev Keeps its own account of what must be true. Unexpected outcomes are counted rather than
///      asserted here, because a handler's revert does not fail an invariant run by default.
contract DropHandler is DropFixture {
    struct Expected {
        uint256 index;
        bytes32 leaf; // of the claim made, zero until then
        address claimant;
        uint64 at;
        bool claimed;
    }

    /// @dev How often a call did what it must not, or was refused when it must work.
    struct Unexpected {
        uint256 claimedOutsideWindow;
        uint256 claimedTwice;
        uint256 claimedWithBadProof;
        uint256 claimedUnearned;
        uint256 goodClaimRefused;
        uint256 sweptWithoutRight;
        uint256 goodSweepRefused;
        uint256 donationRefused;
    }

    TimeLockMerkleDropH10 public immutable drop;
    address public immutable owner;
    address payable public immutable treasury = payable(address(0x7EA5));

    uint256 public clock = UNLOCK_AT - 1 hours;
    uint256 public paidIn;
    uint256 public sweptOut;
    uint256 public claims;
    uint256 public refusals;
    uint256 public sweeps;

    Unexpected private _unexpected;
    Expected[ENTRIES] private _expected;
    /// @dev Built once: climbing the tree on every call made long runs slow.
    mapping(uint256 entry => bytes32[]) private _proofs;

    constructor() {
        _buildTree();
        drop = _deployWithTestRoot();
        owner = drop.owner();
        for (uint256 i; i < ENTRIES; ++i) {
            _proofs[i] = _proof(i);
            _expected[i].index = indices[i];
        }
    }

    modifier atClock() {
        vm.warp(clock);
        _;
    }

    /// @dev Whole structs in one call: getters called one by one dominate the time of a long run.
    function expected() external view returns (Expected[ENTRIES] memory) {
        return _expected;
    }

    function unexpected() external view returns (Unexpected memory) {
        return _unexpected;
    }

    // ---------------------------------------------------------------- actions

    /// @dev Mostly small steps, sometimes straight to a second either side of an edge.
    function passTime(uint256 seed) external {
        uint256 target;
        uint256 kind = seed % 16;
        if (kind == 0) target = UNLOCK_AT - 1;
        else if (kind == 1) target = UNLOCK_AT;
        else if (kind == 2) target = EXPIRES_AT - 1;
        else if (kind == 3) target = EXPIRES_AT;
        else target = clock + (seed >> 8) % 30 minutes;
        if (target > clock) clock = target;
    }

    function claim(uint256 entry) external atClock {
        entry = bound(entry, 0, ENTRIES - 1);
        bytes32[] memory proof = _proofs[entry];
        bool open = clock >= UNLOCK_AT && clock < EXPIRES_AT;
        bool taken = _expected[entry].claimed;

        vm.prank(accounts[entry]);
        try drop.claim(indices[entry], leaves[entry], proof) {
            if (!open) ++_unexpected.claimedOutsideWindow;
            if (taken) ++_unexpected.claimedTwice;
            _expected[entry] = Expected(indices[entry], leaves[entry], accounts[entry], uint64(clock), true);
            ++claims;
        } catch {
            if (open && !taken) ++_unexpected.goodClaimRefused;
            ++refusals;
        }
    }

    function claimWithBadProof(uint256 entry, uint256 at, uint8 bit) external atClock {
        entry = bound(entry, 0, ENTRIES - 1);
        bytes32[] memory proof = _proofs[entry];
        proof[bound(at, 0, proof.length - 1)] ^= bytes32(uint256(1) << bit);
        vm.prank(accounts[entry]);
        try drop.claim(indices[entry], leaves[entry], proof) {
            ++_unexpected.claimedWithBadProof;
        } catch {
            ++refusals;
        }
    }

    /// @dev Real tree nodes with real proofs, used by the wrong account, under the wrong index, or
    ///      standing in for a leaf.
    function claimUnearned(uint256 entry, uint256 other, uint8 kind) external atClock {
        entry = bound(entry, 0, ENTRIES - 1);
        other = (entry + bound(other, 1, ENTRIES - 1)) % ENTRIES;
        uint256 index = indices[entry];
        bytes32 leaf = leaves[entry];
        bytes32[] memory proof = _proofs[entry];
        address caller = accounts[entry];
        if (kind % 3 == 0) caller = accounts[other];
        else if (kind % 3 == 1) index = indices[other];
        else (leaf, proof) = (testRoot, new bytes32[](0));
        vm.prank(caller);
        try drop.claim(index, leaf, proof) {
            ++_unexpected.claimedUnearned;
        } catch {
            ++refusals;
        }
    }

    function donate(uint256 amount, bool forced) external atClock {
        amount = bound(amount, 0, 10 ether);
        vm.deal(address(this), amount);
        if (forced) {
            new Feeder{value: amount}(payable(address(drop)));
        } else {
            (bool ok,) = address(drop).call{value: amount}("");
            if (!ok) {
                ++_unexpected.donationRefused;
                return;
            }
        }
        paidIn += amount;
    }

    function sweepAsOwner() external atClock {
        _sweep(owner);
    }

    function sweepAsAnyone(address caller) external atClock {
        _sweep(caller);
    }

    function _sweep(address caller) private {
        bool allowed = caller == owner && clock >= EXPIRES_AT;
        uint256 before = treasury.balance;
        vm.prank(caller);
        try drop.sweepAfterExpiry(treasury) {
            if (!allowed) ++_unexpected.sweptWithoutRight;
            sweptOut += treasury.balance - before;
            ++sweeps;
        } catch {
            if (allowed) ++_unexpected.goodSweepRefused;
            ++refusals;
        }
    }
}

contract TimeLockMerkleDropH10InvariantTest is DropFixture {
    DropHandler internal handler;
    TimeLockMerkleDropH10 internal drop;

    function setUp() public {
        handler = new DropHandler();
        drop = handler.drop();
        bytes4[] memory selectors = new bytes4[](9);
        selectors[0] = handler.passTime.selector;
        selectors[1] = handler.claim.selector;
        selectors[2] = handler.claimWithBadProof.selector;
        selectors[3] = handler.donate.selector;
        selectors[4] = handler.sweepAsOwner.selector;
        selectors[5] = handler.sweepAsAnyone.selector;
        // Listed twice so that sequences claim and move time more often than they sweep.
        selectors[6] = handler.claim.selector;
        selectors[7] = handler.passTime.selector;
        selectors[8] = handler.claimUnearned.selector;
        targetSelector(FuzzSelector({addr: address(handler), selectors: selectors}));
        targetContract(address(handler));
    }

    /// @notice What the vault holds is what came in less what the owner swept.
    /// forge-config: default.invariant.runs = 128
    function invariant_everyWeiIsAccountedFor() public view {
        assertEq(address(drop).balance, handler.paidIn() - handler.sweptOut());
        assertEq(handler.treasury().balance, handler.sweptOut());
    }

    /// @notice No ETH leaves before expiry, and only the owner can send it.
    /// forge-config: default.invariant.runs = 128
    function invariant_ethLeavesOnlyByTheOwnerAfterExpiry() public view {
        assertEq(handler.unexpected().sweptWithoutRight, 0, "swept without the right to");
        if (handler.clock() < EXPIRES_AT) assertEq(handler.sweptOut(), 0, "swept before expiry");
    }

    /// @notice The flag, the record and the history agree for every index, and records never change.
    /// forge-config: default.invariant.runs = 128
    function invariant_recordsMatchTheClaimsMade() public view {
        DropHandler.Expected[ENTRIES] memory all = handler.expected();
        uint256 flagged;
        for (uint256 i; i < ENTRIES; ++i) {
            DropHandler.Expected memory want = all[i];
            (address claimant, bytes32 leaf, uint64 at) = drop.claimRecord(want.index);
            assertTrue(
                drop.isClaimed(want.index) == want.claimed && claimant == want.claimant && leaf == want.leaf
                    && at == want.at,
                "flag or record differs from the claim made"
            );
            if (want.claimed) {
                ++flagged;
                assertTrue(at >= UNLOCK_AT && at < EXPIRES_AT, "record dated outside the window");
            }
        }
        assertEq(flagged, handler.claims());
        // Indices nobody claimed, beside ones that were.
        assertFalse(
            drop.isClaimed(2) || drop.isClaimed(254) || drop.isClaimed(258) || drop.isClaimed(type(uint256).max - 1),
            "an index nobody claimed is marked"
        );
    }

    /// @notice Calls that must fail always fail, and calls that must work are never refused.
    /// forge-config: default.invariant.runs = 128
    function invariant_noCallHadAnUnexpectedOutcome() public view {
        DropHandler.Unexpected memory seen = handler.unexpected();
        assertTrue(seen.claimedOutsideWindow == 0, "claimed outside the window");
        assertTrue(seen.claimedTwice == 0, "claimed twice");
        assertTrue(seen.claimedWithBadProof == 0, "claimed with a bad proof");
        assertTrue(seen.claimedUnearned == 0, "claimed with somebody else's leaf, index or a tree node");
        assertTrue(seen.goodClaimRefused == 0, "good claim refused");
        assertTrue(seen.goodSweepRefused == 0, "good sweep refused");
        assertTrue(seen.donationRefused == 0, "donation refused");
    }

    /// @dev Shows the handler reaches every state, so the invariants above are not vacuous.
    function test_handlerReachesEveryState() public {
        handler.claim(0);
        handler.sweepAsOwner();
        assertEq(handler.refusals(), 2);
        handler.donate(3 ether, false);
        handler.donate(1 ether, true);

        handler.passTime(1);
        assertEq(handler.clock(), UNLOCK_AT);
        handler.claim(0);
        handler.claim(0);
        handler.claimWithBadProof(1, 0, 0);
        for (uint8 kind; kind < 3; ++kind) {
            handler.claimUnearned(1, 1, kind);
        }
        assertEq(handler.claims(), 1);
        assertEq(handler.refusals(), 7);

        handler.passTime(2);
        handler.claim(6);
        handler.sweepAsOwner();
        assertEq(handler.claims(), 2);
        assertEq(handler.sweeps(), 0);

        handler.passTime(3);
        assertEq(handler.clock(), EXPIRES_AT);
        handler.claim(2);
        handler.sweepAsAnyone(address(0xBAD));
        assertEq(handler.sweeps(), 0);
        handler.sweepAsOwner();
        assertEq(handler.sweeps(), 1);
        assertEq(handler.sweptOut(), 4 ether);

        invariant_everyWeiIsAccountedFor();
        invariant_ethLeavesOnlyByTheOwnerAfterExpiry();
        invariant_recordsMatchTheClaimsMade();
        invariant_noCallHadAnUnexpectedOutcome();
    }
}
