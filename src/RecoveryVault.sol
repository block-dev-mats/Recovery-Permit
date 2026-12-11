// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

contract RecoveryVault {
    error InvalidRecoveryRecipient();
    error NotOwner();
    error InvalidOperator();
    error InvalidExpiry();
    error ActivePermitExists();

    event Deposited(address indexed owner, uint256 amount);
    event PermitGranted(uint256 indexed id, address indexed operator, uint256 expiry);

    enum PermitStatus {
        None,
        Active,
        Expired
    }

    struct Permit {
        uint256 id;
        address operator;
        uint256 expiry;
    }

    address public immutable owner;
    address public immutable recoveryRecipient;

    Permit private _permit;

    constructor(address recipient) {
        if (recipient == address(0)) revert InvalidRecoveryRecipient();

        owner = msg.sender;
        recoveryRecipient = recipient;
    }

    function deposit() external payable {
        _requireOwner();

        emit Deposited(msg.sender, msg.value);
    }

    function setPermit(address operator, uint256 expiry) external {
        _requireOwner();
        if (operator == address(0)) revert InvalidOperator();
        if (expiry <= block.timestamp) revert InvalidExpiry();
        if (_permitStatus() == PermitStatus.Active) revert ActivePermitExists();

        uint256 id = _permit.id + 1;
        _permit = Permit({id: id, operator: operator, expiry: expiry});
        emit PermitGranted(id, operator, expiry);
    }

    function currentPermit() external view returns (uint256 id, address operator, uint256 expiry, PermitStatus status) {
        return (_permit.id, _permit.operator, _permit.expiry, _permitStatus());
    }

    function _requireOwner() private view {
        if (msg.sender != owner) revert NotOwner();
    }

    function _permitStatus() private view returns (PermitStatus) {
        if (_permit.id == 0) return PermitStatus.None;
        return block.timestamp < _permit.expiry ? PermitStatus.Active : PermitStatus.Expired;
    }
}
