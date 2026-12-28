// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Vm} from "forge-std/Vm.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {TimeLockMerkleDropBase, TimeLockMerkleDropH10} from "../src/TimeLockMerkleDropH10.sol";
import {DropFixture} from "./helpers/DropFixture.sol";
import {WalletGas} from "./helpers/WalletGas.sol";

/// @dev Placed at the owner's address, so the nested sweep passes the owner check and only the
///      reentrancy guard is left to stop it.
contract ReenteringOwner {
    bytes4 public nestedError;
    bool public nestedSucceeded;
    uint256 public entries;

    function sweep(TimeLockMerkleDropH10 drop) external {
        drop.sweepAfterExpiry(payable(address(this)));
    }

    receive() external payable {
        if (entries++ != 0) return;
        (bool ok, bytes memory why) =
            msg.sender.call(abi.encodeCall(TimeLockMerkleDropBase.sweepAfterExpiry, (payable(address(this)))));
        nestedSucceeded = ok;
        nestedError = bytes4(why);
    }
}

/// @dev Sends part of what it is paid straight back, while the sweep is still running.
contract Boomerang {
    receive() external payable {
        (bool ok,) = msg.sender.call{value: msg.value / 4}("");
        require(ok, "return refused");
    }
}

/// @dev A recipient whose bookkeeping costs far more than a plain transfer.
contract CostlyRecipient {
    uint256[] public entries;

    event Booked(uint256 amount);

    receive() external payable {
        for (uint256 i; i < 10; ++i) {
            entries.push(msg.value + i);
        }
        emit Booked(msg.value);
    }
}

contract RefusingRecipient {}

contract ForceFeeder {
    constructor(address payable target) payable {
        selfdestruct(target);
    }
}

contract TimeLockMerkleDropH10AdversarialTest is DropFixture, WalletGas {
    TimeLockMerkleDropH10 internal production;
    TimeLockMerkleDropH10 internal drop;
    address internal owner;
    address internal stranger = makeAddr("stranger");
    address payable internal treasury = payable(makeAddr("treasury"));

    function setUp() public {
        _buildTree();
        production = new TimeLockMerkleDropH10();
        drop = _deployWithTestRoot();
        owner = drop.owner();
    }

    // ---------------------------------------------------------------- helpers

    function _claim(uint256 entry) internal {
        bytes32[] memory proof = _proof(entry);
        vm.prank(accounts[entry]);
        drop.claim(indices[entry], leaves[entry], proof);
    }

    function _claimReverts(uint256 entry, bytes32 leaf, bytes32[] memory proof, bytes4 why) internal {
        vm.prank(accounts[entry]);
        vm.expectRevert(why);
        drop.claim(indices[entry], leaf, proof);
    }

    function _assertUnclaimed(uint256 index) internal view {
        assertFalse(drop.isClaimed(index), "index is claimed");
        (address claimant, bytes32 leaf, uint64 at) = drop.claimRecord(index);
        assertEq(claimant, address(0));
        assertEq(leaf, bytes32(0));
        assertEq(at, 0);
    }

    // ----------------------------------------------------------------- window

    /// @dev One claim, unchanged, across every edge of the window.
    function test_sameClaimAcrossBothEdgesOfTheWindow() public {
        bytes32[] memory proof = _proof(0);

        vm.warp(0);
        _claimReverts(0, leaves[0], proof, TimeLockMerkleDropBase.NotYetUnlocked.selector);
        vm.warp(UNLOCK_AT - 1);
        _claimReverts(0, leaves[0], proof, TimeLockMerkleDropBase.NotYetUnlocked.selector);
        _assertUnclaimed(indices[0]);

        uint256 clean = vm.snapshotState();
        vm.warp(UNLOCK_AT);
        _claim(0);
        (,, uint64 at) = drop.claimRecord(indices[0]);
        assertEq(at, UNLOCK_AT);

        vm.revertToState(clean);
        vm.warp(EXPIRES_AT - 1);
        _claim(0);
        (,, at) = drop.claimRecord(indices[0]);
        assertEq(at, EXPIRES_AT - 1);

        vm.revertToState(clean);
        vm.warp(EXPIRES_AT);
        _claimReverts(0, leaves[0], proof, TimeLockMerkleDropBase.DropExpired.selector);
        // A uint64 clock would wrap back into the window here.
        vm.warp(uint256(type(uint64).max) + 1 + UNLOCK_AT);
        assertFalse(drop.isWindowOpen());
        _claimReverts(0, leaves[0], proof, TimeLockMerkleDropBase.DropExpired.selector);
        _assertUnclaimed(indices[0]);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_claimSucceedsExactlyWhileTheWindowIsOpen(uint256 ts, uint256 entry) public {
        entry = bound(entry, 0, ENTRIES - 1);
        // Half the runs land within two days of the window, the rest anywhere.
        if (ts % 2 == 0) ts = bound(ts, UNLOCK_AT - 1 days, EXPIRES_AT + 1 days);
        vm.warp(ts);
        bool inWindow = ts >= UNLOCK_AT && ts < EXPIRES_AT;
        bytes32[] memory proof = _proof(entry);

        vm.prank(accounts[entry]);
        (bool ok, bytes memory why) =
            address(drop).call(abi.encodeCall(drop.claim, (indices[entry], leaves[entry], proof)));

        assertEq(ok, inWindow);
        assertEq(drop.isWindowOpen(), inWindow);
        assertEq(drop.isClaimed(indices[entry]), inWindow);
        if (!ok) {
            assertEq(
                bytes4(why),
                ts < UNLOCK_AT
                    ? TimeLockMerkleDropBase.NotYetUnlocked.selector
                    : TimeLockMerkleDropBase.DropExpired.selector
            );
        }
    }

    function test_duplicateOutsideTheWindowReportsTheWindow() public {
        vm.warp(EXPIRES_AT - 1);
        _claim(3);
        vm.warp(EXPIRES_AT);
        _claimReverts(3, leaves[3], _proof(3), TimeLockMerkleDropBase.DropExpired.selector);
        // Expiry does not erase the record.
        assertTrue(drop.isClaimed(indices[3]));
        (address claimant,,) = drop.claimRecord(indices[3]);
        assertEq(claimant, accounts[3]);
    }

    // ----------------------------------------------------------------- proofs

    function test_everyEntryClaimsOnceAndNeighboursStayClear() public {
        vm.warp(UNLOCK_AT);
        for (uint256 i; i < ENTRIES; ++i) {
            for (uint256 j; j < ENTRIES; ++j) {
                assertEq(drop.isClaimed(indices[j]), j < i, "a claim touched another index");
            }
            assertTrue(drop.verifyLeaf(leaves[i], _proof(i)));
            _claim(i);
            (address claimant, bytes32 leaf, uint64 at) = drop.claimRecord(indices[i]);
            assertEq(claimant, accounts[i]);
            assertEq(leaf, leaves[i]);
            assertEq(at, UNLOCK_AT);
            _claimReverts(i, leaves[i], _proof(i), TimeLockMerkleDropBase.AlreadyClaimed.selector);
        }
        _assertUnclaimed(2);
        _assertUnclaimed(254);
        _assertUnclaimed(258);
        _assertUnclaimed(511);
        _assertUnclaimed(type(uint256).max - 1);
        _assertUnclaimed(type(uint256).max - 255);
    }

    function _assertProofRefused(uint256 entry, bytes32 leaf, bytes32[] memory proof) internal {
        assertFalse(drop.verifyLeaf(leaf, proof), "verifyLeaf accepts a bad proof");
        _claimReverts(entry, leaf, proof, TimeLockMerkleDropBase.InvalidProof.selector);
        _assertUnclaimed(indices[entry]);
    }

    function test_malformedProofsAreRefusedAndDoNotBurnTheIndex() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory good = _proof(0);
        assertEq(good.length, 3);

        _assertProofRefused(0, leaves[0], new bytes32[](0));
        _assertProofRefused(0, bytes32(0), new bytes32[](0));
        _assertProofRefused(0, bytes32(0), good);
        _assertProofRefused(0, leaves[1], good);
        _assertProofRefused(0, leaves[0], _proof(1));

        bytes32[] memory shorter = new bytes32[](2);
        bytes32[] memory longer = new bytes32[](4);
        for (uint256 i; i < 3; ++i) {
            if (i < 2) shorter[i] = good[i];
            longer[i] = good[i];
        }
        _assertProofRefused(0, leaves[0], shorter);
        _assertProofRefused(0, leaves[0], longer);

        bytes32[] memory swapped = _proof(0);
        (swapped[0], swapped[1]) = (swapped[1], swapped[0]);
        _assertProofRefused(0, leaves[0], swapped);

        // The refusals left the index usable.
        _claim(0);
        assertTrue(drop.isClaimed(indices[0]));
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_oneFlippedBitBreaksAProof(uint256 entry, uint256 at, uint8 bit) public {
        entry = bound(entry, 0, ENTRIES - 1);
        vm.warp(UNLOCK_AT);
        bytes32 leaf = leaves[entry];
        bytes32[] memory proof = _proof(entry);
        at = bound(at, 0, proof.length);
        bytes32 flip = bytes32(uint256(1) << bit);
        if (at == proof.length) leaf ^= flip;
        else proof[at] ^= flip;
        _assertProofRefused(entry, leaf, proof);
    }

    /// @dev The order in the brief: a claimed index is reported before its proof is looked at.
    function test_claimedIndexIsReportedBeforeABadProof() public {
        vm.warp(UNLOCK_AT);
        _claim(4);
        _claimReverts(4, bytes32(0), new bytes32[](0), TimeLockMerkleDropBase.AlreadyClaimed.selector);
        (address claimant, bytes32 leaf,) = drop.claimRecord(indices[4]);
        assertEq(claimant, accounts[4]);
        assertEq(leaf, leaves[4]);
    }

    /// @dev On the untouched production contract, made-up leaves and proofs get nobody in. The second
    ///      claim carries the caller's own correctly encoded leaf, so only the Merkle check refuses it.
    function testFuzz_productionRootRefusesInventedProofs(
        address caller,
        uint256 index,
        bytes32 leaf,
        bytes32[] memory proof,
        uint256 ts
    ) public {
        vm.assume(leaf != PRODUCTION_ROOT);
        vm.warp(bound(ts, UNLOCK_AT, EXPIRES_AT - 1));
        bytes32[2] memory tried = [leaf, _leaf(index, caller)];
        for (uint256 i; i < tried.length; ++i) {
            assertFalse(production.verifyLeaf(tried[i], proof));
            vm.prank(caller);
            vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
            production.claim(index, tried[i], proof);
            assertFalse(production.isClaimed(index));
        }
    }

    // ---------------------------------------------------------------- binding

    /// @dev Every proof here is genuine, so only the tie to index and sender can refuse the claim.
    function test_everyLeafIsRefusedToOtherAccountsAndUnderOtherIndices() public {
        vm.warp(UNLOCK_AT);
        for (uint256 i; i < ENTRIES; ++i) {
            assertEq(drop.leafFor(indices[i], accounts[i]), leaves[i]);
            bytes32[] memory proof = _proof(i);
            for (uint256 j; j < ENTRIES; ++j) {
                if (j == i) continue;
                vm.prank(accounts[j]);
                vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
                drop.claim(indices[i], leaves[i], proof);
                vm.prank(accounts[i]);
                vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
                drop.claim(indices[j], leaves[i], proof);
            }
        }
        // None of the refusals used up an index.
        for (uint256 i; i < ENTRIES; ++i) {
            _assertUnclaimed(indices[i]);
            _claim(i);
        }
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_aLeafWorksOnlyForItsIndexAndAccount(uint256 entry, uint256 index, address caller, uint8 keep)
        public
    {
        entry = bound(entry, 0, ENTRIES - 1);
        // Two thirds of the runs get one of the two right.
        if (keep % 3 == 0) index = indices[entry];
        if (keep % 3 == 1) caller = accounts[entry];
        vm.assume(index != indices[entry] || caller != accounts[entry]);
        vm.warp(UNLOCK_AT);
        bytes32[] memory proof = _proof(entry);
        assertTrue(drop.verifyLeaf(leaves[entry], proof));
        vm.prank(caller);
        vm.expectRevert(TimeLockMerkleDropBase.InvalidProof.selector);
        drop.claim(index, leaves[entry], proof);
        _assertUnclaimed(index);
    }

    // -------------------------------------------------------- event and storage

    /// @dev Built from the brief's signature text, so a changed type or `indexed` fails here.
    function test_claimEmitsExactlyTheSpecifiedEvent() public {
        vm.warp(UNLOCK_AT + 1234);
        vm.recordLogs();
        _claim(6);
        Vm.Log[] memory logs = vm.getRecordedLogs();
        assertEq(logs.length, 1);
        assertEq(logs[0].emitter, address(drop));
        assertEq(logs[0].topics.length, 4);
        assertEq(logs[0].topics[0], keccak256("DropClaimed(uint8,uint256,address,bytes32,uint64)"));
        assertEq(uint256(logs[0].topics[1]), 10);
        assertEq(uint256(logs[0].topics[2]), type(uint256).max);
        assertEq(address(uint160(uint256(logs[0].topics[3]))), accounts[6]);
        assertEq(logs[0].data, abi.encode(leaves[6], uint64(UNLOCK_AT + 1234)));
    }

    function _slotsWrittenBy(uint256 entry) internal returns (bytes32[] memory writes) {
        vm.record();
        _claim(entry);
        (, writes) = vm.accesses(address(drop));
    }

    function _shareASlot(bytes32[] memory a, bytes32[] memory b) internal pure returns (bool) {
        for (uint256 i; i < a.length; ++i) {
            for (uint256 j; j < b.length; ++j) {
                if (a[i] == b[j]) return true;
            }
        }
        return false;
    }

    /// @dev Packed means 0 and 255 write one shared word, and 256 starts another.
    function test_claimedFlagsArePackedInWordsOf256() public {
        vm.warp(UNLOCK_AT);
        bytes32[] memory index0 = _slotsWrittenBy(0);
        bytes32[] memory index255 = _slotsWrittenBy(3);
        bytes32[] memory index256 = _slotsWrittenBy(4);
        bytes32[] memory index257 = _slotsWrittenBy(5);
        assertTrue(_shareASlot(index0, index255), "0 and 255 do not share a word");
        assertFalse(_shareASlot(index255, index256), "255 and 256 share a word");
        assertTrue(_shareASlot(index256, index257), "256 and 257 do not share a word");
    }

    // ------------------------------------------------------------------ sweep

    function test_sweepOpensAtExpiryAndNotASecondBefore() public {
        vm.deal(address(drop), 1 ether);
        uint64[4] memory early = [uint64(0), UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1];
        for (uint256 i; i < early.length; ++i) {
            vm.warp(early[i]);
            vm.prank(owner);
            vm.expectRevert(TimeLockMerkleDropBase.NotExpired.selector);
            drop.sweepAfterExpiry(treasury);
        }
        assertEq(address(drop).balance, 1 ether);

        vm.warp(EXPIRES_AT);
        vm.prank(owner);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
    }

    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_strangersNeverSweep(address caller, uint256 ts, uint96 amount) public {
        vm.assume(caller != owner);
        vm.warp(ts);
        vm.deal(address(drop), amount);
        vm.prank(caller);
        (bool ok,) = address(drop).call(abi.encodeCall(drop.sweepAfterExpiry, (treasury)));
        assertFalse(ok);
        assertEq(address(drop).balance, amount);
        assertEq(treasury.balance, 0);
    }

    function test_sweepOfNothingAndRepeatedSweeps() public {
        vm.warp(EXPIRES_AT);
        vm.prank(owner);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 0);

        // The guard is released each time, and ETH that arrives later is still recoverable.
        for (uint256 i = 1; i <= 3; ++i) {
            vm.deal(stranger, i);
            vm.prank(stranger);
            (bool ok,) = address(drop).call{value: i}("");
            assertTrue(ok);
            vm.prank(owner);
            drop.sweepAfterExpiry(treasury);
            assertEq(address(drop).balance, 0);
        }
        assertEq(treasury.balance, 6);
    }

    function test_forcedEthIsSweptToo() public {
        vm.deal(address(this), 2 ether);
        new ForceFeeder{value: 2 ether}(payable(address(drop)));
        assertEq(address(drop).balance, 2 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(owner);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 2 ether);
    }

    function test_refusedSweepLosesNothingAndCanBeRetried() public {
        address payable refusing = payable(address(new RefusingRecipient()));
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        address payable[3] memory bad = [refusing, payable(address(drop)), payable(address(0))];
        bytes4[3] memory why = [
            TimeLockMerkleDropBase.SweepFailed.selector,
            TimeLockMerkleDropBase.SelfRecipient.selector,
            TimeLockMerkleDropBase.ZeroRecipient.selector
        ];
        for (uint256 i; i < bad.length; ++i) {
            vm.prank(owner);
            vm.expectRevert(why[i]);
            drop.sweepAfterExpiry(bad[i]);
            assertEq(address(drop).balance, 1 ether);
        }

        vm.prank(owner);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
    }

    function test_guardStopsAReenteringOwner() public {
        ReenteringOwner template = new ReenteringOwner();
        vm.etch(owner, address(template).code);
        vm.deal(address(drop), 5 ether);
        vm.warp(EXPIRES_AT);

        ReenteringOwner(payable(owner)).sweep(drop);

        assertFalse(ReenteringOwner(payable(owner)).nestedSucceeded());
        assertEq(ReenteringOwner(payable(owner)).nestedError(), ReentrancyGuard.ReentrancyGuardReentrantCall.selector);
        assertEq(ReenteringOwner(payable(owner)).entries(), 1);
        assertEq(owner.balance, 5 ether);
        assertEq(address(drop).balance, 0);
    }

    function test_ethSentBackDuringASweepIsStillAccountedFor() public {
        address payable boomerang = payable(address(new Boomerang()));
        vm.deal(address(drop), 4 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(owner);
        drop.sweepAfterExpiry(boomerang);
        assertEq(boomerang.balance, 3 ether);
        assertEq(address(drop).balance, 1 ether);
        vm.prank(owner);
        drop.sweepAfterExpiry(treasury);
        assertEq(treasury.balance, 1 ether);
    }

    // ------------------------------------------------------------------- gas

    /// @dev `sweepAfterExpiry` catches the failed transfer, so it is the function that could succeed
    ///      with its work skipped when gas is short.
    function test_sweepDoesItsWorkAtAWalletsGas() public {
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        assertSameAtWalletGas(owner, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (treasury)));
        address payable costly = payable(address(new CostlyRecipient()));
        assertSameAtWalletGas(owner, address(drop), abi.encodeCall(drop.sweepAfterExpiry, (costly)));
    }

    function test_claimAndDonationDoTheirWorkAtAWalletsGas() public {
        vm.warp(UNLOCK_AT);
        assertSameAtWalletGas(
            accounts[0], address(drop), abi.encodeCall(drop.claim, (indices[0], leaves[0], _proof(0)))
        );
        vm.deal(stranger, 1 ether);
        assertSameAtWalletGas(stranger, address(drop), 1 ether, "");
    }

    /// @dev At any gas limit a sweep either pays everything or changes nothing.
    /// forge-config: default.fuzz.runs = 1000
    function testFuzz_sweepIsAllOrNothingAtAnyGas(uint256 gasLimit) public {
        CostlyRecipient costly = new CostlyRecipient();
        vm.deal(address(drop), 1 ether);
        vm.warp(EXPIRES_AT);
        gasLimit = bound(gasLimit, 2_000, 400_000);
        vm.prank(owner);
        (bool ok,) =
            address(drop).call{gas: gasLimit}(abi.encodeCall(drop.sweepAfterExpiry, (payable(address(costly)))));
        assertEq(address(costly).balance, ok ? 1 ether : 0);
        assertEq(address(drop).balance, ok ? 0 : 1 ether);
        if (ok) assertEq(costly.entries(9), 1 ether + 9);
    }

    // --------------------------------------------------- surface and deployment

    /// @dev "No global admin beyond the sweep": not even the owner finds any of the usual powers.
    function test_ownerHasNoOtherPowers() public {
        bytes[12] memory calls = [
            abi.encodeWithSignature("pause()"),
            abi.encodeWithSignature("unpause()"),
            abi.encodeWithSignature("transferOwnership(address)", stranger),
            abi.encodeWithSignature("renounceOwnership()"),
            abi.encodeWithSignature("setMerkleRoot(bytes32)", bytes32(0)),
            abi.encodeWithSignature("initialize()"),
            abi.encodeWithSignature("upgradeTo(address)", stranger),
            abi.encodeWithSignature("upgradeToAndCall(address,bytes)", stranger, ""),
            abi.encodeWithSignature("mint(address,uint256)", stranger, 1),
            abi.encodeWithSignature("transfer(address,uint256)", stranger, 1),
            abi.encodeWithSignature("withdraw()"),
            hex"01"
        ];
        uint64[3] memory times = [UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT];
        for (uint256 t; t < times.length; ++t) {
            vm.warp(times[t]);
            for (uint256 i; i < calls.length; ++i) {
                vm.prank(owner);
                (bool ok,) = address(production).call(calls[i]);
                assertFalse(ok, string(calls[i]));
            }
        }
    }

    function test_claimAndSweepRefuseEth() public {
        vm.deal(owner, 1 ether);
        vm.deal(accounts[0], 1 ether);
        vm.warp(UNLOCK_AT);
        bytes memory data = abi.encodeCall(drop.claim, (indices[0], leaves[0], _proof(0)));
        vm.prank(accounts[0]);
        (bool ok,) = address(drop).call{value: 1}(data);
        assertFalse(ok);
        vm.warp(EXPIRES_AT);
        data = abi.encodeCall(drop.sweepAfterExpiry, (treasury));
        vm.prank(owner);
        (ok,) = address(drop).call{value: 1}(data);
        assertFalse(ok);
        assertEq(address(drop).balance, 0);
    }

    function test_deploysAtEveryEdgeOfTime() public {
        uint256[6] memory times = [uint256(0), UNLOCK_AT - 1, UNLOCK_AT, EXPIRES_AT - 1, EXPIRES_AT, type(uint256).max];
        for (uint256 i; i < times.length; ++i) {
            vm.warp(times[i]);
            TimeLockMerkleDropH10 fresh = new TimeLockMerkleDropH10{salt: bytes32(i)}();
            assertEq(address(fresh).code, address(production).code);
            assertEq(fresh.isWindowOpen(), i == 2 || i == 3);
        }
    }

    /// @dev The launch factory is msg.sender in the constructor and must not end up in control.
    function test_deployerGetsNoPower() public {
        address factory = makeAddr("factory");
        vm.prank(factory);
        TimeLockMerkleDropH10 fresh = new TimeLockMerkleDropH10();
        assertTrue(fresh.owner() != factory);
        vm.deal(address(fresh), 1 ether);
        vm.warp(EXPIRES_AT);
        vm.prank(factory);
        vm.expectRevert(TimeLockMerkleDropBase.NotOwner.selector);
        fresh.sweepAfterExpiry(payable(factory));
    }
}
