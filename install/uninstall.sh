#!/usr/bin/env bash
# Removes the launchd agent and the MoneyMoney extension installed by install.sh.
# Leaves your config (~/.config/pp-bridge) and the compiled binary in place;
# pass --purge to remove those too.
set -euo pipefail

LABEL="de.beutner.pp-bridge"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
APPSUP="$HOME/Library/Application Support/pp-bridge"
CONFIG_DIR="$HOME/.config/pp-bridge"
EXT_SANDBOX="$HOME/Library/Containers/com.moneymoney-app.retail/Data/Library/Application Support/MoneyMoney/Extensions"
EXT_DIRECT="$HOME/Library/Application Support/MoneyMoney/Extensions"

echo "Stopping and removing launchd agent..."
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
rm -f "$PLIST"

# Remove keychain items: trusted cert + identity (cert/key) + token.
echo "Removing keychain items (cert, identity, token)..."
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
[[ -f "$APPSUP/cert.pem" ]] && security remove-trusted-cert "$APPSUP/cert.pem" 2>/dev/null || true
security delete-identity -c "$LABEL" "$KEYCHAIN" 2>/dev/null || true
security delete-certificate -c "$LABEL" "$KEYCHAIN" 2>/dev/null || true
security delete-generic-password -s "$LABEL" -a token "$KEYCHAIN" 2>/dev/null || true

for EXT in "$EXT_SANDBOX" "$EXT_DIRECT"; do
  if [[ -f "$EXT/PortfolioPerformance.lua" ]]; then
    rm -f "$EXT/PortfolioPerformance.lua"
    echo "Removed extension from: $EXT"
  fi
done

if [[ "${1:-}" == "--purge" ]]; then
  rm -rf "$APPSUP" "$CONFIG_DIR"
  echo "Purged $APPSUP and $CONFIG_DIR"
else
  echo "Kept config ($CONFIG_DIR) and binary ($APPSUP). Use --purge to remove them."
fi
echo "Done. Remove the account inside MoneyMoney manually if you added one."
