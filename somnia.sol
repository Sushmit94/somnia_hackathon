// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "@chainlink/contracts/src/v0.8/shared/interfaces/AggregatorV3Interface.sol";

contract Logic {
    using SafeERC20 for IERC20;

    IERC20 public paymentToken;
    address public owner; // ✅ owner added

    error InvalidDueDate();
    error InvalidAddress();
    error AlreadyRegistered();
    error NotRegistered();
    error InvalidAmount();
    error IncorrectPriceData();
    error AlreadyClaimed();
    error InvalidPoolState();
    error NoPayoutEligible();
    error DueDateExpired();

    constructor(
        address _tokenAddress,
        address _btcPriceFeed,
        address _ethPriceFeed
    ) {
        if (_tokenAddress == address(0)) revert InvalidAddress();
        owner = msg.sender; // ✅ deployer set as owner
        paymentToken = IERC20(_tokenAddress);

        priceFeeds[Asset.BTC] = AggregatorV3Interface(_btcPriceFeed);
        priceFeeds[Asset.ETH] = AggregatorV3Interface(_ethPriceFeed);
    }

    enum Asset {
        BTC,
        ETH
    }

    struct Cooperative {
        address wallet;
        Asset asset;
        uint256 dueDate;
        uint256 premiumPaid;
        bool isActive;
        bool hasClaimed;
    }

    address[] public allCooperatives;
    uint256 public constant CRASH_THRESHOLD = 15;

    event RegistryDone(address indexed coop, bool active);
    event PaymentofPremium(address indexed coop, uint256 amountPaid, bool active, Asset asset);
    event CrashTracking(address indexed coop, Asset asset);
    event PoolFunded(address indexed funder, uint256 amount);
    event PayoutTriggered(address user, uint256 usdc, uint256 coveragePercent, Asset asset);
    event CooperativeExpired(address user, Asset asset);

    mapping(address => Cooperative) public cooperatives;
    mapping(Asset => AggregatorV3Interface) public priceFeeds;
    mapping(address => uint256) public baseLinePrices;
    mapping(address => uint256) public userShares;
    uint256 public totalShares;

    modifier onlyOwner() {
        require(msg.sender == owner, "You are not the owner");
        _;
    }

    function registry(address _wallet, Asset _asset, uint256 _dueDate) external {
        if (_dueDate < block.timestamp + 90 days) revert InvalidDueDate();
        if (_wallet == address(0)) revert InvalidAddress();
        if (_dueDate <= block.timestamp) revert InvalidDueDate();
        if (cooperatives[_wallet].isActive) revert AlreadyRegistered();

        cooperatives[_wallet] = Cooperative({
            wallet: _wallet,
            asset: _asset,
            dueDate: _dueDate,
            premiumPaid: 0,
            isActive: true,
            hasClaimed: false
        });

        (, int256 currentPrice, , , ) = priceFeeds[_asset].latestRoundData();
        if (currentPrice <= 0) revert IncorrectPriceData();
        baseLinePrices[_wallet] = uint256(currentPrice);

        allCooperatives.push(_wallet);
        emit RegistryDone(_wallet, true);
    }

    function fundPool(uint256 _amount) external onlyOwner {
        if (_amount == 0) revert InvalidAmount();
        paymentToken.safeTransferFrom(msg.sender, address(this), _amount);
        emit PoolFunded(msg.sender, _amount);
    }

    function premiumPayment(uint256 _amount) external {
        if (_amount > paymentToken.balanceOf(msg.sender)) revert InvalidAmount();
        if (_amount == 0) revert InvalidAmount();
        if (!cooperatives[msg.sender].isActive) revert NotRegistered();

        paymentToken.safeTransferFrom(msg.sender, address(this), _amount);

        userShares[msg.sender] += _amount;
        totalShares += _amount;
        cooperatives[msg.sender].premiumPaid += _amount;

        emit PaymentofPremium(msg.sender, _amount, cooperatives[msg.sender].isActive, cooperatives[msg.sender].asset);
    }

    function withdrawPayout() external {
        Cooperative storage coop = cooperatives[msg.sender];

        if (block.timestamp >= coop.dueDate) {
            if (coop.isActive) {
                coop.isActive = false;
                emit CooperativeExpired(msg.sender, coop.asset);
            }
            revert DueDateExpired();
        }

        if (!coop.isActive) revert NotRegistered();
        if (coop.hasClaimed) revert AlreadyClaimed();
        if (userShares[msg.sender] == 0) revert InvalidAmount();
        if (totalShares == 0) revert InvalidPoolState();

        uint256 coveragePercentage = getCoveragePercentage(msg.sender);
        if (coveragePercentage == 0) revert NoPayoutEligible();

        uint256 currentTotalUnderlying = paymentToken.balanceOf(address(this));
        uint256 userCurrentBalance = (userShares[msg.sender] * currentTotalUnderlying) / totalShares;
        uint256 amountToWithdraw = (userCurrentBalance * coveragePercentage) / 100;

        coop.hasClaimed = true;
        coop.isActive = false;

        paymentToken.safeTransfer(msg.sender, amountToWithdraw);

        emit PayoutTriggered(msg.sender, amountToWithdraw, coveragePercentage, coop.asset);
    }

    function getCrashPercentage(address _user) public view returns (uint256) {
        Cooperative memory coop = cooperatives[_user];
        if (!coop.isActive || block.timestamp >= coop.dueDate) return 0;

        (, int256 currentPrice, , , ) = priceFeeds[coop.asset].latestRoundData();
        if (currentPrice <= 0) return 0;

        uint256 baseLinePrice = baseLinePrices[_user];
        if (baseLinePrice == 0) return 0;
        if (uint256(currentPrice) >= baseLinePrice) return 0;

        return ((baseLinePrice - uint256(currentPrice)) * 100) / baseLinePrice;
    }

    function isPriceCrashed(address _user) public view returns (bool) {
        return getCrashPercentage(_user) >= CRASH_THRESHOLD;
    }

    function getCoveragePercentage(address _user) public view returns (uint256) {
        uint256 crashPercentage = getCrashPercentage(_user);
        if (crashPercentage == 0) return 0;

        if (crashPercentage >= CRASH_THRESHOLD && crashPercentage < 50) {
            return 65;
        } else if (crashPercentage >= 50) {
            return 40;
        } else {
            return 0;
        }
    }

    function getCrashStatus(address _user)
        public
        view
        returns (uint256 crashPercentage, bool isCrashed, bool canClaim, bool isActive)
    {
        Cooperative memory coop = cooperatives[_user];
        uint256 crashPercent = getCrashPercentage(_user);
        bool isCrash = crashPercent >= CRASH_THRESHOLD;
        bool claimEligible =
            coop.isActive && !coop.hasClaimed && block.timestamp < coop.dueDate && coop.premiumPaid > 0 && isCrash;
        bool active = coop.isActive;

        return (crashPercent, isCrash, claimEligible, active);
    }
}
