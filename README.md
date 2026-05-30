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
   transactions themselves, so the trades live in a separate account. Fees and
   taxes are itemised (a sale shows the gross plus separate `Gebühr`/`Steuer`
   lines that net back to PP's cash amount). The ledger is created for every shown
   portfolio (even one with no transactions yet, so it's ready for future
   activity) and reports a `0` balance — it's a pass-through ledger, since the
   funding side of the trades lives in your real bank accounts.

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
| `includeTransactions` | `true` | For each shown portfolio, expose a companion `(Verrechnung)` ledger for its buy/sell/dividend transactions (created even when empty; reports a `0` pass-through balance) |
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

Each PortfolioPerformance **portfolio** (crypto wallet, real estate, broker
depot, …) becomes a MoneyMoney securities account listing its holdings
(quantity × latest price), plus a companion `(Verrechnung)` ledger for its
transactions. Each holding also carries a **purchase price** (`purchasePrice`,
the "Einstandskurs") so MoneyMoney shows gain/loss like a real broker account.
It's a moving-average cost basis computed from the PP buy/sell/transfer history,
including purchase fees (in the base currency, so it's emitted only for
base-currency holdings; airdrops or holdings with no recorded cost get none
rather than a fake 100% gain). Empty and retired portfolios are hidden via `skipEmpty` /
`skipRetired`; PP cash accounts are hidden by default (`includeAccounts: false`)
since your bank already provides those. Holdings in the base currency need no
conversion; a non-base-currency price is passed through in its own currency via
`currencyOfPrice`.

## Historical charts

MoneyMoney keeps two kinds of history, and they reach it by different paths:

- **Balance history (cash / `(Verrechnung)` accounts) — built by MoneyMoney.**
  MoneyMoney *derives* a regular account's balance chart by walking back from the
  current balance through its transactions, so the `(Verrechnung)` ledger's chart
  is reconstructed back to the first trade on its own. The ledger's *headline*
  balance is reported as `0` (pass-through); to fold in the real funding flows and
  reconcile it, see `pp-cash-migrate.py` below.

- **Value history (securities `portfolio_chart`) — needs `pp-chart-backfill.py`.**
  A portfolio's value chart is price-driven (holdings × historical quote). The
  Web Banking API only accepts a *current* price, so it can only accumulate
  forward — there is no API way to seed the past. For ISIN securities MoneyMoney
  fills this from its own quote providers, but for crypto / real estate it can't.

### `pp-chart-backfill.py` (optional, advanced)

A one-shot tool that reconstructs each synced portfolio's daily value history
from the PP file and writes it straight into MoneyMoney's SQLCipher database
(`portfolio_chart`, including the `securities_key=0` account-total line).

```bash
# 1. Quit MoneyMoney (it locks the database)
# 2. Dry run first — generates the SQL, touches nothing:
python3 pp-chart-backfill.py --dry-run
# 3. Apply (backs up to ~/MoneyMoney-pp-backups/ first):
python3 pp-chart-backfill.py
# Limit to one portfolio (repeatable; or set PP_PORTFOLIO="Immobilien"):
python3 pp-chart-backfill.py --portfolio Immobilien
```

It is **automatic** — no account names/IDs are hard-coded. It maps a PP portfolio
to its MoneyMoney account via `accounts.account == <PP UUID>` and each holding to
its `securities_key` via `securities.ident == <PP security name>`. By default it
back-fills every synced portfolio; pass `--portfolio NAME` (repeatable) to scope
it to one. A holding MoneyMoney no longer lists (sold before today, so it has no
`securities_key`) gets no per-instrument line, but its value while held still
counts toward the account total — so the overall chart is correct for the period
the position existed.

> **Caveats.** This writes directly to MoneyMoney's database, which is
> **unsupported** and could change between versions. MoneyMoney must be **quit**
> first. The tool always makes a backup, but keep your own too. Verified against
> SQLCipher 4 (key `nopasswd`) and PP file format v69. Per-instrument and overall
> charts render correctly and **survive account refreshes**.

### `pp-cash-migrate.py` (optional, advanced)

The net of the `(Verrechnung)` ledger's PP buys/sells/dividends is the cash spent
on the portfolio, not a real balance. If you previously tracked the same holdings
in a *manual* MoneyMoney account, the deposits/withdrawals that funded the trades
live there. This tool copies those funding transactions into the ledger and
reconciles it — the residual after funding is the true unreconciled amount (fees,
crypto received without a cash purchase, …).

```bash
# Quit MoneyMoney first, then:
python3 pp-cash-migrate.py --dry-run     # preview discovery + SQL
python3 pp-cash-migrate.py               # apply
```

- **Automatic pairing:** each `<X> (Verrechnung)` account is matched to the old
  manual account named `<X>` (no PP UUID). Value-adjustment transactions are
  excluded by category (`EXCLUDE_CATEGORY`, default `Wertanpassung`); split-child
  rows are skipped; copies are flattened (using `''`/`0` where MoneyMoney would
  crash on a NULL `identifier`).
- **Reconciles the ledger:** after copying, it rebuilds the account's
  `balance_chart` from all its transactions and rewrites the headline balance to
  the reconciled total. The headline is derived from the *actual* ledger sum, so
  rows you add by hand are included and a re-run won't reset it.
- **Idempotent:** copies are tagged (`kref="PPMIG"`) and re-runs only add rows not
  already copied — safe to run repeatedly (e.g. if a refresh reconciles some
  away). It does **not** make its own backup (it relies on yours), and cannot
  remove stale copies (MoneyMoney's FTS delete-triggers need a tokenizer the CLI
  lacks) — restore the backup and re-run for a clean slate.

### `pp-bank-chart-fill.py` (optional, advanced)

For a depot you *also* track in PortfolioPerformance but whose MoneyMoney account
is **bank-synced** (not from this extension), MoneyMoney's value chart is often
sparse / short. This fills the missing days from PP — holdings (replayed from PP's
transactions) × historical price — pairing the account to the PP portfolio **by
name** and mapping holdings to the account's securities **by ISIN**.

```bash
# Quit MoneyMoney first, then:
python3 pp-bank-chart-fill.py --dry-run        # default portfolio: Scalable-Capital-Depot
python3 pp-bank-chart-fill.py                  # PP_PORTFOLIO="..." to target another
```

- **Fill-only (`INSERT OR IGNORE`):** existing broker points are kept; only gaps
  and back-history are added (per-security rows plus the `securities_key=0` total,
  kept equal to the sum of per-security). Backs up to `~/MoneyMoney-pp-backups/`.
- **Limit:** only the account's *current* securities can be charted — history from
  before they were first held, or holdings since sold (which MoneyMoney no longer
  has), can't be filled, so the total can be understated during such periods.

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
