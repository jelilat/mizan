// SPDX-License-Identifier: MIT
pragma solidity ^0.8.19;

import "openzeppelin/contracts/access/Ownable.sol";
import "openzeppelin/contracts/token/ERC20/ERC20.sol";
import "openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import "../interfaces/IBNPL.sol";

contract MizanDepositToken is ERC20 {
    address public immutable mizan;

    constructor(address _mizan) ERC20("Mizan Deposit Token", "mDEPOSIT") {
        mizan = _mizan;
    }

    modifier onlyMizan() {
        require(msg.sender == mizan, "Not mizan");
        _;
    }

    function mint(address to, uint256 amount) external onlyMizan {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyMizan {
        _burn(from, amount);
    }

    function balanceOf(address account) public view override(ERC20) returns (uint256) {
        return super.balanceOf(account);
    }

    function _beforeTokenTransfer(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) {
            require(Mizan(payable(mizan)).isTransferAllowed(from, to, value), "transfer violates HF");
        }
        super._beforeTokenTransfer(from, to, value);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

contract MizanLoanToken is ERC20 {
    address public immutable mizan;
    error NonTransferable();

    constructor(address _mizan) ERC20("Mizan Loan Token", "mLOAN") {
        mizan = _mizan;
    }

    modifier onlyMizan() {
        require(msg.sender == mizan, "Not mizan");
        _;
    }

    function mint(address to, uint256 amount) external onlyMizan {
        _mint(to, amount);
    }

    function burn(address from, uint256 amount) external onlyMizan {
        _burn(from, amount);
    }

    function _beforeTokenTransfer(address from, address to, uint256 value) internal override {
        if (from != address(0) && to != address(0)) revert NonTransferable();
        super._beforeTokenTransfer(from, to, value);
    }

    function balanceOf(address account) public view override(ERC20) returns (uint256) {
        return super.balanceOf(account);
    }

    function decimals() public pure override returns (uint8) {
        return 6;
    }
}

contract Mizan is Ownable {
    // TODO: Properly calculate LP returns.
    using SafeERC20 for IERC20;

    // Events
    event Staked(address indexed user, uint256 amount, uint256 depositTokens);
    event Unstaked(address indexed user, uint256 amount, uint256 depositTokens);
    event LoanCreated(address indexed borrower, uint256 amount);
    event LoanRepaid(address indexed borrower, uint256 amount);

    // Token interfaces
    IERC20 public underlyingToken;
    MizanDepositToken public depositToken;
    MizanLoanToken public loanToken;

    // Flash loan state
    address public relayer;
    uint256 public profitSharePercentage = 10; // TODO: Make this configurable
    mapping(bytes32 => bool) public usedNonces;

    // Pool accounting
    uint256 public totalLiquidity;
    uint256 public totalLiquidityTokens;
    uint256 public constant LOAN_RESERVE_RATIO = 70; // 70% of total liquidity
    uint256 public constant MAX_LOAN_TO_COLLATERAL = 80; // 80% of collateral

    // BNPL state
    address public bnplContract;
    uint256 public bnplLoans;
    uint256 public bnplRevenue;

    constructor(address _underlyingToken, address _bnplContract) Ownable() {
        require(_underlyingToken != address(0), "Invalid underlying token");
        // require(_relayer != address(0), "Invalid relayer address");

        // Deploy tokens
        depositToken = new MizanDepositToken(address(this));
        loanToken = new MizanLoanToken(address(this));

        underlyingToken = IERC20(_underlyingToken);
        // relayer = _relayer;
        bnplContract = _bnplContract;
    }

    function isTransferAllowed(address from, address to, uint256 amount) external view returns (bool) {
        // simulate the transfer and ensure both addresses stay healthy
        uint256 fromCollateral = depositToken.balanceOf(from);
        uint256 fromDebt = loanToken.balanceOf(from);
        uint256 toCollateral = depositToken.balanceOf(to);
        uint256 toDebt = loanToken.balanceOf(to);

        // pretend transfer happens
        fromCollateral = fromCollateral - amount;
        toCollateral = toCollateral + amount;

        // check health factors remain >= 1
        bool fromHealthy = (fromDebt == 0) || (fromCollateral * 1e18 / fromDebt >= 1e18);
        bool toHealthy = (toDebt == 0) || (toCollateral * 1e18 / toDebt >= 1e18);
        return fromHealthy && toHealthy;
    }


    function stake(uint256 amount) public {
        require(amount > 0, "Invalid amount");

        // Calculate deposit tokens to mint based on pool ratio
        uint256 depositTokens;
        if (totalLiquidity == 0) {
            depositTokens = amount;
        } else {
            depositTokens = (amount * totalLiquidityTokens) / totalLiquidity;
        }

        // Update pool accounting
        totalLiquidity += amount;
        totalLiquidityTokens += depositTokens;

        // Transfer tokens and mint deposit tokens
        underlyingToken.safeTransferFrom(msg.sender, address(this), amount);
        depositToken.mint(msg.sender, depositTokens);

        emit Staked(msg.sender, amount, depositTokens);
    }

    function unstake(uint256 tokenAmount) public {
        require(tokenAmount > 0, "Invalid amount");
        uint256 _stake = depositToken.balanceOf(msg.sender);
        require(_stake >= tokenAmount, "Insufficient deposit tokens");

        // Check for outstanding loans
        uint256 outstandingLoan = getBorrowedAmount(msg.sender);
        if (outstandingLoan != 0) {
            require(
                ((_stake - outstandingLoan ) * MAX_LOAN_TO_COLLATERAL) / 100 >= tokenAmount, "Outstanding loans"
            );
        } 

        // Calculate withdrawal amount based on pool ratio
        uint256 withdrawAmount = (tokenAmount * (totalLiquidity + bnplRevenue)) / totalLiquidityTokens;
        require(withdrawAmount > 0, "Zero withdrawal amount");

        // Update pool accounting
        totalLiquidity -= withdrawAmount;
        totalLiquidityTokens -= tokenAmount;

        // Burn deposit tokens and transfer underlying tokens
        depositToken.burn(msg.sender, tokenAmount);
        underlyingToken.safeTransfer(msg.sender, withdrawAmount);

        emit Unstaked(msg.sender, withdrawAmount, tokenAmount);
    }

    function requestLoan(uint256 amount) public {
        require(amount > 0, "Invalid amount");

        // Calculate available loan reserve
        uint256 availableLoanReserve = (totalLiquidity * LOAN_RESERVE_RATIO) / 100;
        uint256 currentLoans = loanToken.totalSupply();
        require(amount <= availableLoanReserve - currentLoans, "Amount exceeds loan reserve");

        // Calculate maximum loan based on deposit tokens
        address borrower = msg.sender;
        uint256 totalStaked = depositToken.balanceOf(borrower);
        uint256 totalBorrowed = loanToken.balanceOf(borrower);
        require(totalStaked >= totalBorrowed, "Borrowed exceeds staked");

        // Calculate maximum borrowable amount based on LTV
        uint256 maxBorrowable = (totalStaked * MAX_LOAN_TO_COLLATERAL) / 100;
        require(amount + totalBorrowed <= maxBorrowable, "Insufficient collateral");

        require(underlyingToken.balanceOf(address(this)) >= amount, "Insufficient liquidity");

        // Mint loan token and transfer underlying token
        loanToken.mint(borrower, amount);
        underlyingToken.safeTransfer(borrower, amount);

        emit LoanCreated(borrower, amount);
    }

    function repayLoan(uint256 amount) public {
        require(amount > 0, "Invalid amount");
        address borrower = msg.sender;
        require(loanToken.balanceOf(borrower) >= amount, "Insufficient loan balance");

        // Transfer repayment
        underlyingToken.safeTransferFrom(borrower, address(this), amount);

        // Burn loan token
        loanToken.burn(borrower, amount);

        emit LoanRepaid(borrower, amount);
    }

    function updateRelayer(address _relayer) public onlyOwner {
        require(_relayer != address(0), "Invalid relayer address");
        relayer = _relayer;
    }

    function updateProfitSharePercentage(uint256 _percentage) public onlyOwner {
        require(_percentage <= 100, "Invalid percentage");
        profitSharePercentage = _percentage;
    }

    function setBnplContract(address _bnplContract) public onlyOwner {
        require(_bnplContract != address(0), "Invalid BNPL contract address");
        bnplContract = _bnplContract;
    }

    // View functions
    function getStakedAmount(address user) public view returns (uint256) {
        return depositToken.balanceOf(user);
    }

    function getBorrowedAmount(address user) public view returns (uint256) {
        return loanToken.balanceOf(user);
    }

    function getPoolStats()
        external
        view
        returns (uint256 _totalLiquidity, uint256 _availableLoanReserve, uint256 _totalLiquidityTokens)
    {
        uint256 availableLoanReserve = (totalLiquidity * LOAN_RESERVE_RATIO) / 100;
        uint256 currentLoans = loanToken.totalSupply();
        return (totalLiquidity, availableLoanReserve - currentLoans, totalLiquidityTokens);
    }

    function requestBnplLoan(uint256 merchantId) external {
        require(msg.sender == bnplContract, "Not bnpl contract");

        // get merchant earnings from bnplContract
        uint256 merchantEarnings = IBNPL(bnplContract).getMerchantEarnings(merchantId);
        address merchantAddress = IBNPL(bnplContract).getMerchantAddress(merchantId);

        // Use only 50% of the liquidity for BNPL
        uint256 liquidityToUse = (totalLiquidity * 50) / 100;
        require(liquidityToUse >= merchantEarnings, "Insufficient liquidity");

        underlyingToken.transfer(merchantAddress, merchantEarnings);
        bnplLoans += merchantEarnings;
    }

    function repayBnplLoan(uint256 amount) external {
        require(amount > 0, "Invalid amount");
        require(msg.sender == bnplContract, "Not bnpl contract");

        underlyingToken.transferFrom(msg.sender, address(this), amount);
        // TODO: Fix revenue record
        bnplLoans -= amount;
    }

    function disburseBNPLRevenue(uint256 amount) external {
        require(amount > 0, "Invalid amount");
        IERC20(underlyingToken).safeTransferFrom(msg.sender, address(this), amount);
        bnplRevenue += amount;
    }

    // Allow contract to receive ETH
    receive() external payable {}
}