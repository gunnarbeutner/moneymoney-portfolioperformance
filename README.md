# PortfolioPerformance → MoneyMoney sync

Imports your **PortfolioPerformance** portfolios (crypto wallets, real estate,
any non-bank holdings) into **MoneyMoney** as securities/stock accounts, so you
no longer have to enter daily valuation transactions by hand.

## Why two parts?

MoneyMoney extensions run in a **sandboxed Lua VM with no filesystem access** —
they can only make HTTP requests. So a Lua extension alone *cannot* read your
`.portfolio` file. This project therefore has two pieces:

```
  Portfolio.portfolio  ──►  pp-bridge (helper)  ──HTTP/JSON──►  MoneyMoney extension
  (PP binary file)          reads + computes                    shows stock accounts
                            current values
```

1. **`pp-bridge.swift`** — a tiny native helper (Swift, no dependencies).
   It decodes the PortfolioPerformance binary file (`PPPBV1` protobuf, unzipped
   from the `.portfolio` container), computes each portfolio's current holdings ×
   latest price, and serves it as JSON over **HTTPS** on `https://127.0.0.1:9000`.
   It runs as a `launchd` agent (starts at login, restarts on crash) and re-reads
   the file automatically whenever it changes.

2. **`PortfolioPerformance.lua`** — the MoneyMoney Web Banking extension. It
   fetches that JSON and maps each PP **portfolio** to a MoneyMoney
   `AccountTypePortfolio` (stock account), with every holding as a security, plus
   a companion ledger account (`<name> (Verrechnung)`) holding that portfolio's
   buy/sell/dividend transactions — MoneyMoney portfolio accounts can't hold
   transactions themselves, so the trades live in a separate account.

## Install

```bash
# Point at your PP file (required on first run)
PP_FILE="$HOME/path/to/Your.portfolio" ./install.sh
```

The installer compiles the helper, generates a self-signed TLS certificate and a
random auth token and stores **both in the macOS login keychain** (you'll be asked
once to approve trusting the certificate), installs and starts the launchd agent,
and copies the extension into MoneyMoney's Extensions folder. It prints the URL +
token to enter in MoneyMoney.

Then in MoneyMoney: **Add account → "PortfolioPerformance"**

| Field | Value |
|-------|-------|
| Username | `https://127.0.0.1:9000` (or leave blank for the default) |
| Password | the token printed by the installer |

To see the token again later:
`security find-generic-password -s de.beutner.pp-bridge -a token -w`

> **Unsigned extension:** this extension isn't signed, so MoneyMoney hides it
> until you **disable extension signature verification**: MoneyMoney →
> Settings/Preferences → **Extensions** → turn off the signature check. The
> extension then appears in the list and as a service under *Add account*.
> (MoneyMoney only scans the Extensions folder at launch, so restart it if you
> copied the file while it was running.)

To remove everything: `./uninstall.sh` (add `--purge` to also delete the
config and compiled binary).

## Configuration — `~/.config/pp-bridge/config.json`

The config holds **no secrets** — the token and TLS private key live in the
keychain.

| Key | Default | Meaning |
|-----|---------|---------|
| `file` | — | Path to your `.portfolio` file (required) |
| `port` | `9000` | Localhost port the helper listens on |
| `skipEmpty` | `true` | Hide portfolios with no current holdings |
| `skipRetired` | `true` | Hide retired/archived portfolios |
| `includeAccounts` | `false` | Also expose PP cash accounts (as `AccountTypeOther`) |
| `includeTransactions` | `true` | For each portfolio, also expose a companion ledger account (`<name> (Verrechnung)`) holding its buy/sell/dividend transactions |
| `keychainService` | `de.beutner.pp-bridge` | Keychain service/label for the token + TLS identity |
| `certSHA256` | — | DER SHA-256 of our cert (required). The helper loads **only** the keychain identity with this exact fingerprint — never by label/CN — so it can't grab an unrelated identity (e.g. an Apple Developer cert). Set by the installer. |

After editing, restart the agent:
`launchctl kickstart -k gui/$(id -u)/de.beutner.pp-bridge`

### Security
- The helper serves **HTTPS** with a self-signed cert; MoneyMoney requires TLS.
- The **token** and the TLS **private key** are stored in the macOS login keychain
  — never written to disk. The token is loaded only from the keychain; there is no
  config-file fallback. Only the public certificate (`cert.pem`) sits on disk.
- The helper binds to `127.0.0.1` only (never reachable from the network) and
  requires the token. Note: keychain items are readable by other processes running
  as your user (the login keychain is unlocked at login) — the same exposure a
  `0600` file would have; the benefit is no plaintext secret on disk.

## What gets synced

| PP Portfolio | MoneyMoney account | Value |
|---|---|---|
| Crypto Wallet | stock account, 11 securities | €X |
| Real Estate | stock account, 2 "properties" | €X |
| Broker Depot | stock account, 5 ETFs | €X |
| Crypto Wallet 2 | stock account, 1 security | €X |

Empty depots (Bank Depot, Exchange, Broker Depot 2) are hidden by
`skipEmpty`. Cash accounts are hidden by default (`includeAccounts: false`) —
your bank already provides those in MoneyMoney. All your held positions are in
EUR, so no currency conversion is performed; if you later hold a non-EUR
security, the price is passed through in its own currency via `currencyOfPrice`.

## About historical quotes

**MoneyMoney's extension API cannot import a historical price series.** A security
entry carries only a *current* price snapshot, and MoneyMoney records
account-value history only *going forward* from each refresh. So:

- **Stocks/ETFs** (with an ISIN, e.g. a broker depot) — MoneyMoney can chart
  their history itself using its built-in quote providers once it knows the ISIN.
- **Crypto / real estate** (no ISIN) — MoneyMoney cannot backfill history through
  the extension. It will accumulate history from the day you start syncing.

The only way to backfill real history for the ISIN-less holdings is to write
directly into MoneyMoney's own SQLite database, which is unsupported and risky —
that is being explored separately (see the project task list).

## Notes / assumptions

- Built and verified against PortfolioPerformance file format version 69
  (PP 0.8x), base currency EUR. Scaling: shares ÷1e8, money ÷100, price ÷1e8.
- MoneyMoney's `Connection` is HTTPS-only and upgrades `http://` to `https://`,
  so the helper serves TLS with a keychain-trusted self-signed cert. The cert has
  SANs `IP:127.0.0.1` and `DNS:localhost`; use `https://127.0.0.1:9000` so the
  IP-literal host validates against the `IP` SAN and hits the IPv4 loopback the
  helper binds to.
- Rebuild the helper after editing the Swift source:
  `swiftc -O pp-bridge.swift -o "$HOME/Library/Application Support/pp-bridge/pp-bridge"`
  then `launchctl kickstart -k gui/$(id -u)/de.beutner.pp-bridge`.
