#!/usr/bin/env bash
# coverage.sh - Zig test coverage analysis for tix
# Uses zig's built-in test runner with verbose output to track which tests
# exercise which code paths, then reports untested public API surface.

set -euo pipefail
cd "$(dirname "$0")/.."

ZIG="${ZIG:-zig}"
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
BOLD='\033[1m'
NC='\033[0m'

echo -e "${BOLD}tix test coverage analysis${NC}"
echo "════════════════════════════════════════════"

# Step 1: Run tests with summary
echo -e "\n${BOLD}Running tests...${NC}"
TEST_OUTPUT=$($ZIG build test --summary all 2>&1)
echo "$TEST_OUTPUT"

# Extract pass/fail counts
TOTAL=$(echo "$TEST_OUTPUT" | grep -oE '[0-9]+/[0-9]+ tests passed' | head -1)
echo -e "\n${BOLD}Test results:${NC} $TOTAL"

# Step 2: Analyze public API coverage
echo -e "\n${BOLD}Public API coverage analysis${NC}"
echo "────────────────────────────────────────────"

# Extract all public functions from store.zig
echo -e "\n${BOLD}store.zig public functions:${NC}"
PUB_FNS=$(grep -n 'pub fn ' src/store.zig | grep -v '^\s*//' || true)
TESTED=0
TOTAL_PUB=0

while IFS= read -r line; do
    [ -z "$line" ] && continue
    TOTAL_PUB=$((TOTAL_PUB + 1))
    FN_NAME=$(echo "$line" | sed 's/.*pub fn \([a-zA-Z_]*\).*/\1/')
    LINE_NUM=$(echo "$line" | cut -d: -f1)

    # Check if this function is called in tests
    if grep -q "$FN_NAME" src/tests.zig 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} ${FN_NAME} (line $LINE_NUM)"
        TESTED=$((TESTED + 1))
    else
        echo -e "  ${RED}✗${NC} ${FN_NAME} (line $LINE_NUM) ${RED}NOT TESTED${NC}"
    fi
done <<< "$PUB_FNS"

if [ $TOTAL_PUB -gt 0 ]; then
    PCT=$((TESTED * 100 / TOTAL_PUB))
    echo -e "\n  Coverage: ${BOLD}$TESTED/$TOTAL_PUB${NC} public functions tested (${BOLD}${PCT}%${NC})"
fi

# Step 3: Analyze ids.zig
echo -e "\n${BOLD}ids.zig public functions:${NC}"
IDS_FNS=$(grep -n 'pub fn ' src/ids.zig | grep -v '^\s*//' || true)
IDS_TESTED=0
IDS_TOTAL=0

while IFS= read -r line; do
    [ -z "$line" ] && continue
    IDS_TOTAL=$((IDS_TOTAL + 1))
    FN_NAME=$(echo "$line" | sed 's/.*pub fn \([a-zA-Z_]*\).*/\1/')
    LINE_NUM=$(echo "$line" | cut -d: -f1)

    if grep -q "$FN_NAME" src/tests.zig 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} ${FN_NAME} (line $LINE_NUM)"
        IDS_TESTED=$((IDS_TESTED + 1))
    else
        echo -e "  ${RED}✗${NC} ${FN_NAME} (line $LINE_NUM) ${RED}NOT TESTED${NC}"
    fi
done <<< "$IDS_FNS"

if [ $IDS_TOTAL -gt 0 ]; then
    PCT=$((IDS_TESTED * 100 / IDS_TOTAL))
    echo -e "\n  Coverage: ${BOLD}$IDS_TESTED/$IDS_TOTAL${NC} public functions tested (${BOLD}${PCT}%${NC})"
fi

# Step 4: Analyze error paths
echo -e "\n${BOLD}Error path coverage:${NC}"
echo "────────────────────────────────────────────"

ERRORS=$(grep -oE 'StoreError\.\w+' src/store.zig | sort -u)
ERR_TESTED=0
ERR_TOTAL=0

while IFS= read -r err; do
    [ -z "$err" ] && continue
    ERR_TOTAL=$((ERR_TOTAL + 1))
    if grep -q "$err" src/tests.zig 2>/dev/null; then
        echo -e "  ${GREEN}✓${NC} $err"
        ERR_TESTED=$((ERR_TESTED + 1))
    else
        echo -e "  ${RED}✗${NC} $err ${RED}NOT TESTED${NC}"
    fi
done <<< "$ERRORS"

if [ $ERR_TOTAL -gt 0 ]; then
    PCT=$((ERR_TESTED * 100 / ERR_TOTAL))
    echo -e "\n  Coverage: ${BOLD}$ERR_TESTED/$ERR_TOTAL${NC} error paths tested (${BOLD}${PCT}%${NC})"
fi

# Step 5: Check CLI commands tested (from main.zig)
echo -e "\n${BOLD}CLI command coverage (main.zig):${NC}"
echo "────────────────────────────────────────────"
CMDS="init add list show edit status comment assign dep ready search"
CMD_NOTE="${YELLOW}(CLI tests require integration testing)${NC}"

for cmd in $CMDS; do
    echo -e "  ${YELLOW}~${NC} $cmd $CMD_NOTE"
done

echo -e "\n  ${YELLOW}Note:${NC} CLI commands use die()/exit() which can't be unit tested."
echo -e "  Consider adding integration tests via shell scripts."

# Step 6: Summary
echo -e "\n${BOLD}════════════════════════════════════════════${NC}"
ALL_TESTED=$((TESTED + IDS_TESTED + ERR_TESTED))
ALL_TOTAL=$((TOTAL_PUB + IDS_TOTAL + ERR_TOTAL))
if [ $ALL_TOTAL -gt 0 ]; then
    ALL_PCT=$((ALL_TESTED * 100 / ALL_TOTAL))
    echo -e "${BOLD}Overall API coverage: $ALL_TESTED/$ALL_TOTAL (${ALL_PCT}%)${NC}"
fi
echo ""
