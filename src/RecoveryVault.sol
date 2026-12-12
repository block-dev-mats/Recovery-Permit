// SPDX-License-Identifier: UNLICENSED
pragma solidity 0.8.30;

contract RecoveryVault {
    error InvalidRecoveryRecipient();
    error NotOwner();
    error InvalidOperator();
    error InvalidExpiry();
    error PermitNotActive();
    error InvalidPermitId();
    error NotOperator();
    error EmptyVault();
    error PayoutFailed();

    event Deposited(address indexed owner, uint256 amount);
    event PermitGranted(uint256 indexed id, address indexed operator, uint256 expiry);
    event PermitReplaced(uint256 indexed previousId, uint256 indexed newId, address indexed operator, uint256 expiry);
    event PermitRevoked(uint256 indexed id);
    event Recovered(uint256 indexed id, address indexed operator, address indexed recipient, uint256 amount);

    enum PermitStatus {
        None,
        Active,
        Expired,
        Revoked,
        Consumed
    }

    struct Permit {
        uint256 id;
        address operator;
        PermitStatus status;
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

        uint256 previousId = _permit.id;
        bool replacesActive = _permitStatus() == PermitStatus.Active;
        uint256 id = previousId + 1;
        _permit = Permit({id: id, operator: operator, status: PermitStatus.Active, expiry: expiry});

        if (replacesActive) emit PermitReplaced(previousId, id, operator, expiry);
        else emit PermitGranted(id, operator, expiry);
    }

    function revokePermit() external {
        _requireOwner();
        if (_permitStatus() != PermitStatus.Active) revert PermitNotActive();

        _permit.status = PermitStatus.Revoked;
        emit PermitRevoked(_permit.id);
    }

    function recover(uint256 permitId) external {
        if (permitId != _permit.id) revert InvalidPermitId();
        if (_permitStatus() != PermitStatus.Active) revert PermitNotActive();
        if (msg.sender != _permit.operator) revert NotOperator();

        uint256 amount = address(this).balance;
        if (amount == 0) revert EmptyVault();

        _permit.status = PermitStatus.Consumed;
        (bool paid,) = payable(recoveryRecipient).call{value: amount}("");
        if (!paid) revert PayoutFailed();

        emit Recovered(permitId, msg.sender, recoveryRecipient, amount);
    }

    function currentPermit() external view returns (uint256 id, address operator, uint256 expiry, PermitStatus status) {
        return (_permit.id, _permit.operator, _permit.expiry, _permitStatus());
    }

    function _requireOwner() private view {
        if (msg.sender != owner) revert NotOwner();
    }

    function _permitStatus() private view returns (PermitStatus) {
        PermitStatus status = _permit.status;
        if (status == PermitStatus.Active && block.timestamp >= _permit.expiry) return PermitStatus.Expired;
        return status;
    }
}
