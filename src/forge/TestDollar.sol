// SPDX-License-Identifier: MIT
pragma solidity 0.8.27;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";

/// @title TestDollar
/// @notice Test dollars for Plyra pools on Avalanche Fuji. No value, no redemption, testnet only.
/// @dev    The only way to create supply is the faucet: each address may claim CLAIM_AMOUNT once per
///         CLAIM_COOLDOWN, and all claims together are capped at DAILY_CAP per UTC day. There is no
///         owner, no privileged mint and no burn(from): nobody can create or destroy someone else's
///         balance. Six decimals, like the dollar stablecoins a pool would settle in on mainnet.
contract TestDollar is ERC20 {
    uint256 public constant CLAIM_AMOUNT = 25_000e6;
    uint256 public constant CLAIM_COOLDOWN = 1 days;
    uint256 public constant DAILY_CAP = 5_000_000e6;

    mapping(address account => uint256 timestamp) public lastClaimAt;
    mapping(uint256 utcDay => uint256 amount) public claimedOnDay;

    event Claimed(address indexed account, uint256 amount, uint256 nextClaimAt);

    error ClaimTooSoon(uint256 nextClaimAt);
    error DailyCapReached(uint256 utcDay);

    constructor() ERC20("Plyra Test Dollar", "tUSD") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    /// @notice Mint CLAIM_AMOUNT test dollars to the caller, at most once per CLAIM_COOLDOWN.
    // A faucet cooldown of a day; validator timestamp skew of seconds does not matter.
    // slither-disable-next-line timestamp
    function claim() external returns (uint256) {
        uint256 next = nextClaimAt(msg.sender);
        if (block.timestamp < next) revert ClaimTooSoon(next);
        uint256 today = block.timestamp / 1 days;
        uint256 claimed = claimedOnDay[today] + CLAIM_AMOUNT;
        if (claimed > DAILY_CAP) revert DailyCapReached(today);
        claimedOnDay[today] = claimed;
        lastClaimAt[msg.sender] = block.timestamp;
        _mint(msg.sender, CLAIM_AMOUNT);
        emit Claimed(msg.sender, CLAIM_AMOUNT, block.timestamp + CLAIM_COOLDOWN);
        return CLAIM_AMOUNT;
    }

    /// @return The first timestamp at which `account` may claim (0 when it never claimed).
    // Zero is the never-claimed sentinel.
    // slither-disable-next-line incorrect-equality,timestamp
    function nextClaimAt(address account) public view returns (uint256) {
        uint256 last = lastClaimAt[account];
        return last == 0 ? 0 : last + CLAIM_COOLDOWN;
    }
}
