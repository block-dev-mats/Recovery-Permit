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
    function recordLogs() external;
    function getRecordedLogs() external returns (Log[] memory);
}

contract RecoveryVaultTest {
    VaultVm private constant VM = VaultVm(address(uint160(uint256(keccak256("hevm cheat code")))));
    address private constant RECIPIENT = address(0xBEEF);
    address private constant OPERATOR = address(0xCAFE);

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
        uint256 beforeBalance = address(vault).balance;

        VM.recordLogs();
        vault.deposit{value: 3 ether}();

        require(address(vault).balance == beforeBalance + 3 ether, "vault did not receive full deposit");
        VaultVm.Log[] memory logs = VM.getRecordedLogs();
        require(logs.length == 1, "expected one deposit event");
        require(logs[0].emitter == address(vault), "wrong deposit event emitter");
        require(logs[0].topics.length == 2, "wrong deposit event topics");
        require(logs[0].topics[0] == keccak256("Deposited(address,uint256)"), "wrong event signature");
        require(logs[0].topics[1] == bytes32(uint256(uint160(address(this)))), "wrong event owner");
        require(abi.decode(logs[0].data, (uint256)) == 3 ether, "wrong event amount");
    }

    function testOwnerCanDepositZero() public {
        vault.deposit{value: 1 ether}();
        uint256 beforeBalance = address(vault).balance;

        vault.deposit();

        require(address(vault).balance == beforeBalance, "zero deposit changed balance");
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
        uint256 expiry = block.timestamp + 1 days;
        vault.setPermit(OPERATOR, expiry);
        (uint256 id,,,) = vault.currentPermit();
        VM.warp(expiry);

        VM.recordLogs();
        VM.expectRevert(RecoveryVault.InvalidOperator.selector);
        vault.setPermit(address(0), expiry + 1 days);

        VM.expectRevert(RecoveryVault.InvalidExpiry.selector);
        vault.setPermit(OPERATOR, expiry);

        VM.expectRevert(RecoveryVault.InvalidExpiry.selector);
        vault.setPermit(OPERATOR, expiry - 1);

        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Expired);
        require(VM.getRecordedLogs().length == 0, "invalid issue emitted an event");
    }

    function testActivePermitStaysInPlace() public {
        uint256 expiry = block.timestamp + 1 days;
        vault.setPermit(OPERATOR, expiry);
        (uint256 id,,,) = vault.currentPermit();

        VM.recordLogs();
        VM.expectRevert(RecoveryVault.ActivePermitExists.selector);
        vault.setPermit(RECIPIENT, expiry + 1 days);

        _assertCurrentPermit(id, OPERATOR, expiry, RecoveryVault.PermitStatus.Active);
        require(VM.getRecordedLogs().length == 0, "blocked replacement emitted an event");
    }

    function testExpiresAtEqualityWithoutEventAndCanBeRegranted() public {
        uint256 expiry = block.timestamp + 1 days;
        vault.setPermit(OPERATOR, expiry);
        (uint256 firstId,,,) = vault.currentPermit();

        VM.recordLogs();
        VM.warp(expiry - 1);
        _assertCurrentPermit(firstId, OPERATOR, expiry, RecoveryVault.PermitStatus.Active);
        VM.warp(expiry);
        _assertCurrentPermit(firstId, OPERATOR, expiry, RecoveryVault.PermitStatus.Expired);
        require(VM.getRecordedLogs().length == 0, "expiry emitted an event");

        uint256 nextExpiry = expiry + 1 days;
        VM.recordLogs();
        vault.setPermit(RECIPIENT, nextExpiry);

        (uint256 nextId,,,) = vault.currentPermit();
        require(nextId != 0 && nextId != firstId, "regrant did not issue a fresh ID");
        _assertCurrentPermit(nextId, RECIPIENT, nextExpiry, RecoveryVault.PermitStatus.Active);
        _assertPermitGranted(nextId, RECIPIENT, nextExpiry);
    }

    function testOwnerCanSelfDesignateThroughSetPermit() public {
        uint256 expiry = block.timestamp + 1 days;
        vault.setPermit(address(this), expiry);

        (uint256 id,,,) = vault.currentPermit();
        require(id != 0, "self-designated permit has no ID");
        _assertCurrentPermit(id, address(this), expiry, RecoveryVault.PermitStatus.Active);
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

    function _assertPermitGranted(uint256 id, address operator, uint256 expiry) private {
        VaultVm.Log[] memory logs = VM.getRecordedLogs();
        require(logs.length == 1, "expected one grant event");
        require(logs[0].emitter == address(vault), "wrong grant event emitter");
        require(logs[0].topics.length == 3, "wrong grant event topics");
        require(logs[0].topics[0] == keccak256("PermitGranted(uint256,address,uint256)"), "wrong event signature");
        require(logs[0].topics[1] == bytes32(id), "wrong event permit ID");
        require(logs[0].topics[2] == bytes32(uint256(uint160(operator))), "wrong event operator");
        require(abi.decode(logs[0].data, (uint256)) == expiry, "wrong event expiry");
    }
}
