#!/usr/bin/env bash
#
# Installs the PortfolioPerformance -> MoneyMoney sync:
#   1. compiles the Swift helper (pp-bridge)
#   2. generates a localhost TLS cert + token and stores them in the KEYCHAIN
#      (MoneyMoney is HTTPS-only; no secrets are written to disk)
#   3. creates a config (no secrets) if none exists
#   4. installs + starts a launchd agent (runs at login, restarts on crash)
#   5. copies the Lua extension into MoneyMoney's Extensions folder
#
# On first run you must point it at your PortfolioPerformance file:
#   PP_FILE="/path/to/Your.portfolio" ./install.sh
# Re-running is safe (idempotent); PP_FILE is only needed when no config exists.
#
set -euo pipefail

REPO="$(cd "$(dirname "$0")" && pwd)"
LABEL="de.beutner.pp-bridge"        # launchd label + keychain service/label
APPSUP="$HOME/Library/Application Support/pp-bridge"
BIN="$APPSUP/pp-bridge"
CONFIG_DIR="$HOME/.config/pp-bridge"
CONFIG="$CONFIG_DIR/config.json"
LOG="$APPSUP/pp-bridge.log"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
CERT="$APPSUP/cert.pem"             # public certificate only (no key on disk)
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

note() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33mwarning:\033[0m %s\n' "$*"; }

# --- 1. compile -------------------------------------------------------------
note "Compiling pp-bridge (Swift)..."
mkdir -p "$APPSUP"
swiftc -O "$REPO/pp-bridge.swift" -o "$BIN"
note "Built $BIN"

# --- 2. TLS cert + token in the keychain ------------------------------------
# MoneyMoney's Connection() is HTTPS-only, so the helper must serve TLS with a
# certificate macOS trusts. The cert+private key (as an identity) and the auth
# token live in the login keychain; only the public cert is written to disk.
if ! security find-certificate -c "$LABEL" "$KEYCHAIN" >/dev/null 2>&1; then
  note "Generating self-signed TLS certificate for 127.0.0.1..."
  TMP="$(mktemp -d)"
  openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
    -keyout "$TMP/key.pem" -out "$CERT" \
    -subj "/CN=$LABEL" \
    -addext "subjectAltName=IP:127.0.0.1,DNS:localhost" \
    -addext "basicConstraints=critical,CA:true" \
    -addext "keyUsage=critical,digitalSignature,keyCertSign" \
    -addext "extendedKeyUsage=serverAuth" >/dev/null 2>&1
  openssl pkcs12 -export -inkey "$TMP/key.pem" -in "$CERT" -out "$TMP/identity.p12" \
    -passout "pass:tmp" -name "$LABEL" -legacy >/dev/null 2>&1

  note "Importing identity into the login keychain..."
  # -A: any application may use the key without a prompt (keeps the background
  #     agent prompt-free across rebuilds; equivalent exposure to a 0600 file).
  security import "$TMP/identity.p12" -k "$KEYCHAIN" -P "tmp" -A >/dev/null

  note "Trusting the certificate — approve the keychain dialog that appears..."
  security add-trusted-cert -r trustRoot -k "$KEYCHAIN" "$CERT"

  rm -rf "$TMP"
  note "Certificate installed + trusted (private key only in keychain)."
else
  note "Reusing existing keychain certificate '$LABEL'"
fi

# Ensure the public cert is on disk (for curl verification + uninstall) and
# record its exact DER SHA-256 so the helper selects precisely THIS certificate
# (not some other cert that happens to share a common name).
security find-certificate -c "$LABEL" -p "$KEYCHAIN" > "$CERT"
CERT_SHA="$(openssl x509 -in "$CERT" -outform DER | shasum -a 256 | awk '{print $1}')"

# Token (generic password). Created once; reused on later runs.
if ! security find-generic-password -s "$LABEL" -a token "$KEYCHAIN" >/dev/null 2>&1; then
  TOKEN="$(openssl rand -hex 24)"
  security add-generic-password -s "$LABEL" -a token -w "$TOKEN" -A -U "$KEYCHAIN"
  note "Stored auth token in keychain."
else
  note "Reusing existing keychain token."
fi
TOKEN="$(security find-generic-password -s "$LABEL" -a token -w "$KEYCHAIN")"

# --- 3. config (no secrets) -------------------------------------------------
# PP_FILE, when given, always sets/updates the synced file path (fresh OR
# existing config). It is only *required* when there is no config yet.
mkdir -p "$CONFIG_DIR"
if [[ -n "${PP_FILE:-}" && ! -f "$PP_FILE" ]]; then
  warn "PP file not found at: $PP_FILE"
  exit 1
fi
if [[ ! -f "$CONFIG" ]]; then
  if [[ -z "${PP_FILE:-}" ]]; then
    warn "No PortfolioPerformance file specified. Re-run with:"
    warn "  PP_FILE=\"/path/to/Your.portfolio\" $0"
    exit 1
  fi
  cat > "$CONFIG" <<JSON
{
  "file": "$PP_FILE",
  "port": 9000,
  "skipEmpty": true,
  "skipRetired": true,
  "includeAccounts": false,
  "keychainService": "$LABEL",
  "certSHA256": "$CERT_SHA"
}
JSON
  chmod 600 "$CONFIG"
  note "Created $CONFIG"
else
  # Existing config: keep secrets in the keychain (strip any legacy plaintext),
  # refresh keychainService/certSHA256, and update the file path if PP_FILE set.
  changes="$(/usr/bin/python3 - "$CONFIG" "$LABEL" "$CERT_SHA" "${PP_FILE:-}" <<'PY'
import json, sys, os
path = os.path.expanduser(sys.argv[1]); c = json.load(open(path))
notes = ["removed " + k for k in ("token", "tlsIdentity", "tlsPassword") if c.pop(k, None) is not None]
c["keychainService"] = sys.argv[2]
c["certSHA256"] = sys.argv[3]
if sys.argv[4] and sys.argv[4] != c.get("file"):
    c["file"] = sys.argv[4]; notes.append("updated file path")
json.dump(c, open(path, "w"), indent=2)
print("; ".join(notes))
PY
)"
  if [[ -n "$changes" ]]; then
    note "Updated $CONFIG ($changes)"
  else
    note "Config $CONFIG already up to date"
  fi
fi

PORT="$(/usr/bin/python3 -c 'import json,os;print(json.load(open(os.path.expanduser("'"$CONFIG"'")))["port"])')"
PP_USED="$(/usr/bin/python3 -c 'import json,os;print(json.load(open(os.path.expanduser("'"$CONFIG"'")))["file"])')"
note "Syncing PortfolioPerformance file: $PP_USED"
[[ -f "$PP_USED" ]] || warn "  (that file does not currently exist — edit $CONFIG to fix the path)"

# --- 4. launchd agent -------------------------------------------------------
note "Installing launchd agent..."
mkdir -p "$HOME/Library/LaunchAgents"
sed -e "s|__BIN__|$BIN|g" \
    -e "s|__CONFIG__|$CONFIG|g" \
    -e "s|__LOG__|$LOG|g" \
    "$REPO/de.beutner.pp-bridge.plist.template" > "$PLIST"

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
launchctl kickstart -k "gui/$(id -u)/$LABEL" 2>/dev/null || true
note "Agent loaded ($PLIST)"

# --- 5. MoneyMoney extension ------------------------------------------------
EXT_SANDBOX="$HOME/Library/Containers/com.moneymoney-app.retail/Data/Library/Application Support/MoneyMoney/Extensions"
EXT_DIRECT="$HOME/Library/Application Support/MoneyMoney/Extensions"
if [[ -d "$EXT_SANDBOX" ]]; then EXT="$EXT_SANDBOX"
elif [[ -d "$EXT_DIRECT" ]]; then EXT="$EXT_DIRECT"
else EXT=""; fi

if [[ -n "$EXT" ]]; then
  cp "$REPO/PortfolioPerformance.lua" "$EXT/PortfolioPerformance.lua"
  note "Installed extension to: $EXT"
else
  warn "MoneyMoney Extensions folder not found."
  warn "In MoneyMoney: Help -> Show Database in Finder, open the Extensions folder,"
  warn "then copy $REPO/PortfolioPerformance.lua into it."
fi

# --- summary ----------------------------------------------------------------
echo
note "Verifying helper is up (HTTPS)..."
# On first launch the freshly built (unsigned) binary asks the keychain for
# permission to use the TLS private key — a system prompt you must approve. The
# helper blocks on that until you respond, so poll for a while instead of
# checking once: this gives you time to click the dialog. Tell the user to pick
# "Always Allow" so the agent is added to the key's ACL and won't prompt again on
# later restarts (plain "Allow" grants this launch only and re-prompts next time).
note "  (macOS may ask to use the TLS key — click \"Always Allow\" so it won't ask again)"
deadline=$((SECONDS + 60))
ok=0
while (( SECONDS < deadline )); do
  if curl -fsS --cacert "$CERT" "https://127.0.0.1:$PORT/health" \
          -H "Authorization: Bearer $TOKEN" >/dev/null 2>&1; then
    ok=1; break
  fi
  sleep 1
done
if (( ok )); then
  note "Helper responding on https://127.0.0.1:$PORT"
else
  warn "Helper not responding after 60s. Check the log: $LOG"
  warn "If a keychain prompt is still open, click \"Always Allow\", then re-run this script."
fi

echo
echo "──────────────────────────────────────────────────────────────"
echo " Setup complete. In MoneyMoney:  Add account -> PortfolioPerformance"
echo "   Username:  https://127.0.0.1:$PORT"
echo "   Password:  $TOKEN"
echo
echo " The extension is unsigned. If it doesn't appear, disable extension"
echo " signature verification: MoneyMoney -> Settings -> Extensions, turn off"
echo " the signature check, then restart MoneyMoney."
echo "──────────────────────────────────────────────────────────────"
