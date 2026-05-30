#!/usr/bin/env python3
"""
Backfill MoneyMoney portfolio *value* charts from a PortfolioPerformance file.

Why this exists
---------------
MoneyMoney has two kinds of history:

  * balance_chart  (cash / regular accounts) — MoneyMoney DERIVES this itself by
    walking back from the current balance through the transactions an extension
    provides. The pp-bridge "(Verrechnung)" ledger accounts already get a full
    history for free via the Web Banking API; nothing to do here.

  * portfolio_chart (securities *value*) — price-driven (holdings x historical
    quote). The Web Banking API only accepts a *current* price, so it can only
    accumulate forward. This is the one thing that cannot be backfilled through
    the API, so this script writes it straight into MoneyMoney's database.

For every PortfolioPerformance portfolio that has been synced into MoneyMoney,
this reconstructs each holding's daily value (shares-on-day x price-on-day) and
writes per-instrument rows plus the securities_key=0 "account total" line that
MoneyMoney uses for the overall account chart.

A holding MoneyMoney no longer lists (sold before today, so it has no matching
securities row) gets no per-instrument line, but its value while held still
counts toward the account total — so the overall chart is correct for the period
the position existed.

Mapping is automatic — no account names or IDs are hard-coded:
  * portfolio account  : accounts.account == <PP portfolio UUID>
  * holding -> securities_key : securities.ident == <PP security name>

MoneyMoney's database is SQLCipher-encrypted; this shells out to the `sqlcipher`
CLI to read mappings and apply the inserts.

Usage
-----
  1. QUIT MoneyMoney (it locks the database).
  2. python3 pp-chart-backfill.py            # reads ~/.config/pp-bridge/config.json
     Options / overrides (env or flags):
       PP_FILE=/path/to/Your.portfolio
       MM_DB=/path/to/MoneyMoney.sqlite
       MM_KEY=nopasswd                        # MoneyMoney's SQLCipher key
       PP_PORTFOLIO="Immobilien"              # same as a single --portfolio
       --portfolio NAME   limit to this PP portfolio (repeatable); default: all
       --dry-run    only write the .sql file, do not touch the database
       --yes        skip the confirmation prompt
A timestamped backup of the database is always made before writing.
"""

import os, sys, io, zipfile, struct, bisect, subprocess, shutil, datetime, tempfile

# ---------------------------------------------------------------------------
# Config resolution

HOME = os.path.expanduser("~")
DEFAULT_CONFIG = os.path.join(HOME, ".config/pp-bridge/config.json")
DEFAULT_DB = os.path.join(
    HOME,
    "Library/Containers/com.moneymoney-app.retail/Data/Library/Application Support",
    "MoneyMoney/Database/MoneyMoney.sqlite",
)

def resolve_config():
    pp = os.environ.get("PP_FILE")
    if not pp and os.path.exists(DEFAULT_CONFIG):
        import json
        pp = json.load(open(DEFAULT_CONFIG)).get("file")
    if not pp:
        sys.exit("error: no PP file. Set PP_FILE=... or create " + DEFAULT_CONFIG)
    pp = os.path.expanduser(pp)
    db = os.path.expanduser(os.environ.get("MM_DB", DEFAULT_DB))
    key = os.environ.get("MM_KEY", "nopasswd")
    if not os.path.exists(pp): sys.exit(f"error: PP file not found: {pp}")
    if not os.path.exists(db): sys.exit(f"error: MoneyMoney DB not found: {db}")
    return pp, db, key

# ---------------------------------------------------------------------------
# Minimal protobuf wire reader (only what the PP schema needs)

def _varint(b, i):
    shift = res = 0
    while True:
        x = b[i]; i += 1
        res |= (x & 0x7f) << shift
        if not (x & 0x80): return res, i
        shift += 7

def pb(b):
    """Parse a protobuf message body -> {field_num: [value, ...]}."""
    out, i, n = {}, 0, len(b)
    while i < n:
        key, i = _varint(b, i)
        fn, wt = key >> 3, key & 7
        if wt == 0:   v, i = _varint(b, i)
        elif wt == 2: ln, i = _varint(b, i); v = b[i:i+ln]; i += ln
        elif wt == 5: v = struct.unpack("<I", b[i:i+4])[0]; i += 4
        elif wt == 1: v = struct.unpack("<Q", b[i:i+8])[0]; i += 8
        else: break
        out.setdefault(fn, []).append(v)
    return out

def s_(d, fn):  return d[fn][0].decode("utf-8") if fn in d else None        # string
def i_(d, fn):  return d[fn][0] if fn in d else None                         # varint
def m_(d, fn):  return pb(d[fn][0]) if fn in d else None                     # submessage

# PortfolioPerformance fixed-point scales
SHARE = 1e8
QUOTE = 1e8

def load_pp(path):
    raw = open(path, "rb").read()
    if raw[:2] == b"PK":
        z = zipfile.ZipFile(io.BytesIO(raw))
        raw = z.read([n for n in z.namelist() if n.endswith("portfolio")][0])
    if raw[:6] != b"PPPBV1":
        sys.exit("error: not a PPPBV1 binary PortfolioPerformance file")
    return pb(raw[6:])

# ---------------------------------------------------------------------------
# sqlcipher helpers

def sqlcipher_bin():
    b = shutil.which("sqlcipher")
    if not b: sys.exit("error: `sqlcipher` not found on PATH (brew install sqlcipher)")
    return b

def sql_query(db, key, query):
    """Run a read query, return list of '|'-split rows."""
    script = f"PRAGMA key='{key}';\n.mode list\n.separator |\n{query}\n"
    r = subprocess.run([sqlcipher_bin(), db], input=script,
                       capture_output=True, text=True)
    rows = []
    for line in r.stdout.splitlines():
        if line == "ok" or not line: continue
        rows.append(line.split("|"))
    return rows

def sql_exec(db, key, sql_text):
    script = f"PRAGMA key='{key}';\n{sql_text}\n"
    r = subprocess.run([sqlcipher_bin(), db], input=script,
                       capture_output=True, text=True)
    err = "\n".join(l for l in r.stderr.splitlines()) + \
          "\n".join(l for l in r.stdout.splitlines() if l != "ok")
    if err.strip(): print("sqlcipher:", err.strip(), file=sys.stderr)

# ---------------------------------------------------------------------------
# Build the per-portfolio value series

def epoch_day_today():
    return (datetime.date.today() - datetime.date(1970, 1, 1)).days

def build_series(client, portfolio_uuid):
    """Return {security_name: {epoch_day: value}} for one PP portfolio."""
    secs = {s_(pb(v), 1): pb(v) for v in client.get(2, [])}
    txns = [pb(v) for v in client.get(5, [])]

    def tday(t):
        ts = m_(t, 9)
        return (i_(ts, 1) or 0) // 86400 if ts else None

    # share deltas per security uuid
    deltas = {}
    for t in txns:
        ty = i_(t, 2) or 0
        sh = (i_(t, 12) or 0) / SHARE
        port, oport, sec, d = s_(t, 4), s_(t, 6), s_(t, 14), tday(t)
        if not sec or d is None: continue
        dd = deltas.setdefault(sec, {})
        if port == portfolio_uuid:
            if ty in (0, 2):   dd[d] = dd.get(d, 0) + sh   # PURCHASE/INBOUND
            elif ty in (1, 3): dd[d] = dd.get(d, 0) - sh   # SALE/OUTBOUND
            elif ty == 4:      dd[d] = dd.get(d, 0) - sh   # TRANSFER out
        if oport == portfolio_uuid and ty == 4:
            dd[d] = dd.get(d, 0) + sh                      # TRANSFER in

    today = epoch_day_today()
    out = {}
    for su, dd in deltas.items():
        if not dd: continue            # security only touched in other portfolios
        sec = secs.get(su)
        if not sec: continue
        name = s_(sec, 3) or su
        hist = sorted((i_(pb(p), 1), (i_(pb(p), 2) or 0) / QUOTE) for p in sec.get(13, []))
        days = [h[0] for h in hist]
        if not days: continue
        evdays = sorted(dd); cum = 0.0; ei = 0
        vals = {}
        for day in range(evdays[0], today + 1):
            while ei < len(evdays) and evdays[ei] == day:
                cum += dd[evdays[ei]]; ei += 1
            if abs(cum) < 1e-9: continue
            j = bisect.bisect_right(days, day) - 1
            if j < 0: continue
            vals[day] = cum * hist[j][1]
        if vals: out[name] = vals
    return out

# ---------------------------------------------------------------------------

def opt_values(flag):
    """Collect values for a repeatable '--flag value' / '--flag=value' option."""
    vals, i = [], 1
    while i < len(sys.argv):
        a = sys.argv[i]
        if a == flag and i + 1 < len(sys.argv):
            vals.append(sys.argv[i + 1]); i += 2
        elif a.startswith(flag + "="):
            vals.append(a.split("=", 1)[1]); i += 1
        else:
            i += 1
    return vals

def main():
    dry = "--dry-run" in sys.argv
    assume_yes = "--yes" in sys.argv
    # --portfolio NAME (repeatable) limits the run to specific PP portfolios by
    # name; falls back to the PP_PORTFOLIO env var. Empty = all synced portfolios.
    only = opt_values("--portfolio")
    if not only and os.environ.get("PP_PORTFOLIO"):
        only = [os.environ["PP_PORTFOLIO"]]
    only_lc = {n.lower() for n in only}
    pp_path, db, key = resolve_config()
    print(f"PP file: {pp_path}\nMoneyMoney DB: {db}\n")

    mm_running = subprocess.run(["pgrep", "-x", "MoneyMoney"], capture_output=True).returncode == 0
    if mm_running and not dry:
        sys.exit("error: MoneyMoney is running — quit it first (it locks the database).")
    if mm_running:
        print("note: MoneyMoney is running; --dry-run reads only (results may be slightly stale).\n")

    client = load_pp(pp_path)
    base_ccy = s_(client, 12) or "EUR"
    portfolios = {s_(pb(v), 1): s_(pb(v), 2) for v in client.get(4, [])}  # uuid -> name

    if only_lc:
        known_lc = {(n or "").lower() for n in portfolios.values()}
        missing = [n for n in only if n.lower() not in known_lc]
        if missing:
            print("warning: no PP portfolio named: " + ", ".join(missing))
            print("known portfolios: " +
                  ", ".join(sorted(n for n in portfolios.values() if n)) + "\n")
        print("Limiting to: " + ", ".join(only) + "\n")

    # MoneyMoney accounts: account-column (PP uuid) -> account_key. No name match.
    acct_by_uuid = {}
    for rowid, account in sql_query(db, key, "SELECT rowid, account FROM accounts;"):
        if account: acct_by_uuid[account] = int(rowid)

    plans = []  # (account_key, name, {securities_key: {day: value}}, [unmatched series])
    for uuid, pname in portfolios.items():
        if only_lc and (pname or "").lower() not in only_lc:
            continue  # --portfolio / PP_PORTFOLIO filter
        ak = acct_by_uuid.get(uuid)
        if ak is None:
            continue  # this PP portfolio isn't synced into MoneyMoney
        # securities_key map for this account, by ident (skip soft-deleted)
        name2key = {}
        for rowid, ident in sql_query(
                db, key,
                f"SELECT rowid, ident FROM securities WHERE account_key={ak} "
                f"AND (deleted IS NULL OR deleted=0);"):
            name2key[ident] = int(rowid)
        series = build_series(client, uuid)
        # A holding MoneyMoney still lists (matching securities_key) gets its own
        # instrument line. A holding it no longer has — e.g. a position sold before
        # today — has no key, so it can't be an instrument line, but it WAS part of
        # the account's value while held, so its series still feeds the account
        # total (securities_key=0) over its holding period.
        by_key, extra, unmatched = {}, [], []
        for sname, vals in series.items():
            k = name2key.get(sname)
            if k is None:
                extra.append(vals); unmatched.append(sname)
            else:
                by_key[k] = vals
        if not by_key and not extra:
            print(f"  - {pname} (acct {ak}): no chartable holdings, skipping")
            continue
        plans.append((ak, pname, by_key, extra))
        msg = f"  + {pname} (acct {ak}): {len(by_key)} instruments"
        if unmatched:
            msg += f"  [+{len(unmatched)} in total only (sold/unlisted): {', '.join(unmatched)}]"
        print(msg)

    if not plans:
        sys.exit("\nNo synced PP portfolios found in MoneyMoney — nothing to do.")

    # Emit SQL: for each account, daily grid; securities_key=0 = account total.
    lines, nrows = [], 0
    for ak, _pname, by_key, extra in plans:
        all_series = list(by_key.values()) + extra
        all_days = sorted(set().union(*[set(v) for v in all_series])) if all_series else []
        for day in all_days:
            ts = day * 86400 + 43200  # noon UTC, matching MoneyMoney
            held = [(k, v[day]) for k, v in by_key.items() if day in v]
            # Total includes the held instrument lines plus any sold/unlisted
            # holdings' value for that day (no instrument line of their own).
            total = sum(x for _, x in held) + sum(v[day] for v in extra if day in v)
            lines.append(f"INSERT OR REPLACE INTO portfolio_chart "
                         f"(account_key,currency,timestamp,balance,securities_key) "
                         f"VALUES ({ak},'{base_ccy}',{ts},{total:.6f},0);")
            nrows += 1
            for k, v in held:
                lines.append(f"INSERT OR REPLACE INTO portfolio_chart "
                             f"(account_key,currency,timestamp,balance,securities_key) "
                             f"VALUES ({ak},'{base_ccy}',{ts},{v:.6f},{k});")
                nrows += 1
    sql_text = "BEGIN;\n" + "\n".join(lines) + "\nCOMMIT;\n"

    out_sql = os.path.join(tempfile.gettempdir(), "pp-chart-backfill.sql")
    open(out_sql, "w").write(sql_text)
    print(f"\nGenerated {nrows} rows for {len(plans)} account(s) -> {out_sql}")

    if dry:
        print("--dry-run: not writing to the database."); return

    if not assume_yes:
        ans = input(f"\nWrite {nrows} rows into {db}? [y/N] ").strip().lower()
        if ans not in ("y", "yes"):
            print("aborted."); return

    # Back up OUTSIDE MoneyMoney's Database folder (a stray .sqlite in there
    # clutters the app's folder), into ~/MoneyMoney-pp-backups/.
    backup_dir = os.path.expanduser("~/MoneyMoney-pp-backups")
    os.makedirs(backup_dir, exist_ok=True)
    backup = os.path.join(backup_dir, "MoneyMoney-" +
                          datetime.datetime.now().strftime("%Y%m%d-%H%M%S") + ".sqlite")
    shutil.copy2(db, backup)
    print(f"backup: {backup}")
    sql_exec(db, key, sql_text)
    print("done — reopen MoneyMoney to see the value charts.")

if __name__ == "__main__":
    main()
