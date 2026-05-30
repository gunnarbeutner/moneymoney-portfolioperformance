#!/usr/bin/env python3
"""
Copy the funding/cash-flow transactions from an old manual MoneyMoney account
into the matching pp-bridge "(Verrechnung)" ledger.

Background
----------
The pp-bridge ledger ("<Portfolio> (Verrechnung)") holds the PortfolioPerformance
buys/sells/dividends, so its balance is the net cash spent on the portfolio
(e.g. -100k). The deposits/withdrawals that fund those trades live in the *old*
manual account you used to keep (transfers from the bank, exchange payments,
...). Copying those across reconciles the ledger toward 0 — the residual is the
true unreconciled amount (fees, crypto received without a cash purchase).

The old "value adjustment" transactions are left behind: they only tracked the
holding's value, which is now the securities/portfolio account's job.

This is safe to run repeatedly: copies are tagged (kref="PPMIG") and each run
only inserts source rows that don't already have a tagged copy (matched by
content), so re-running never duplicates. If a MoneyMoney refresh reconciles
some copies away, re-running restores them. (Stale copies of rows you delete in
the old account are not auto-removed — restore the backup and re-run for a clean
slate; DELETE can't run here because MoneyMoney's FTS delete-triggers need a
tokenizer the sqlcipher CLI doesn't have.)

Automatic, no hard-coded names/IDs:
  * Pairs each "<X> (Verrechnung)" account (account column ends in "-tx") with the
    old manual account named "<X>" that has no account UUID (portfolio=0).
  * Excludes the value-adjustment category by name (default "Wertanpassung").
  * Copies non-split-child rows only, flattened (no split/reference fields).

Usage
-----
  1. QUIT MoneyMoney (it locks the database).
  2. python3 pp-cash-migrate.py                 # uses the default DB
     Options (env / flags):
       MM_DB=/path/to/MoneyMoney.sqlite
       MM_KEY=nopasswd
       EXCLUDE_CATEGORY="Wertanpassung"          # value-adjustment category to skip
       --dry-run     print what would happen, change nothing
       --yes         skip the confirmation prompt
"""

import os, sys, subprocess, shutil

HOME = os.path.expanduser("~")
DEFAULT_DB = os.path.join(
    HOME,
    "Library/Containers/com.moneymoney-app.retail/Data/Library/Application Support",
    "MoneyMoney/Database/MoneyMoney.sqlite",
)
MARKER = "PPMIG"  # written to kref so re-runs can find & replace prior copies

def sqlcipher_bin():
    b = shutil.which("sqlcipher")
    if not b: sys.exit("error: `sqlcipher` not found on PATH (brew install sqlcipher)")
    return b

def q(db, key, query):
    script = f"PRAGMA key='{key}';\n.mode list\n.separator |\n{query}\n"
    r = subprocess.run([sqlcipher_bin(), db], input=script, capture_output=True, text=True)
    if r.returncode != 0 and r.stderr.strip():
        sys.exit("sqlcipher error: " + r.stderr.strip())
    return [ln.split("|") for ln in r.stdout.splitlines() if ln and ln != "ok"]

def execute(db, key, sql):
    script = f"PRAGMA key='{key}';\n{sql}\n"
    r = subprocess.run([sqlcipher_bin(), db], input=script, capture_output=True, text=True)
    msg = (r.stderr + "\n".join(l for l in r.stdout.splitlines() if l != "ok")).strip()
    if msg: print("sqlcipher:", msg, file=sys.stderr)

def main():
    dry = "--dry-run" in sys.argv
    assume_yes = "--yes" in sys.argv
    db = os.path.expanduser(os.environ.get("MM_DB", DEFAULT_DB))
    key = os.environ.get("MM_KEY", "nopasswd")
    exclude_name = os.environ.get("EXCLUDE_CATEGORY", "Wertanpassung")
    if not os.path.exists(db): sys.exit(f"error: MoneyMoney DB not found: {db}")

    running = subprocess.run(["pgrep", "-x", "MoneyMoney"], capture_output=True).returncode == 0
    if running and not dry:
        sys.exit("error: MoneyMoney is running — quit it first (it locks the database).")

    # excluded category keys (by name; usually one)
    excl = [r[0] for r in q(db, key, f"SELECT rowid FROM categories WHERE name='{exclude_name}';")]
    excl_sql = ",".join(excl) if excl else "-1"
    print(f"Excluding category '{exclude_name}' (keys: {excl or 'none found'})\n")

    # column list for the copy (everything except the rowid PK)
    cols = [r[1] for r in q(db, key, "PRAGMA table_info(transactions);") if r[1] != "rowid"]
    # Flatten + retarget + tag. Match MoneyMoney's conventions: identifier and the
    # ref fields are NEVER NULL (MoneyMoney does stringWithUTF8String: on them and
    # crashes on NULL). identifier='' , reverse_key=0, and split_key is set to the
    # row's own rowid right after insert (self = "not a split").
    overrides = {
        "local_account_key": "{new}", "kref": f"'{MARKER}'",
        "splitted": "0", "split_key": "0", "reverse_key": "0", "identifier": "''",
    }

    # discover (old manual account) -> (Verrechnung account) pairs
    accounts = q(db, key, "SELECT rowid, name, coalesce(account,''), coalesce(portfolio,0) FROM accounts;")
    verr = [(int(r[0]), r[1]) for r in accounts if r[2].endswith("-tx")]
    by_name_manual = {}
    for rid, name, acct, pf in accounts:
        if acct == "" and pf == "0":
            by_name_manual.setdefault(name, []).append(int(rid))

    pairs = []
    for new_ak, vname in verr:
        base = vname[:-len(" (Verrechnung)")] if vname.endswith(" (Verrechnung)") else vname
        olds = by_name_manual.get(base, [])
        if len(olds) == 1:
            pairs.append((olds[0], new_ak, base))
        elif not olds:
            print(f"  - {vname}: no old manual account named '{base}', skipping")
        else:
            print(f"  - {vname}: multiple manual accounts named '{base}' ({olds}), skipping (ambiguous)")

    if not pairs:
        sys.exit("No (old -> Verrechnung) account pairs found — nothing to do.")

    # Source-row filter: right account, not the excluded category, not a split child.
    def src_where(old):
        return (f"local_account_key={old} AND (category_key IS NULL OR category_key NOT IN ({excl_sql})) "
                f"AND (split_key IS NULL OR split_key=rowid)")

    # Idempotency without DELETE (BEFORE DELETE triggers need MoneyMoney's FTS
    # tokenizer, unavailable in the CLI): only insert source rows that don't
    # already have a marked copy in the target, matched by content.
    def not_dup(new):
        return (f"NOT EXISTS (SELECT 1 FROM transactions d WHERE d.local_account_key={new} "
                f"AND d.kref='{MARKER}' AND d.timestamp=transactions.timestamp "
                f"AND d.amount=transactions.amount "
                f"AND coalesce(d.unformatted_purpose,'')=coalesce(transactions.unformatted_purpose,'') "
                f"AND coalesce(d.name,'')=coalesce(transactions.name,''))")

    stmts = []
    for old_ak, new_ak, base in pairs:
        eligible, total = q(db, key, f"SELECT count(*), coalesce(round(sum(amount),2),0) "
                                     f"FROM transactions WHERE {src_where(old_ak)};")[0]
        to_insert = q(db, key, f"SELECT count(*) FROM transactions "
                              f"WHERE {src_where(old_ak)} AND {not_dup(new_ak)};")[0][0]
        before = q(db, key, f"SELECT coalesce(round(sum(amount),2),0) FROM transactions "
                            f"WHERE local_account_key={new_ak};")[0][0]
        print(f"  + {base}: {eligible} funding txns ({total} €) from acct {old_ak}; "
              f"{to_insert} new to copy -> {new_ak}  (ledger now {before} €)")
        select = ",".join(overrides.get(c, c).format(new=new_ak) for c in cols)
        stmts.append(f"INSERT INTO transactions ({','.join(cols)}) SELECT {select} "
                     f"FROM transactions WHERE {src_where(old_ak)} AND {not_dup(new_ak)};")
        stmts.append(f"UPDATE transactions SET split_key=rowid "
                     f"WHERE local_account_key={new_ak} AND kref='{MARKER}' AND split_key=0;")

        # Reconcile the account's history with the funding now present:
        #  - balance_chart stores per-date deltas (MoneyMoney accumulates them and
        #    anchors the curve to the stored headline balance), so rebuild it from
        #    ALL the account's transactions;
        #  - the headline balance is the extension-reported PP net, so rewrite it to
        #    the reconciled total (PP transactions + all funding) in MoneyMoney's own
        #    ASCII format. Both are overwritten on the next refresh — re-run to redo.
        pp_sum = float(q(db, key, f"SELECT coalesce(round(sum(amount),2),0) FROM transactions "
                                  f"WHERE local_account_key={new_ak} AND coalesce(kref,'')!='{MARKER}';")[0][0])
        crow = q(db, key, f"SELECT coalesce(currency,'EUR') FROM accounts WHERE rowid={new_ak};")
        ccy = crow[0][0] if crow else "EUR"
        reconciled = round(pp_sum + float(total), 2)
        stmts.append(f"DELETE FROM balance_chart WHERE account_key={new_ak};")
        stmts.append(f"INSERT INTO balance_chart (account_key,currency,timestamp,balance) "
                     f"SELECT {new_ak}, coalesce(currency,'{ccy}'), timestamp, sum(amount) "
                     f"FROM transactions WHERE local_account_key={new_ak} GROUP BY timestamp, currency;")
        valstr = f"{reconciled:.6f}"
        blob = f"{len(valstr)}:{valstr},{len(ccy)}:{ccy},"
        stmts.append(f"UPDATE accounts SET balances=X'{blob.encode().hex()}' WHERE rowid={new_ak};")
        print(f"      reconciled balance {reconciled} {ccy}; balance_chart rebuilt")

    sql = "BEGIN;\n" + "\n".join(stmts) + "\nCOMMIT;\n"
    if dry:
        print("\n--dry-run: SQL that would run:\n")
        print(sql)
        return
    if not assume_yes:
        if input("\nApply to the database? [y/N] ").strip().lower() not in ("y", "yes"):
            print("aborted."); return
    execute(db, key, sql)
    print("done — reopen MoneyMoney to review the (Verrechnung) ledgers.")

if __name__ == "__main__":
    main()
