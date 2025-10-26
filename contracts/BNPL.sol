// SPDX-License-Identifier: MIT
pragma solidity ^0.8.20;

import "openzeppelin/contracts/access/Ownable.sol";
import "../interfaces/IMizan.sol";

contract BNPL is Ownable {
    enum RepaymentPlan {
        Immediately,
        ThirtyDayLumpSum,
        FourInstalments // over 60 days or every 2 weeks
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

    mapping(address => bool) public whitelistedTokens;
    mapping(address => address) public priceFeeds;
    mapping(uint256 => Loan) public loans;
    mapping(address => uint256[]) public userLoans;
    mapping(address => uint256) public outstandingLoans;
    mapping(uint256 => Merchant) public merchants;
    uint256 public loanCounter;
    uint256 public merchantCounter;
    uint256 public platformRevenue;

    address public loanToken;
    address public mizan;
    uint256 public constant LTV = 80; // 80% LTV
    uint256 public constant PLATFORM_FEE = 3; // 3% platform fee

    event LoanCreated(uint256 loanId, address borrower, uint256 amount, RepaymentPlan plan, uint256 merchantId);
    event LoanRepaid(uint256 loanId, uint256 totalPaid, uint256 nextPaymentDue, bool repaid);
    event CollateralWithdrawn(uint256 loanId);
    event MerchantAdded(uint256 merchantId, string name, address merchantAddress);
    event MerchantRemoved(uint256 merchantId);
    event MerchantEarningsWithdrawn(uint256 merchantId, uint256 amount);

    constructor(address _loanToken) Ownable() {
        loanToken = _loanToken;
        whitelistedTokens[loanToken] = true;
    }

    function whitelistToken(address token, address priceFeed) external onlyOwner {
        whitelistedTokens[token] = true;
        priceFeeds[token] = priceFeed;
    }

    function removeWhitelistedToken(address token) external onlyOwner {
        whitelistedTokens[token] = false;
        priceFeeds[token] = address(0);
    }

    function updateMizanAddress(address _mizan) external onlyOwner {
        mizan = _mizan;
    }

    function calculateLoanEligibility(address user, uint256 outstandingLoan) private view returns (uint256) {
        // support only loanToken for now. TODO
        // Assuming the stablecoins are 1:1
        uint256 mizanStake = IMizan(payable(mizan)).getStakedAmount(user);
        uint256 mizanDebt = IMizan(payable(mizan)).getBorrowedAmount(user);
        uint256 totalDebt = mizanDebt + outstandingLoan;
        uint256 maxLoanAmount = mizanStake > totalDebt ? mizanStake - totalDebt : 0;

        // TODO: This doesn't update the user's loan balance in Mizan
        // TODO: support uncolaterallised loans
        return maxLoanAmount;
    }

    function depositCollateralAndBorrow(uint256 merchantId, RepaymentPlan plan, uint256 loanAmount) external payable {
        // TODO: Replace msg.sender with tx.origin (safely) when adding EIP-7702 support
        require(merchantId < merchantCounter, "merchant does not exist");
        require(merchants[merchantId].active, "merchant inactive");

        uint256 outstandingLoan = outstandingLoans[msg.sender];
        if (plan != RepaymentPlan.Immediately) {
            uint256 loanEligibility = calculateLoanEligibility(msg.sender, outstandingLoan); 

            require(loanEligibility >= loanAmount, "Ineligible");

            outstandingLoan += loanAmount;
        }


        // Check if user has approved sufficient loan amount
        require(
            IERC20(loanToken).allowance(msg.sender, address(this)) >= loanAmount, "Insufficient allowance"
        );

        Loan storage loan = loans[loanCounter];
        loan.borrower = msg.sender;
        loan.loanToken = loanToken;
        loan.loanAmount = loanAmount;
        loan.merchantId = merchantId;
        loan.disbursedAt = block.timestamp;
        loan.repaymentPlan = plan;

        if (plan == RepaymentPlan.ThirtyDayLumpSum) {
            loan.nextPaymentDueAt = loan.disbursedAt + 30 days;
        } else if (plan == RepaymentPlan.FourInstalments) {
            loan.nextPaymentDueAt = loan.disbursedAt + 14 days;
            uint256 firstPayment = loan.loanAmount / 4;
            IERC20(loanToken).transferFrom(msg.sender, address(this), firstPayment);
            outstandingLoan -= firstPayment;

            loan.repaidAmount = firstPayment;
            uint256 platformFee = (firstPayment * PLATFORM_FEE) / 100;
            platformRevenue += platformFee;
        } else {
            IERC20(loanToken).transferFrom(msg.sender, address(this), loanAmount);
            loan.repaid = true;
            loan.repaidAmount = loanAmount;
            uint256 platformFee = (loanAmount * PLATFORM_FEE) / 100;
            platformRevenue += platformFee;
        }

        userLoans[msg.sender].push(loanCounter);
        outstandingLoans[msg.sender] += outstandingLoan;

        // Add earnings to merchant
        merchants[merchantId].totalEarnings += loanAmount;

        emit LoanCreated(loanCounter, msg.sender, loanAmount, plan, merchantId);

        loanCounter++;
    }

    function repayLoan(uint256 loanId) external {
        Loan storage loan = loans[loanId];
        require(!loan.repaid, "Already repaid");
        require(loan.loanAmount - loan.repaidAmount > 0, "Loan fully repaid");
        require(block.timestamp >= loan.nextPaymentDueAt, "Not due yet");

        uint256 amountToRepay;
        if (loan.repaymentPlan == RepaymentPlan.ThirtyDayLumpSum) {
            amountToRepay = loan.loanAmount;
        } else if (loan.repaymentPlan == RepaymentPlan.FourInstalments) {
            amountToRepay = loan.loanAmount / 4;
        }

        IERC20(loanToken).transferFrom(loan.borrower, address(this), amountToRepay);
        loan.repaidAmount += amountToRepay;

        if (loan.repaidAmount >= loan.loanAmount) {
            loan.repaid = true;

            outstandingLoans[loan.borrower] -= amountToRepay;

            uint256 platformFee = (loan.loanAmount * PLATFORM_FEE) / 100;
            platformRevenue += platformFee; // TODO: Transfer to Mizan's address
        } else {
            loan.nextPaymentDueAt += 14 days;
        }
        
        emit LoanRepaid(loanId, loan.repaidAmount, loan.nextPaymentDueAt, loan.repaid);
    }

    function addMerchant(string memory name) public {
        address merchantAddress = msg.sender;

        Merchant storage merchant = merchants[merchantCounter];
        merchant.name = name;
        merchant.merchantAddress = merchantAddress;
        merchant.totalEarnings = 0;
        merchant.nextWithdrawDate = block.timestamp + 30 days;
        merchant.active = true;

        emit MerchantAdded(merchantCounter, name, merchantAddress);
        merchantCounter++;
    }

    function removeMerchant(uint256 merchantId) external onlyOwner {
        require(merchantId < merchantCounter, "Merchant does not exist");
        require(merchants[merchantId].active, "Merchant already inactive");
        require(msg.sender == merchants[merchantId].merchantAddress, "Only merchant can delete account");

        merchants[merchantId].active = false;
        emit MerchantRemoved(merchantId);
    }

    function withdrawMerchantEarnings(uint256 merchantId) external {
        require(merchantId < merchantCounter, "Merchant does not exist");
        Merchant storage merchant = merchants[merchantId];
        require(merchant.active, "merchant inactive");
        require(msg.sender == merchant.merchantAddress, "Not merchant");
        require(block.timestamp >= merchant.nextWithdrawDate, "Too early to withdraw");
        require(merchant.totalEarnings > 0, "No earnings to withdraw");

        uint256 amountToWithdraw = getMerchantEarnings(merchantId);
        merchant.totalEarnings = 0;
        merchant.nextWithdrawDate = block.timestamp + 30 days;

        if (IERC20(loanToken).balanceOf(address(this)) < amountToWithdraw) {
            requestLoanFromMizan(merchantId);
        } else {
            IERC20(loanToken).transfer(merchant.merchantAddress, amountToWithdraw);
        }

        uint256 lpReward = (platformRevenue * 50) / 100;
        IMizan(payable(mizan)).disburseBNPLRevenue(lpReward);
        emit MerchantEarningsWithdrawn(merchantId, amountToWithdraw);
    }

    function requestLoanFromMizan(uint256 merchantId) internal {
        // Request loan from Mizan
        IMizan mizanContract = IMizan(payable(mizan));
        mizanContract.requestBnplLoan(merchantId);
    }

    function repayMizanLoan(uint256 amount) public onlyOwner  {
        IMizan(payable(mizan)).repayBnplLoan(amount);
    }

    function getOutstandingLoan(address user) public view returns (uint256) {
        return outstandingLoans[user];
    }

    function getMerchantEarnings(uint256 merchantId) public view returns (uint256) {
        require(merchantId < merchantCounter, "merchant does not exist");
        uint256 merchantEarnings = merchants[merchantId].totalEarnings;
        return merchantEarnings - (merchantEarnings * PLATFORM_FEE) / 100;
    }

    function getMerchantAddress(uint256 merchantId) public view returns (address) {
        require(merchantId < merchantCounter, "merchant does not exist");
        return merchants[merchantId].merchantAddress;
    }

    function getMerchant(uint256 merchantId) public view returns (Merchant memory) {
        require(merchantId < merchantCounter, "merchant does not exist");
        return merchants[merchantId];
    }
}