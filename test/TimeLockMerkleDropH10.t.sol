// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test} from "forge-std/Test.sol";
import {TimeLockMerkleDropBase, TimeLockMerkleDropH10} from "../src/TimeLockMerkleDropH10.sol";
import {DeployTimeLockMerkleDropH10} from "../script/Deploy.s.sol";

/// @dev Same logic as the deployed contract, with a test-built root and owner.
contract DropHarness is TimeLockMerkleDropBase {
    constructor(bytes32 root, address owner_) TimeLockMerkleDropBase(10, 1798686000, 1798772400, root, owner_) {}

    function symbol() external pure override returns (string memory) {
        return "TLMD10";
    }
}

contract ReentrantSweeper {
    TimeLockMerkleDropBase public drop;
    bool public attempted;
    bool public reentryBlocked;

    function setDrop(TimeLockMerkleDropBase d) external {
        drop = d;
    }

    receive() external payable {
        if (!attempted) {
            attempted = true;
            try drop.sweepAfterExpiry(payable(address(this))) {}
            catch {
                reentryBlocked = true;
            }
        }
    }
}

contract RejectingReceiver {
    receive() external payable {
        revert("no");
    }
}

contract TimeLockMerkleDropH10Test is Test {
    uint64 constant UNLOCK_AT = 1798686000;
    uint64 constant EXPIRES_AT = 1798772400;
    bytes32 constant REAL_ROOT = 0xf4ebe276429b348f4b2eb4e5d3b7d809c5155843057b693f377181bce875988e;
    address constant REAL_OWNER = 0x293a101C65A367263141E0F354f1c6fCD190CEf3;

    event DropClaimed(
        uint8 indexed dropHour, uint256 indexed index, address indexed claimant, bytes32 leaf, uint64 claimedAt
    );

    TimeLockMerkleDropH10 real;
    DropHarness drop;
    address owner = makeAddr("owner");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");
    address dave = makeAddr("dave");

    bytes32[4] leaves;
    bytes32 root;

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encode(a, b)) : keccak256(abi.encode(b, a));
    }

    function _leaf(uint256 index, address account) internal pure returns (bytes32) {
        return keccak256(bytes.concat(keccak256(abi.encode(index, account))));
    }

    function _proof(uint256 i) internal view returns (bytes32[] memory p) {
        p = new bytes32[](2);
        p[0] = leaves[i ^ 1];
        p[1] = i < 2 ? _hashPair(leaves[2], leaves[3]) : _hashPair(leaves[0], leaves[1]);
    }

    function setUp() public {
        real = new TimeLockMerkleDropH10();
        leaves[0] = _leaf(0, alice);
        leaves[1] = _leaf(1, bob);
        leaves[2] = _leaf(2, carol);
        leaves[3] = _leaf(3, dave);
        root = _hashPair(_hashPair(leaves[0], leaves[1]), _hashPair(leaves[2], leaves[3]));
        drop = new DropHarness(root, owner);
    }

    // ------------------------------------------------------------ constants

    function test_constantsOfDeployedContract() public view {
        assertEq(real.DROP_HOUR(), 10);
        assertEq(real.UNLOCK_AT(), 1798686000);
        assertEq(real.EXPIRES_AT(), 1798772400);
        assertEq(real.EXPIRES_AT() - real.UNLOCK_AT(), 86400);
        assertEq(real.MERKLE_ROOT(), REAL_ROOT);
        assertEq(real.symbol(), "TLMD10");
        assertEq(real.totalSupply(), 0);
        assertEq(real.owner(), REAL_OWNER);
        assertEq(address(real).balance, 0);
    }

    function test_deployScriptDeploysSameConstants() public {
        DeployTimeLockMerkleDropH10 s = new DeployTimeLockMerkleDropH10();
        TimeLockMerkleDropH10 d = s.deploy();
        assertEq(d.MERKLE_ROOT(), REAL_ROOT);
        assertEq(d.owner(), REAL_OWNER);
        assertEq(address(d).code, address(real).code);
    }

    function testFuzz_constructorNeverRevertsOnTimestamp(uint256 ts) public {
        vm.warp(ts);
        TimeLockMerkleDropH10 d = new TimeLockMerkleDropH10();
        assertEq(d.UNLOCK_AT(), UNLOCK_AT);
    }

    // --------------------------------------------------------------- window

    function test_windowBoundaries() public {
        vm.warp(UNLOCK_AT - 1);
        assertFalse(real.isWindowOpen());
        vm.warp(UNLOCK_AT);
        assertTrue(real.isWindowOpen());
        vm.warp(EXPIRES_AT - 1);
        assertTrue(real.isWindowOpen());
        vm.warp(EXPIRES_AT);
        assertFalse(real.isWindowOpen());
    }

    function testFuzz_windowMatchesDefinition(uint256 ts) public {
        vm.warp(ts);
        assertEq(real.isWindowOpen(), ts >= UNLOCK_AT && ts < EXPIRES_AT);
    }

    // ---------------------------------------------------------------- claim

    function test_revertAtUnlockMinusOne() public {
        vm.warp(UNLOCK_AT - 1);
        bytes32[] memory p = _proof(0);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector);
        drop.claim(0, leaves[0], p);
        assertFalse(drop.isClaimed(0));
    }

    function test_validClaimAtUnlock() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        vm.expectEmit(true, true, true, true, address(drop));
        emit DropClaimed(10, 0, alice, leaves[0], UNLOCK_AT);
        vm.prank(alice);
        drop.claim(0, leaves[0], p);
        assertTrue(drop.isClaimed(0));
        assertFalse(drop.isClaimed(1));
        (address c, bytes32 l, uint64 at) = drop.claimRecord(0);
        assertEq(c, alice);
        assertEq(l, leaves[0]);
        assertEq(at, UNLOCK_AT);
    }

    function test_validClaimAtExpiresMinusOne() public {
        vm.warp(EXPIRES_AT - 1);
        bytes32[] memory p = _proof(3);
        vm.prank(dave);
        drop.claim(3, leaves[3], p);
        (address c,, uint64 at) = drop.claimRecord(3);
        assertEq(c, dave);
        assertEq(at, EXPIRES_AT - 1);
    }

    function test_revertAtExpires() public {
        vm.warp(EXPIRES_AT);
        bytes32[] memory p = _proof(1);
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropBase.DropExpired.selector);
        drop.claim(1, leaves[1], p);
    }

    function test_duplicateClaimReverts() public {
        vm.warp(UNLOCK_AT + 100);
        bytes32[] memory p = _proof(2);
        vm.prank(carol);
        drop.claim(2, leaves[2], p);
        vm.prank(carol);
        vm.expectRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector);
        drop.claim(2, leaves[2], p);
        // record is unchanged by the failed attempt from someone else either
        vm.prank(bob);
        vm.expectRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector);
        drop.claim(2, leaves[2], p);
        (address c,,) = drop.claimRecord(2);
        assertEq(c, carol);
    }

    function test_invalidProofReverts() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(0, leaves[1], p);
        assertFalse(drop.isClaimed(0));
    }

    function test_allLeavesClaimableAndVerify() public {
        vm.warp(UNLOCK_AT + 1);
        address[4] memory who = [alice, bob, carol, dave];
        for (uint256 i; i < 4; ++i) {
            assertTrue(drop.verifyLeaf(leaves[i], _proof(i)));
            vm.prank(who[i]);
            drop.claim(i, leaves[i], _proof(i));
            assertTrue(drop.isClaimed(i));
        }
    }

    function test_realRootRejectsBogusProofInWindow() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        assertFalse(real.verifyLeaf(leaves[0], p));
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        real.claim(0, leaves[0], p);
    }

    function test_realContractTimeChecksPrecedeProof() public {
        bytes32[] memory p = new bytes32[](0);
        vm.warp(UNLOCK_AT - 1);
        vm.expectRevert(TimeLockMerkleDropBase.NotYetUnlocked.selector);
        real.claim(0, bytes32(0), p);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropBase.DropExpired.selector);
        real.claim(0, bytes32(0), p);
    }

    function testFuzz_claimOutsideWindowAlwaysReverts(uint256 ts, uint8 i) public {
        uint256 idx = i % 4;
        ts = bound(ts, 0, type(uint64).max);
        vm.assume(ts < UNLOCK_AT || ts >= EXPIRES_AT);
        vm.warp(ts);
        bytes32[] memory p = _proof(idx);
        vm.expectRevert(
            ts < UNLOCK_AT
                ? TimeLockMerkleDropBase.NotYetUnlocked.selector
                : TimeLockMerkleDropBase.DropExpired.selector
        );
        drop.claim(idx, leaves[idx], p);
    }

    function testFuzz_claimInsideWindowSucceedsOnce(uint256 ts, uint8 i, address stranger) public {
        uint256 idx = i % 4;
        address[4] memory who = [alice, bob, carol, dave];
        address holder = who[idx];
        vm.assume(stranger != holder);
        ts = bound(ts, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(ts);
        bytes32[] memory p = _proof(idx);
        // copying the holder's exact calldata from another account fails
        vm.prank(stranger);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(idx, leaves[idx], p);
        vm.prank(holder);
        drop.claim(idx, leaves[idx], p);
        (address c, bytes32 l, uint64 at) = drop.claimRecord(idx);
        assertEq(c, holder);
        assertEq(l, leaves[idx]);
        assertEq(at, uint64(ts));
        for (uint256 j; j < 4; ++j) {
            assertEq(drop.isClaimed(j), j == idx);
        }
        vm.prank(holder);
        vm.expectRevert(TimeLockMerkleDropBase.AlreadyClaimed.selector);
        drop.claim(idx, leaves[idx], p);
    }

    function test_leafForMatchesStandardEncoding() public view {
        assertEq(drop.leafFor(0, alice), leaves[0]);
        assertEq(real.leafFor(3, dave), leaves[3]);
    }

    function test_frontRunWithCopiedCalldataReverts() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        vm.prank(makeAddr("mallory"));
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(0, leaves[0], p);
        vm.prank(alice);
        drop.claim(0, leaves[0], p);
        (address c,,) = drop.claimRecord(0);
        assertEq(c, alice);
    }

    function test_leafReplayUnderOtherIndicesReverts() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = _proof(0);
        vm.prank(alice);
        drop.claim(0, leaves[0], p);
        address[2] memory callers = [alice, makeAddr("mallory")];
        uint256[4] memory idx = [uint256(1), 2, 777, type(uint256).max];
        for (uint256 c; c < 2; ++c) {
            for (uint256 k; k < 4; ++k) {
                vm.prank(callers[c]);
                vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
                drop.claim(idx[k], leaves[0], p);
                assertFalse(drop.isClaimed(idx[k]));
            }
        }
        vm.prank(bob);
        drop.claim(1, leaves[1], _proof(1));
        (address holder,,) = drop.claimRecord(1);
        assertEq(holder, bob);
    }

    function test_realRootAsLeafWithEmptyProofReverts() public {
        vm.warp(UNLOCK_AT);
        assertTrue(real.verifyLeaf(REAL_ROOT, new bytes32[](0))); // the raw view is OZ's verify
        vm.prank(makeAddr("mallory"));
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        real.claim(0, REAL_ROOT, new bytes32[](0));
        assertFalse(real.isClaimed(0));
    }

    function testFuzz_rootAsLeafNeverClaims(uint256 index, address caller, uint256 ts) public {
        ts = bound(ts, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(ts);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(index, root, new bytes32[](0));
        assertFalse(drop.isClaimed(index));
    }

    function test_interiorNodeAsLeafReverts() public {
        vm.warp(UNLOCK_AT);
        bytes32 node = _hashPair(leaves[2], leaves[3]);
        bytes32[] memory p = new bytes32[](1);
        p[0] = _hashPair(leaves[0], leaves[1]);
        assertTrue(drop.verifyLeaf(node, p));
        vm.prank(makeAddr("mallory"));
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(2, node, p);
        assertFalse(drop.isClaimed(2));
    }

    function testFuzz_randomLeafRejected(bytes32 leaf, uint256 ts) public {
        for (uint256 j; j < 4; ++j) {
            vm.assume(leaf != leaves[j]);
        }
        ts = bound(ts, UNLOCK_AT, EXPIRES_AT - 1);
        vm.warp(ts);
        bytes32[] memory p = _proof(0);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(0, leaf, p);
    }

    function testFuzz_bitmapIsolatesIndices(uint256 a, uint256 b) public {
        vm.assume(a != b);
        // two-leaf tree for alice at indices a and b
        bytes32 la = _leaf(a, alice);
        bytes32 lb = _leaf(b, alice);
        DropHarness d = new DropHarness(_hashPair(la, lb), owner);
        vm.warp(UNLOCK_AT);
        bytes32[] memory p = new bytes32[](1);
        p[0] = lb;
        vm.prank(alice);
        d.claim(a, la, p);
        assertTrue(d.isClaimed(a));
        assertFalse(d.isClaimed(b));
        p[0] = la;
        vm.prank(alice);
        d.claim(b, lb, p);
        assertTrue(d.isClaimed(b));
    }

    // ---------------------------------------------------------------- sweep

    function test_sweepGating() public {
        vm.deal(address(drop), 3 ether);
        address payable to = payable(makeAddr("to"));

        vm.warp(EXPIRES_AT - 1);
        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
        drop.sweepAfterExpiry(to);

        vm.warp(EXPIRES_AT);
        vm.prank(alice);
        vm.expectRevert(TimeLockMerkleDropBase.NotOwner.selector);
        drop.sweepAfterExpiry(to);

        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropBase.ZeroRecipient.selector);
        drop.sweepAfterExpiry(payable(address(0)));

        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropBase.SelfRecipient.selector);
        drop.sweepAfterExpiry(payable(address(drop)));

        vm.prank(owner);
        drop.sweepAfterExpiry(to);
        assertEq(to.balance, 3 ether);
        assertEq(address(drop).balance, 0);
    }

    function testFuzz_sweepBeforeExpiryAlwaysReverts(uint256 ts) public {
        ts = bound(ts, 0, EXPIRES_AT - 1);
        vm.warp(ts);
        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
        drop.sweepAfterExpiry(payable(owner));
    }

    function testFuzz_sweepByNonOwnerReverts(address caller) public {
        vm.assume(caller != owner);
        vm.warp(EXPIRES_AT);
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropBase.NotOwner.selector);
        drop.sweepAfterExpiry(payable(caller));
    }

    function test_realSweepOnlyByLaunchOwner() public {
        vm.deal(address(real), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.expectRevert(TimeLockMerkleDropBase.NotOwner.selector);
        real.sweepAfterExpiry(payable(address(this)));
        address payable to = payable(makeAddr("dest"));
        vm.prank(REAL_OWNER);
        real.sweepAfterExpiry(to);
        assertEq(to.balance, 1 ether);
    }

    function test_receiveAcceptsEth() public {
        vm.deal(alice, 1 ether);
        vm.prank(alice);
        (bool ok,) = address(drop).call{value: 1 ether}("");
        assertTrue(ok);
        assertEq(address(drop).balance, 1 ether);
    }

    function test_sweepReentrancyBlocked() public {
        ReentrantSweeper r = new ReentrantSweeper();
        DropHarness d = new DropHarness(root, address(r));
        r.setDrop(d);
        vm.deal(address(d), 2 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(address(r));
        d.sweepAfterExpiry(payable(address(r)));
        assertTrue(r.attempted());
        assertTrue(r.reentryBlocked());
        assertEq(address(r).balance, 2 ether);
        assertEq(address(d).balance, 0);
    }

    function test_sweepToRejectingReceiverReverts() public {
        RejectingReceiver rr = new RejectingReceiver();
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(owner);
        vm.expectRevert(TimeLockMerkleDropBase.SweepFailed.selector);
        drop.sweepAfterExpiry(payable(address(rr)));
        assertEq(address(drop).balance, 1 ether);
    }
}
