#!/bin/bash
# Security Audit Script for Spectra PT Bridge
# Run all security analysis tools and generate reports

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

REPORT_DIR="security-reports"
mkdir -p "$REPORT_DIR"

echo "============================================"
echo "Spectra PT Bridge Security Analysis"
echo "============================================"
echo ""

# 1. Slither Static Analysis
echo "[1/4] Running Slither static analysis..."
if command -v slither &> /dev/null; then
    slither . --exclude-dependencies \
        --json "$REPORT_DIR/slither-report.json" \
        --sarif "$REPORT_DIR/slither-report.sarif" \
        2>&1 | tee "$REPORT_DIR/slither-output.txt" || true
    echo "✓ Slither report saved to $REPORT_DIR/slither-report.json"
else
    echo "⚠ Slither not installed. Run: pip install slither-analyzer"
fi
echo ""

# 2. Foundry Invariant Tests
echo "[2/4] Running Foundry invariant tests..."
forge test --match-contract "Invariant" -vvv 2>&1 | tee "$REPORT_DIR/invariant-tests.txt" || true
echo "✓ Invariant test results saved to $REPORT_DIR/invariant-tests.txt"
echo ""

# 3. Foundry Fuzz Tests
echo "[3/4] Running Foundry fuzz tests..."
forge test --match-test "testFuzz" -vvv 2>&1 | tee "$REPORT_DIR/fuzz-tests.txt" || true
echo "✓ Fuzz test results saved to $REPORT_DIR/fuzz-tests.txt"
echo ""

# 4. Echidna Property Testing (if installed)
echo "[4/4] Running Echidna property tests..."
if command -v echidna &> /dev/null; then
    echo "Starting Echidna (this may take a while)..."
    timeout 300 echidna test/echidna/EchidnaPTBridge.sol \
        --contract EchidnaPTBridge \
        --config echidna.yaml \
        2>&1 | tee "$REPORT_DIR/echidna-output.txt" || true
    echo "✓ Echidna results saved to $REPORT_DIR/echidna-output.txt"
else
    echo "⚠ Echidna not installed. Run: brew install echidna"
fi
echo ""

# Summary
echo "============================================"
echo "Security Analysis Complete"
echo "============================================"
echo ""
echo "Reports generated in: $REPORT_DIR/"
echo ""
echo "Next steps:"
echo "1. Review slither-report.json for vulnerabilities"
echo "2. Check invariant-tests.txt for any failures"
echo "3. Review echidna-output.txt for property violations"
echo ""
echo "Key files to audit:"
echo "  - src/PTBridge.sol"
echo "  - src/adapters/AxelarMessenger.sol"
echo "  - src/libraries/BridgeMessages.sol"
echo "  - src/libraries/StellarAddressValidator.sol"
