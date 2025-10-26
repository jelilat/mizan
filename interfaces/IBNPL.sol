// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

interface IBNPL {
    // ====================
    // ENUMS & STRUCTS
    // ====================
    enum RepaymentPlan {
        Immediately,
        ThirtyDayLumpSum,
        FourInstalments
    }

    struct Merchant {
        string name;
        address merchantAddress;
        uint256 totalEarnings;
        uint256 nextWithdrawDate;
        bool active;
    }

    struct Loan {
        address borrower;
        address loanToken; 
        uint256 loanAmount;
        uint256 merchantId;
        uint256 disbursedAt;
        uint256 repaidAmount;
        RepaymentPlan repaymentPlan; 
        uint256 nextPaymentDueAt;
        bool repaid;
    }

    // ====================
    // EVENTS
    // ====================
    event LoanCreated(uint256 loanId, address borrower, uint256 amount);
    event LoanRepaid(uint256 loanId);
    event CollateralWithdrawn(uint256 loanId);
    event MerchantAdded(uint256 merchantId, string name, address merchantAddress);
    event MerchantRemoved(uint256 merchantId);
    event MerchantEarningsWithdrawn(uint256 merchantId, uint256 amount);

    // ====================
    // VIEW FUNCTIONS
    // ====================
    function whitelistedTokens(address token) external view returns (bool);
    function priceFeeds(address token) external view returns (address);
    function loans(uint256 loanId)
        external
        view
        returns (
            address borrower,
            address loanToken,
            uint256 loanAmount,
            uint256 merchantId,
            uint256 disbursedAt,
            uint256 repaidAmount,
            RepaymentPlan repaymentPlan,
            uint256 nextPaymentDueAt,
            bool repaid
        );
    function userLoans(address user, uint256 index) external view returns (uint256);
    function outstandingLoans(address user) external view returns (uint256);
    function merchants(uint256 merchantId)
        external
        view
        returns (
            string memory name,
            address merchantAddress,
            uint256 totalEarnings,
            uint256 nextWithdrawDate,
            bool active
        );
    function loanCounter() external view returns (uint256);
    function merchantCounter() external view returns (uint256);
    function platformRevenue() external view returns (uint256);
    function pyusd() external view returns (address);
    function mizan() external view returns (address);
    function LTV() external pure returns (uint256);
    function PLATFORM_FEE() external pure returns (uint256);

    function getOutstandingLoan(address user) external view returns (uint256);
    function getMerchantEarnings(uint256 merchantId) external view returns (uint256);
    function getMerchantAddress(uint256 merchantId) external view returns (address);

    // ====================
    // ADMIN FUNCTIONS
    // ====================
    function whitelistToken(address token, address priceFeed) external;
    function removeWhitelistedToken(address token) external;
    function updateMizanAddress(address _mizan) external;
    function addMerchant(string memory name, address merchantAddress) external;
    function removeMerchant(uint256 merchantId) external;
    function repayMizanLoan(uint256 amount) external;

    // ====================
    // MAIN LOGIC
    // ====================
    function depositCollateralAndBorrow(uint256 merchantId, RepaymentPlan plan, uint256 loanAmount) external payable;
    function repayLoan(uint256 loanId) external;
    function withdrawMerchantEarnings(uint256 merchantId) external;
}
