// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

import {RecoveryVault} from "../src/RecoveryVault.sol";

interface VaultVm {
    struct Log {
        bytes32[] topics;
        bytes data;
        address emitter;
    }

    function deal(address account, uint256 amount) external;
    function prank(address sender) external;
    function warp(uint256 timestamp) external;
    function expectRevert(bytes4 selector) external;
    function expectCall(address callee, uint256 value, bytes calldata data, uint64 count) external;
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
}

contract RejectingRecipient {
    error EtherRejected();

    receive() external payable {
        revert EtherRejected();
    }
}

contract RecoveryVaultTest {
    VaultVm private constant VM = VaultVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant RECIPIENT = address(0xBEEF);
    address private constant OPERATOR = address(0xCAFE);
    address private constant UNRELATED = address(0xD00D);

    RecoveryVault private vault;

    function setUp() public {
        vault = new RecoveryVault(RECIPIENT);
        VM.deal(address(this), 10 ether);
    }

    function testRejectsZeroRecoveryRecipient() public {
        VM.expectRevert(RecoveryVault.InvalidRecoveryRecipient.selector);
        new RecoveryVault(address(0));
    }

    function testSetsDeployerAndRecoveryRecipient() public view {
        require(vault.owner() == address(this), "owner differs from deployer");
        require(vault.recoveryRecipient() == RECIPIENT, "wrong recovery recipient");
    }

    function testOwnerDepositCreditsFullValueAndEmitsEvent() public {
        vault.deposit{value: 1 ether}();
        VM.recordLogs();
        _depositPreservingPermit(3 ether, RecoveryVault.PermitStatus.None);

        VaultVm.Log memory entry = _assertVaultEvent(keccak256("Deposited(address,uint256)"), 2);
        require(entry.topics[1] == bytes32(uint256(uint160(address(this)))), "wrong event owner");
        require(abi.decode(entry.data, (uint256)) == 3 ether, "wrong event amount");

        _depositPreservingPermit(0, RecoveryVault.PermitStatus.None);
    }

    function testNonOwnerDepositRevertsWithoutBalanceOrEventChange() public {
        vault.deposit{value: 1 ether}();
        uint256 beforeBalance = address(vault).balance;
        VM.deal(RECIPIENT, 2 ether);

        VM.recordLogs();
        VM.prank(RECIPIENT);
        VM.expectRevert(RecoveryVault.NotOwner.selector);
        vault.deposit{value: 2 ether}();

        require(address(vault).balance == beforeBalance, "non-owner deposit changed vault balance");
        require(VM.getRecordedLogs().length == 0, "non-owner deposit emitted an event");
    }

    function testPlainTransferRejectsEvenFromOwner() public {
        vault.deposit{value: 1 ether}();
        uint256 beforeBalance = address(vault).balance;

        VM.recordLogs();
        (bool success,) = address(vault).call{value: 2 ether}("");

        require(!success, "vault accepted plain ETH");
        require(address(vault).balance == beforeBalance, "plain transfer changed vault balance");
        require(VM.getRecordedLogs().length == 0, "plain transfer emitted an event");
    }

    function testFirstGrantMatchesCurrentPermitAndEvent() public {
        (,,, RecoveryVault.PermitStatus initialStatus) = vault.currentPermit();
        require(initialStatus == RecoveryVault.PermitStatus.None, "permit should start as None");

        uint256 expiry = block.timestamp + 1 days;
        VM.recordLogs();
        vault.setPermit(OPERATOR, expiry);

        (uint256 id,,,) = vault.currentPermit();
        require(id != 0, "granted ID is zero");
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Active);
        _assertPermitGranted(id, OPERATOR, expiry);
    }

    function testNonOwnerCannotIssuePermit() public {
        uint256 expiry = block.timestamp + 1 days;
        VM.recordLogs();
        VM.prank(RECIPIENT);
        VM.expectRevert(RecoveryVault.NotOwner.selector);
        vault.setPermit(OPERATOR, expiry);

        (,,, RecoveryVault.PermitStatus status) = vault.currentPermit();
        require(status == RecoveryVault.PermitStatus.None, "non-owner created a permit");
        require(VM.getRecordedLogs().length == 0, "non-owner issue emitted an event");
    }

    function testInvalidIssueLeavesExpiredPermitUnchanged() public {
        (uint256 id, uint256 expiry) = _grantPermit();
        VM.warp(expiry);

        _assertInvalidPermitInputsRejected(expiry);
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Expired);
    }

    function testOwnerReplacesActivePermitForSameOperator() public {
        (uint256 previousId, uint256 expiry) = _grantPermit();

        uint256 newExpiry = expiry + 1 days;
        VM.recordLogs();
        vault.setPermit(OPERATOR, newExpiry);

        (uint256 newId,,,) = vault.currentPermit();
        require(newId != 0 && newId != previousId, "replacement did not issue a fresh ID");
        _assertCurrentPermit(newId, OPERATOR, newExpiry, RecoveryVault.PermitStatus.Active);

        VaultVm.Log memory entry = _assertVaultEvent(keccak256("PermitReplaced(uint256,uint256,address,uint256)"), 4);
        require(entry.topics[1] == bytes32(previousId), "wrong previous ID");
        require(entry.topics[2] == bytes32(newId), "wrong new ID");
        require(entry.topics[3] == bytes32(uint256(uint160(OPERATOR))), "wrong replacement operator");
        require(abi.decode(entry.data, (uint256)) == newExpiry, "wrong replacement expiry");
    }

    function testExpiresAtEqualityWithoutEventAndCanBeRegranted() public {
        (uint256 firstId, uint256 expiry) = _grantPermit();

        VM.recordLogs();
        VM.warp(expiry - 1);
        _assertCurrentPermit(firstId, OPERATOR, expiry, RecoveryVault.PermitStatus.Active);
        VM.warp(expiry);
        _assertCurrentPermit(firstId, OPERATOR, expiry, RecoveryVault.PermitStatus.Expired);
        require(VM.getRecordedLogs().length == 0, "expiry emitted an event");
        _depositPreservingPermit(1 ether, RecoveryVault.PermitStatus.Expired);

        uint256 nextExpiry = expiry + 1 days;
        VM.recordLogs();
        vault.setPermit(RECIPIENT, nextExpiry);

        (uint256 nextId,,,) = vault.currentPermit();
        require(nextId != 0 && nextId != firstId, "regrant did not issue a fresh ID");
        _assertCurrentPermit(nextId, RECIPIENT, nextExpiry, RecoveryVault.PermitStatus.Active);
        _assertPermitGranted(nextId, RECIPIENT, nextExpiry);
    }

    function testSelfDesignatedOwnerRecoversThroughPublicAction() public {
        uint256 expiry = block.timestamp + 1 days;
        vault.setPermit(address(this), expiry);

        (uint256 id,,,) = vault.currentPermit();
        require(id != 0, "self-designated permit has no ID");
        _assertCurrentPermit(id, address(this), expiry, RecoveryVault.PermitStatus.Active);

        vault.deposit{value: 1 ether}();
        uint256 recipientBefore = RECIPIENT.balance;
        vault.recover(id);

        require(RECIPIENT.balance == recipientBefore + 1 ether, "recipient did not receive owner's recovery");
        require(address(vault).balance == 0, "vault retained funds");
        _assertCurrentPermit(id, address(this), expiry, RecoveryVault.PermitStatus.Consumed);
    }

    function testInvalidReplacementLeavesActivePermitUnchanged() public {
        uint256 nowAt = 1 days;
        VM.warp(nowAt);
        (uint256 id, uint256 expiry) = _fundPermit();

        _assertInvalidPermitInputsRejected(nowAt);
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Active);
    }

    function testOwnerRevokesActivePermitAndKeepsStatusThroughExpiry() public {
        (uint256 id, uint256 expiry) = _grantPermit();

        VM.recordLogs();
        vault.revokePermit();

        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Revoked);
        VM.warp(expiry);
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Revoked);
        VM.warp(expiry + 1);
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Revoked);

        VaultVm.Log memory entry = _assertVaultEvent(keccak256("PermitRevoked(uint256)"), 2);
        require(entry.topics[1] == bytes32(id), "wrong revoked ID");
        require(entry.data.length == 0, "unexpected revocation event data");
    }

    function testOwnerCanGrantFreshPermitBeforeRevokedPermitExpiry() public {
        (uint256 revokedId, uint256 expiry) = _grantPermit();
        vault.revokePermit();
        _depositPreservingPermit(1 ether, RecoveryVault.PermitStatus.Revoked);

        VM.recordLogs();
        uint256 newExpiry = expiry + 1 days;
        vault.setPermit(RECIPIENT, newExpiry);

        (uint256 newId,,,) = vault.currentPermit();
        require(newId != 0 && newId != revokedId, "grant reused revoked ID");
        _assertCurrentPermit(newId, RECIPIENT, newExpiry, RecoveryVault.PermitStatus.Active);
        _assertPermitGranted(newId, RECIPIENT, newExpiry);
    }

    function testNonOwnerCannotReplaceOrRevokeActivePermit() public {
        (uint256 id, uint256 expiry) = _fundPermit();

        VM.recordLogs();
        VM.prank(OPERATOR);
        VM.expectRevert(RecoveryVault.NotOwner.selector);
        vault.setPermit(OPERATOR, expiry + 1 days);

        VM.prank(OPERATOR);
        VM.expectRevert(RecoveryVault.NotOwner.selector);
        vault.revokePermit();

        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Active);
        require(address(vault).balance == 1 ether, "non-owner changed balance");
        require(VM.getRecordedLogs().length == 0, "non-owner action emitted an event");
    }

    function testRevocationRejectsNoneExpiredAndRevokedPermits() public {
        vault.deposit{value: 1 ether}();
        _assertInactiveRevokeIsRejected();

        (, uint256 expiry) = _grantPermit();
        VM.warp(expiry);
        _assertInactiveRevokeIsRejected();

        vault.setPermit(OPERATOR, expiry + 1 days);
        vault.revokePermit();
        _assertInactiveRevokeIsRejected();
    }

    function testOperatorRecoversEntireActualBalance() public {
        (uint256 id, uint256 expiry) = _fundPermit();
        _depositPreservingPermit(2 ether, RecoveryVault.PermitStatus.Active);
        VM.deal(address(vault), address(vault).balance + 1 ether);
        require(address(vault).balance == 4 ether, "wrong vault fixture balance");

        uint256 recipientBefore = RECIPIENT.balance;
        VM.recordLogs();
        VM.prank(OPERATOR);
        vault.recover(id);

        require(RECIPIENT.balance == recipientBefore + 4 ether, "recipient did not receive full balance");
        require(address(vault).balance == 0, "vault retained funds");
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Consumed);

        VaultVm.Log memory entry = _assertVaultEvent(keccak256("Recovered(uint256,address,address,uint256)"), 4);
        require(entry.topics[1] == bytes32(id), "wrong recovered permit ID");
        require(entry.topics[2] == bytes32(uint256(uint160(OPERATOR))), "wrong recovery operator");
        require(entry.topics[3] == bytes32(uint256(uint160(RECIPIENT))), "wrong recovery recipient");
        require(abi.decode(entry.data, (uint256)) == 4 ether, "wrong recovery amount");
    }

    function testConsumedPermitCannotRecoverAfterRefill() public {
        (uint256 id, uint256 expiry) = _fundPermit();

        VM.prank(OPERATOR);
        vault.recover(id);
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Consumed);
        _depositPreservingPermit(2 ether, RecoveryVault.PermitStatus.Consumed);

        require(address(vault).balance == 2 ether, "wrong refilled balance");
        _assertRecoveryRejected(OPERATOR, id, RecoveryVault.PermitNotActive.selector);
        _assertInactiveRevokeIsRejected();
        uint256 recipientBefore = RECIPIENT.balance;

        uint256 newExpiry = expiry + 1 days;
        VM.recordLogs();
        vault.setPermit(OPERATOR, newExpiry);
        (uint256 newId,,,) = vault.currentPermit();
        require(newId != 0 && newId != id, "grant reused consumed ID");
        _assertCurrentPermit(newId, OPERATOR, newExpiry, RecoveryVault.PermitStatus.Active);
        _assertPermitGranted(newId, OPERATOR, newExpiry);

        VM.prank(OPERATOR);
        vault.recover(newId);

        require(address(vault).balance == 0, "new permit did not empty refilled vault");
        require(RECIPIENT.balance == recipientBefore + 2 ether, "new permit did not pay the recipient");
        _assertCurrentPermit(newId, OPERATOR, newExpiry, RecoveryVault.PermitStatus.Consumed);
    }

    function testRecoverySucceedsOneSecondBeforeExpiry() public {
        (uint256 id, uint256 expiry) = _fundPermit();
        uint256 recipientBefore = RECIPIENT.balance;
        VM.warp(expiry - 1);

        VM.prank(OPERATOR);
        vault.recover(id);

        require(address(vault).balance == 0, "vault retained funds before expiry");
        require(RECIPIENT.balance == recipientBefore + 1 ether, "recipient did not receive funds before expiry");
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Consumed);
    }

    function testRecoveryIsRejectedAtExpiry() public {
        (uint256 id, uint256 expiry) = _fundPermit();
        VM.warp(expiry);

        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Expired);
        _assertRecoveryRejected(OPERATOR, id, RecoveryVault.PermitNotActive.selector);
    }

    function testRecoveryIsRejectedOneSecondAfterExpiry() public {
        (uint256 id, uint256 expiry) = _fundPermit();
        VM.warp(expiry + 1);

        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Expired);
        _assertRecoveryRejected(OPERATOR, id, RecoveryVault.PermitNotActive.selector);
    }

    function testOwnerRecipientAndUnrelatedCannotRecover() public {
        (uint256 id,) = _fundPermit();

        _assertRecoveryRejected(address(this), id, RecoveryVault.NotOperator.selector);
        _assertRecoveryRejected(RECIPIENT, id, RecoveryVault.NotOperator.selector);
        _assertRecoveryRejected(UNRELATED, id, RecoveryVault.NotOperator.selector);
    }

    function testOperatorCannotRecoverWithUnknownOrSupersededId() public {
        (uint256 previousId, uint256 expiry) = _fundPermit();
        vault.setPermit(OPERATOR, expiry + 1 days);
        (uint256 currentId,,,) = vault.currentPermit();

        _assertRecoveryRejected(OPERATOR, currentId + 1, RecoveryVault.InvalidPermitId.selector);
        _assertRecoveryRejected(OPERATOR, previousId, RecoveryVault.InvalidPermitId.selector);
    }

    function testRecoveryIsRejectedWithNoPermitOrRevokedPermit() public {
        vault.deposit{value: 1 ether}();
        (uint256 emptyId,,,) = vault.currentPermit();
        _assertRecoveryRejected(OPERATOR, emptyId, RecoveryVault.PermitNotActive.selector);

        (uint256 revokedId,) = _grantPermit();
        vault.revokePermit();
        _assertRecoveryRejected(OPERATOR, revokedId, RecoveryVault.PermitNotActive.selector);
    }

    function testEmptyVaultLeavesPermitAvailableAfterFunding() public {
        (uint256 id, uint256 expiry) = _grantPermit();
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Active);

        _assertRecoveryRejected(OPERATOR, id, RecoveryVault.EmptyVault.selector);

        address recipient = vault.recoveryRecipient();
        uint256 recipientBefore = recipient.balance;
        vault.deposit{value: 1 ether}();
        VM.prank(OPERATOR);
        vault.recover(id);

        require(address(vault).balance == 0, "funded recovery did not empty vault");
        require(recipient.balance == recipientBefore + 1 ether, "funded recovery did not pay recipient");
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Consumed);
    }

    function testRejectingRecipientKeepsPermitActiveAndBalances() public {
        address recipient = address(new RejectingRecipient());
        vault = new RecoveryVault(recipient);
        VM.deal(recipient, 2 ether);
        (uint256 id, uint256 expiry) = _fundPermit();
        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Active);

        VM.expectCall(recipient, 1 ether, "", 1);
        _assertRecoveryRejected(OPERATOR, id, RecoveryVault.PayoutFailed.selector);
    }

    function _depositPreservingPermit(uint256 amount, RecoveryVault.PermitStatus expectedStatus) private {
        (uint256 id, address operator, uint256 expiry, RecoveryVault.PermitStatus status) = vault.currentPermit();
        require(status == expectedStatus, "wrong deposit fixture status");
        uint256 vaultBefore = address(vault).balance;

        vault.deposit{value: amount}();

        require(address(vault).balance == vaultBefore + amount, "wrong deposit balance change");
        _assertCurrentPermit(id, operator, expiry, status);
    }

    function _grantPermit() private returns (uint256 id, uint256 expiry) {
        expiry = block.timestamp + 1 days;
        vault.setPermit(OPERATOR, expiry);
        (id,,,) = vault.currentPermit();
    }

    function _fundPermit() private returns (uint256 id, uint256 expiry) {
        vault.deposit{value: 1 ether}();
        return _grantPermit();
    }

    function _assertInvalidPermitInputsRejected(uint256 nowAt) private {
        uint256 vaultBefore = address(vault).balance;
        VM.recordLogs();
        VM.expectRevert(RecoveryVault.InvalidOperator.selector);
        vault.setPermit(address(0), nowAt + 1 days);

        VM.expectRevert(RecoveryVault.InvalidExpiry.selector);
        vault.setPermit(OPERATOR, nowAt);

        VM.expectRevert(RecoveryVault.InvalidExpiry.selector);
        vault.setPermit(OPERATOR, nowAt - 1);

        require(address(vault).balance == vaultBefore, "invalid permit update changed balance");
        require(VM.getRecordedLogs().length == 0, "invalid permit update emitted an event");
    }

    function _assertRecoveryRejected(address caller, uint256 attemptId, bytes4 errorSelector) private {
        (uint256 id, address operator, uint256 expiry, RecoveryVault.PermitStatus status) = vault.currentPermit();
        uint256 vaultBefore = address(vault).balance;
        address recipient = vault.recoveryRecipient();
        uint256 recipientBefore = recipient.balance;

        VM.recordLogs();
        VM.prank(caller);
        VM.expectRevert(errorSelector);
        vault.recover(attemptId);

        _assertCurrentPermit(id, operator, expiry, status);
        require(address(vault).balance == vaultBefore, "refused recovery changed vault balance");
        require(recipient.balance == recipientBefore, "refused recovery changed recipient balance");
        require(VM.getRecordedLogs().length == 0, "refused recovery emitted an event");
    }

    function _assertInactiveRevokeIsRejected() private {
        (uint256 id, address operator, uint256 expiry, RecoveryVault.PermitStatus status) = vault.currentPermit();
        uint256 beforeBalance = address(vault).balance;

        VM.recordLogs();
        VM.expectRevert(RecoveryVault.PermitNotActive.selector);
        vault.revokePermit();

        _assertCurrentPermit(id, operator, expiry, status);
        require(address(vault).balance == beforeBalance, "refused revocation changed balance");
        require(VM.getRecordedLogs().length == 0, "refused revocation emitted an event");
    }

    function _assertCurrentPermit(
        uint256 expectedId,
        address expectedOperator,
        uint256 expectedExpiry,
        RecoveryVault.PermitStatus expectedStatus
    ) private view {
        (uint256 id, address operator, uint256 expiry, RecoveryVault.PermitStatus status) = vault.currentPermit();
        require(id == expectedId, "wrong permit ID");
        require(operator == expectedOperator, "wrong permit operator");
        require(expiry == expectedExpiry, "wrong permit expiry");
        require(status == expectedStatus, "wrong permit status");
    }

    function _assertVaultEvent(bytes32 signature, uint256 topicCount) private returns (VaultVm.Log memory entry) {
        VaultVm.Log[] memory logs = VM.getRecordedLogs();
        require(logs.length == 1, "expected exactly one vault event");
        entry = logs[0];
        require(entry.emitter == address(vault), "wrong vault event emitter");
        require(entry.topics.length == topicCount, "wrong vault event topic count");
        require(entry.topics[0] == signature, "wrong vault event signature");
    }

    function _assertPermitGranted(uint256 id, address operator, uint256 expiry) private {
        VaultVm.Log memory entry = _assertVaultEvent(keccak256("PermitGranted(uint256,address,uint256)"), 3);
        require(entry.topics[1] == bytes32(id), "wrong event permit ID");
        require(entry.topics[2] == bytes32(uint256(uint160(operator))), "wrong event operator");
        require(abi.decode(entry.data, (uint256)) == expiry, "wrong event expiry");
    }
}
