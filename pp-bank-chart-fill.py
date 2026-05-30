#!/usr/bin/env python3
"""
Fill a bank-synced MoneyMoney portfolio account's value chart from PP history.

For a depot you also track in PortfolioPerformance, MoneyMoney's chart for the
*bank-synced* account is often sparse (few days, little back-history). This
computes the daily value from PP — holdings (replayed from PP's transactions) ×
historical price — and fills the MISSING days in the account's portfolio_chart.

  * Pairs by NAME: the PP portfolio and the MoneyMoney account share a name.
  * Maps holdings to the account's securities by ISIN.
  * INSERT OR IGNORE: MoneyMoney's existing broker points are kept; only gaps and
    the back-history are added (per-security rows + the securities_key=0 total).

Default target portfolio: "Scalable-Capital-Depot" (override with PP_PORTFOLIO).

Usage
-----
  1. QUIT MoneyMoney.
  2. python3 pp-bank-chart-fill.py            # uses ~/.config/pp-bridge/config.json
       PP_FILE=... MM_DB=... MM_KEY=nopasswd PP_PORTFOLIO="..."
       --dry-run   show what would happen, change nothing
       --yes       skip the confirmation prompt
A timestamped backup (~/MoneyMoney-pp-backups/) is made before writing.
"""

import os, sys, io, zipfile, struct, bisect, subprocess, shutil, datetime, tempfile

HOME = os.path.expanduser("~")
DEFAULT_CONFIG = os.path.join(HOME, ".config/pp-bridge/config.json")
DEFAULT_DB = os.path.join(
    HOME,
    "Library/Containers/com.moneymoney-app.retail/Data/Library/Application Support",
    "MoneyMoney/Database/MoneyMoney.sqlite",
)
SHARE = 1e8; QUOTE = 1e8

# --- protobuf wire reader (only what the PP schema needs) -------------------
def _varint(b, i):
    sh = res = 0
    while True:
        x = b[i]; i += 1
        res |= (x & 0x7f) << sh
        if not (x & 0x80): return res, i
        sh += 7

def pb(b):
    out, i, n = {}, 0, len(b)
    while i < n:
        key, i = _varint(b, i); fn, wt = key >> 3, key & 7
        if wt == 0:   v, i = _varint(b, i)
        elif wt == 2: ln, i = _varint(b, i); v = b[i:i+ln]; i += ln
        elif wt == 5: v = struct.unpack("<I", b[i:i+4])[0]; i += 4
        elif wt == 1: v = struct.unpack("<Q", b[i:i+8])[0]; i += 8
        else: break
        out.setdefault(fn, []).append(v)
    return out

def S(d, fn): return d[fn][0].decode("utf-8") if fn in d else None
def I(d, fn): return d[fn][0] if fn in d else None
def M(d, fn): return pb(d[fn][0]) if fn in d else None

def load_pp(path):
    raw = open(path, "rb").read()
    if raw[:2] == b"PK":
        z = zipfile.ZipFile(io.BytesIO(raw))
        raw = z.read([n for n in z.namelist() if n.endswith("portfolio")][0])
    if raw[:6] != b"PPPBV1": sys.exit("error: not a PPPBV1 PortfolioPerformance file")
    return pb(raw[6:])

# --- sqlcipher helpers ------------------------------------------------------
def sqlcipher_bin():
    b = shutil.which("sqlcipher")
    if not b: sys.exit("error: `sqlcipher` not found on PATH (brew install sqlcipher)")
    return b

def q(db, key, query):
    r = subprocess.run([sqlcipher_bin(), db],
                       input=f"PRAGMA key='{key}';\n.mode list\n.separator |\n{query}\n",
                       capture_output=True, text=True)
    if r.returncode != 0 and r.stderr.strip(): sys.exit("sqlcipher: " + r.stderr.strip())
    return [l.split("|") for l in r.stdout.splitlines() if l and l != "ok"]

def execute(db, key, sql):
    r = subprocess.run([sqlcipher_bin(), db], input=f"PRAGMA key='{key}';\n{sql}\n",
                       capture_output=True, text=True)
    msg = (r.stderr + "\n".join(l for l in r.stdout.splitlines() if l != "ok")).strip()
    if msg: print("sqlcipher:", msg, file=sys.stderr)

def epoch_day_today():
    return (datetime.date.today() - datetime.date(1970, 1, 1)).days

# --- per-ISIN daily value of a PP portfolio ---------------------------------
def daily_values(client, portfolio_name, wanted_isins):
    secs = [pb(v) for v in client.get(2, [])]
    sec_by_uuid = {S(s, 1): s for s in secs}
    isin_by_uuid = {S(s, 1): S(s, 7) for s in secs}
    ports = {S(pb(v), 2): S(pb(v), 1) for v in client.get(4, [])}  # name -> uuid
    puid = ports.get(portfolio_name)
    if not puid: sys.exit(f"error: no PP portfolio named '{portfolio_name}'")
    txns = [pb(v) for v in client.get(5, [])]

    def tday(t):
        ts = M(t, 9); return (I(ts, 1) or 0) // 86400 if ts else None

    deltas = {}  # security uuid -> {day: delta shares}
    for t in txns:
        ty = I(t, 2) or 0; sh = (I(t, 12) or 0) / SHARE
        port, oport, sec, d = S(t, 4), S(t, 6), S(t, 14), tday(t)
        if not sec or d is None: continue
        dd = deltas.setdefault(sec, {})
        if port == puid:
            if ty in (0, 2):   dd[d] = dd.get(d, 0) + sh
            elif ty in (1, 3): dd[d] = dd.get(d, 0) - sh
            elif ty == 4:      dd[d] = dd.get(d, 0) - sh
        if oport == puid and ty == 4: dd[d] = dd.get(d, 0) + sh

    today = epoch_day_today()
    out = {}  # isin -> {day: value}
    for su, dd in deltas.items():
        if not dd: continue
        isin = isin_by_uuid.get(su)
        if isin not in wanted_isins: continue
        sec = sec_by_uuid[su]
        hist = sorted((I(pb(p), 1), (I(pb(p), 2) or 0) / QUOTE) for p in sec.get(13, []))
        days = [h[0] for h in hist]
        if not days: continue
        ev = sorted(dd); cum = 0.0; ei = 0; vals = {}
        for day in range(ev[0], today + 1):
            while ei < len(ev) and ev[ei] == day: cum += dd[ev[ei]]; ei += 1
            if abs(cum) < 1e-9: continue
            j = bisect.bisect_right(days, day) - 1
            if j >= 0: vals[day] = cum * hist[j][1]
        if vals: out[isin] = vals
    return out

# --- main -------------------------------------------------------------------
def main():
    dry = "--dry-run" in sys.argv; assume_yes = "--yes" in sys.argv
    pp = os.environ.get("PP_FILE")
    if not pp and os.path.exists(DEFAULT_CONFIG):
        import json; pp = json.load(open(DEFAULT_CONFIG)).get("file")
    if not pp: sys.exit("error: no PP file. Set PP_FILE=... or create " + DEFAULT_CONFIG)
    pp = os.path.expanduser(pp)
    db = os.path.expanduser(os.environ.get("MM_DB", DEFAULT_DB))
    key = os.environ.get("MM_KEY", "nopasswd")
    portfolio = os.environ.get("PP_PORTFOLIO", "Scalable-Capital-Depot")
    for p in (pp, db):
        if not os.path.exists(p): sys.exit(f"error: not found: {p}")
    print(f"PP file: {pp}\nMoneyMoney DB: {db}\nPortfolio: {portfolio}\n")

    if subprocess.run(["pgrep", "-x", "MoneyMoney"], capture_output=True).returncode == 0 and not dry:
        sys.exit("error: MoneyMoney is running — quit it first.")

    # Find the bank-synced MoneyMoney account with this name (account column is a
    # bank number, not the PP UUID) and its securities (securities_key by ISIN).
    client = load_pp(pp)
    base = S(client, 12) or "EUR"
    pp_uuid = {S(pb(v), 2): S(pb(v), 1) for v in client.get(4, [])}.get(portfolio)
    rows = q(db, key, f"SELECT rowid, coalesce(account,'') FROM accounts WHERE name='{portfolio}';")
    cands = [int(r[0]) for r in rows if r[1] != (pp_uuid or "")]
    if not cands: sys.exit(f"error: no bank-synced MoneyMoney account named '{portfolio}'")
    if len(cands) > 1: sys.exit(f"error: multiple accounts named '{portfolio}': {cands}")
    ak = cands[0]
    seckey_by_isin = {}
    for rid, isin in q(db, key, f"SELECT rowid, coalesce(isin,'') FROM securities "
                                f"WHERE account_key={ak} AND (deleted IS NULL OR deleted=0);"):
        if isin: seckey_by_isin[isin] = int(rid)
    if not seckey_by_isin: sys.exit(f"error: account {ak} has no securities with ISINs")
    print(f"MoneyMoney account_key={ak}, {len(seckey_by_isin)} securities by ISIN")

    series = daily_values(client, portfolio, set(seckey_by_isin))   # isin -> {day: value}
    missing = set(seckey_by_isin) - set(series)
    if missing: print(f"  note: no PP series for ISIN(s): {', '.join(missing)}")

    all_days = sorted(set().union(*[set(v) for v in series.values()])) if series else []
    if not all_days: sys.exit("nothing to fill (no PP values computed).")
    isod = lambda d: datetime.date(1970, 1, 1) + datetime.timedelta(days=d)
    print(f"PP value series spans {isod(all_days[0])} .. {isod(all_days[-1])} "
          f"({len(all_days)} days)\n")

    lines = []
    for day in all_days:
        ts = day * 86400 + 43200
        held = [(seckey_by_isin[i], v[day]) for i, v in series.items() if day in v]
        total = sum(x for _, x in held)
        lines.append(f"INSERT OR IGNORE INTO portfolio_chart "
                     f"(account_key,currency,timestamp,balance,securities_key) "
                     f"VALUES ({ak},'{base}',{ts},{total:.6f},0);")
        for k, v in held:
            lines.append(f"INSERT OR IGNORE INTO portfolio_chart "
                         f"(account_key,currency,timestamp,balance,securities_key) "
                         f"VALUES ({ak},'{base}',{ts},{v:.6f},{k});")
    sql = "BEGIN;\n" + "\n".join(lines) + "\nCOMMIT;\n"

    have = q(db, key, f"SELECT count(*) FROM portfolio_chart WHERE account_key={ak} AND securities_key=0;")[0][0]
    print(f"Account currently has {have} total-line points; this adds up to "
          f"{len(all_days)} day(s) of history (existing days are kept).")
    out_sql = os.path.join(tempfile.gettempdir(), "pp-bank-chart-fill.sql")
    open(out_sql, "w").write(sql)
    print(f"Generated {len(lines)} rows -> {out_sql}")
    if dry: print("--dry-run: not writing."); return
    if not assume_yes and input("\nApply? [y/N] ").strip().lower() not in ("y", "yes"):
        print("aborted."); return

    bdir = os.path.expanduser("~/MoneyMoney-pp-backups"); os.makedirs(bdir, exist_ok=True)
    bk = os.path.join(bdir, "MoneyMoney-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S") + ".sqlite")
    shutil.copy2(db, bk); print(f"backup: {bk}")
    execute(db, key, sql)
    print("done — reopen MoneyMoney to see the filled chart.")

if __name__ == "__main__":
    main()
