// SPDX-License-Identifier: MIT
pragma solidity ^0.8.26;

/// @title AgentPurse - ChainShift 2026 R1 vault skeleton (PS-02)
/// @notice One vault per agent. Owner funds it; the agent signs EIP-712 intents;
///         the contract decides by the numbers: pays, queues as PENDING, or reverts.
/// @dev MVP scope per the R1 deck: soft auto-approve cap, hard caps per payment /
///      day / vendor, 5-per-hour velocity guard (fixed 5-slot uint40 ring buffer,
///      pending included), payee allowlist, requestHash replay protection,
///      bitmap nonces, PENDING queue capped at 10 with owner approve/reject,
///      owner-paid gas on approve(), owner-only freeze and agent-key rotation.
///      Permissionless relay: the relayer is reimbursed an all-in fee bounded by
///      maxGasFee, only on settlement.
contract AgentPurse {
    // ---------- EIP-712 ----------
    bytes32 public constant DOMAIN_TYPEHASH =
        keccak256("EIP712Domain(string name,string version,uint256 chainId,address verifyingContract)");
    bytes32 public constant INTENT_TYPEHASH =
        keccak256("Intent(address payee,uint256 amount,bytes32 requestHash,uint256 maxGasFee,uint256 nonceWord,uint8 nonceBit,uint40 expiry)");
    bytes32 public immutable DOMAIN_SEPARATOR;

    struct Intent {
        address payee;
        uint256 amount;
        bytes32 requestHash;
        uint256 maxGasFee;
        uint256 nonceWord;
        uint8 nonceBit;
        uint40 expiry;
    }

    // ---------- state ----------
    address public owner;
    address public agentKey;
    bool public frozen;

    uint256 public softCap;            // auto-approve per-payment limit (wei)
    uint256 public hardCapPerPayment;  // absolute per-payment ceiling
    uint256 public dailyCap;           // rolling 24h ceiling
    uint256 public spentToday;
    uint40 public dayStart;

    bool public allowlistEnabled;
    mapping(address => bool) public payeeAllowed;
    mapping(address => uint256) public vendorCap;   // per-vendor budget (0 = uncapped)
    mapping(address => uint256) public vendorSpent;

    uint40[5] public slotTimestamps;   // velocity ring buffer (max 5 tx / rolling hour)
    uint8 public slotIndex;
    uint8 public constant VELOCITY_LIMIT = 5;

    struct Pending { address payee; uint256 amount; uint40 expiry; bool active; }
    mapping(bytes32 => Pending) public pending;      // requestHash => pending entry
    bytes32[10] public pendingQueue;                 // capped at 10
    uint8 public pendingCount;

    mapping(bytes32 => bool) public usedRequestHash; // server-issued hash, usable once
    mapping(uint256 => uint256) public nonceBitmap;  // Permit2-style parallel nonces

    bool private _locked;

    // ---------- events ----------
    event PaymentExecuted(bytes32 indexed requestHash, address indexed payee, uint256 amount, address indexed relayer, uint256 gasReimbursement);
    event PaymentPending(bytes32 indexed requestHash, address indexed payee, uint256 amount);
    event PendingApproved(bytes32 indexed requestHash);
    event PendingRejected(bytes32 indexed requestHash);
    event Frozen(bool frozen);
    event AgentKeyRotated(address indexed oldKey, address indexed newKey);
    event Deposited(address indexed from, uint256 amount);

    // ---------- modifiers ----------
    modifier onlyOwner() { require(msg.sender == owner, "not owner"); _; }
    modifier notFrozen() { require(!frozen, "frozen"); _; }
    modifier nonReentrant() { require(!_locked, "reentrant"); _locked = true; _; _locked = false; }

    constructor(address _owner, address _agentKey) {
        owner = _owner;
        agentKey = _agentKey;
        dayStart = uint40(block.timestamp);
        DOMAIN_SEPARATOR = keccak256(abi.encode(
            DOMAIN_TYPEHASH, keccak256("AgentPurse"), keccak256("1"), block.chainid, address(this)
        ));
    }

    receive() external payable { emit Deposited(msg.sender, msg.value); }

    // ---------- owner controls ----------
    function setCaps(uint256 _soft, uint256 _hardPerPayment, uint256 _daily) external onlyOwner {
        softCap = _soft; hardCapPerPayment = _hardPerPayment; dailyCap = _daily;
    }
    function setPayeeAllowed(address payee, bool ok) external onlyOwner { payeeAllowed[payee] = ok; }
    function setAllowlistEnabled(bool on) external onlyOwner { allowlistEnabled = on; }
    function setVendorCap(address payee, uint256 cap) external onlyOwner { vendorCap[payee] = cap; }
    function freeze(bool _frozen) external onlyOwner { frozen = _frozen; emit Frozen(_frozen); }
    function rotateAgentKey(address newKey) external onlyOwner {
        emit AgentKeyRotated(agentKey, newKey); agentKey = newKey;
    }

    // ---------- agent flow (permissionless relay) ----------
    function executeIntent(Intent calldata it, bytes calldata sig) external nonReentrant notFrozen {
        require(block.timestamp <= it.expiry, "intent expired");
        require(!usedRequestHash[it.requestHash], "requestHash used");
        require(_verifyAgent(it, sig), "bad signature");
        _useNonce(it.nonceWord, it.nonceBit);

        if (it.amount <= softCap) {
            _settle(it, msg.sender);
        } else {
            require(pendingCount < 10, "pending queue full");
            require(!pending[it.requestHash].active, "already pending");
            _rollDayIfNeeded();
            _velocityCheckAndRecord();          // pending counts toward velocity
            require(_underHardCaps(it.payee, it.amount), "over hard caps");
            pending[it.requestHash] = Pending(it.payee, it.amount, it.expiry, true);
            pendingQueue[pendingCount++] = it.requestHash;
            emit PaymentPending(it.requestHash, it.payee, it.amount);
        }
    }

    /// @notice Owner approves a queued intent and pays gas for the settlement.
    function approvePending(bytes32 requestHash) external nonReentrant notFrozen onlyOwner {
        Pending memory p = pending[requestHash];
        require(p.active, "not pending");
        require(block.timestamp <= p.expiry, "intent lapsed");
        Intent memory it = Intent(p.payee, p.amount, requestHash, 0, 0, 0, p.expiry);
        delete pending[requestHash];
        _removeFromQueue(requestHash);
        emit PendingApproved(requestHash);
        _settle(it, owner);
    }

    function rejectPending(bytes32 requestHash) external onlyOwner {
        require(pending[requestHash].active, "not pending");
        delete pending[requestHash];
        _removeFromQueue(requestHash);
        emit PendingRejected(requestHash);
    }

    // ---------- internals ----------
    function _settle(Intent memory it, address relayer) internal {
        _rollDayIfNeeded();
        _velocityCheckAndRecord();
        require(_underHardCaps(it.payee, it.amount), "over hard caps");
        require(address(this).balance >= it.amount, "vault underfunded");
        usedRequestHash[it.requestHash] = true;
        spentToday += it.amount;
        if (vendorCap[it.payee] > 0) vendorSpent[it.payee] += it.amount;

        uint256 gasReimbursement = 0;
        if (it.maxGasFee > 0 && relayer != owner) {
            uint256 cost = gasleft() * tx.gasprice;
            gasReimbursement = cost < it.maxGasFee ? cost : it.maxGasFee;
        }

        (bool ok,) = it.payee.call{value: it.amount}("");
        require(ok, "pay failed");
        if (gasReimbursement > 0) {
            (bool ok2,) = relayer.call{value: gasReimbursement}("");
            require(ok2, "reimburse failed");
        }
        emit PaymentExecuted(it.requestHash, it.payee, it.amount, relayer, gasReimbursement);
    }

    function _underHardCaps(address payee, uint256 amount) internal view returns (bool) {
        if (amount > hardCapPerPayment) return false;
        if (spentToday + amount > dailyCap) return false;
        if (allowlistEnabled && !payeeAllowed[payee]) return false;
        if (vendorCap[payee] > 0 && vendorSpent[payee] + amount > vendorCap[payee]) return false;
        return true;
    }

    function _velocityCheckAndRecord() internal {
        uint40 oldest = slotTimestamps[slotIndex];
        require(block.timestamp >= uint256(oldest) + 1 hours, "velocity: 5/hr");
        slotTimestamps[slotIndex] = uint40(block.timestamp);
        slotIndex = uint8((slotIndex + 1) % VELOCITY_LIMIT);
    }

    function _rollDayIfNeeded() internal {
        if (block.timestamp >= uint256(dayStart) + 1 days) {
            dayStart = uint40(block.timestamp);
            spentToday = 0;
        }
    }

    function _useNonce(uint256 word, uint8 bit_) internal {
        uint256 mask = 1 << bit_;
        require(nonceBitmap[word] & mask == 0, "nonce used");
        nonceBitmap[word] |= mask;
    }

    function _removeFromQueue(bytes32 requestHash) internal {
        for (uint8 i = 0; i < pendingCount; i++) {
            if (pendingQueue[i] == requestHash) {
                pendingQueue[i] = pendingQueue[pendingCount - 1];
                delete pendingQueue[pendingCount - 1];
                pendingCount--;
                return;
            }
        }
    }

    function _verifyAgent(Intent calldata it, bytes calldata sig) internal view returns (bool) {
        bytes32 digest = keccak256(abi.encodePacked("\x19\x01", DOMAIN_SEPARATOR, keccak256(abi.encode(
            INTENT_TYPEHASH, it.payee, it.amount, it.requestHash, it.maxGasFee, it.nonceWord, it.nonceBit, it.expiry
        ))));
        require(sig.length == 65, "sig len");
        bytes32 r; bytes32 s; uint8 v;
        assembly {
            r := calldataload(sig.offset)
            s := calldataload(add(sig.offset, 32))
            v := byte(0, calldataload(add(sig.offset, 64)))
        }
        return ecrecover(digest, v, r, s) == agentKey;
    }
}
