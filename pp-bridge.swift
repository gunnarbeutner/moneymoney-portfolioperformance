// pp-bridge — serves PortfolioPerformance data as JSON for the MoneyMoney extension.
//
// MoneyMoney's Lua sandbox has no filesystem access, so it cannot read your
// .portfolio file directly. This tiny helper reads the file, computes the
// current value of each PP portfolio (holdings x latest price), and serves it
// as JSON on http://127.0.0.1:<port>. The MoneyMoney extension fetches from here.
//
// No external dependencies. Build:  swiftc -O pp-bridge.swift -o pp-bridge
//
// It reads config from a JSON file (path given as argv[1], default
// ~/.config/pp-bridge/config.json) with keys: file, port, token, skipEmpty,
// skipRetired, includeAccounts.

import Foundation
import Network
import Compression
import Security
import CryptoKit

// MARK: - Config

struct Config {
    var file: String
    var port: UInt16 = 9000
    var token: String = ""           // auth token; loaded from keychain at runtime, never from disk
    var skipEmpty: Bool = true       // hide portfolios with no current holdings
    var skipRetired: Bool = true     // hide retired (archived) portfolios
    var includeAccounts: Bool = false // also expose cash accounts (off by default)
    var includeTransactions: Bool = true // emit a per-portfolio trade ledger account
    var keychainService: String = "de.beutner.pp-bridge" // keychain item service/label
    var certSHA256: String = ""      // DER SHA-256 of our cert (required; exact match)
}

func loadConfig(_ path: String) -> Config {
    guard let data = FileManager.default.contents(atPath: path),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        FileHandle.standardError.write("pp-bridge: cannot read config at \(path)\n".data(using: .utf8)!)
        exit(2)
    }
    guard let file = obj["file"] as? String, !file.isEmpty else {
        FileHandle.standardError.write("pp-bridge: config is missing required \"file\" key\n".data(using: .utf8)!)
        exit(2)
    }
    var c = Config(file: (file as NSString).expandingTildeInPath)
    if let p = obj["port"] as? Int { c.port = UInt16(p) }
    if let b = obj["skipEmpty"] as? Bool { c.skipEmpty = b }
    if let b = obj["skipRetired"] as? Bool { c.skipRetired = b }
    if let b = obj["includeAccounts"] as? Bool { c.includeAccounts = b }
    if let b = obj["includeTransactions"] as? Bool { c.includeTransactions = b }
    if let s = obj["keychainService"] as? String, !s.isEmpty { c.keychainService = s }
    guard let sha = obj["certSHA256"] as? String, !sha.isEmpty else {
        FileHandle.standardError.write("pp-bridge: config is missing required \"certSHA256\" key\n".data(using: .utf8)!)
        exit(2)
    }
    c.certSHA256 = sha
    // Secrets (token, TLS identity) are never read from disk — only the keychain.
    return c
}

// Read a generic-password secret from the login keychain (no prompt: the
// installer grants this binary access to the item via its ACL).
func keychainPassword(service: String, account: String) -> String? {
    let q: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecAttrAccount as String: account,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
          let data = item as? Data else { return nil }
    return String(data: data, encoding: .utf8)
}

// Load our TLS identity from the keychain. We identify OUR certificate by its
// exact DER SHA-256 fingerprint (recorded in the config by the installer) and
// then pair it with its private key. Fingerprint is the ONLY match criterion —
// we never query kSecClassIdentity by label (that filter can be ignored and
// return an unrelated identity such as an Apple Developer cert, triggering a
// spurious prompt) and never match on CN (not unique).
func keychainIdentity(sha256Hex: String) -> sec_identity_t? {
    let want = sha256Hex.lowercased()
    let q: [String: Any] = [
        kSecClass as String: kSecClassCertificate,
        kSecMatchLimit as String: kSecMatchLimitAll,
        kSecReturnRef as String: true,
    ]
    var result: CFTypeRef?
    guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess,
          let certs = result as? [SecCertificate] else { return nil }
    for cert in certs {
        let der = SecCertificateCopyData(cert) as Data
        let hex = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        guard hex == want else { continue }
        var identity: SecIdentity?
        if SecIdentityCreateWithCertificate(nil, cert, &identity) == errSecSuccess,
           let identity = identity {
            warmUpPrivateKey(identity)            // force any keychain prompt now, at startup
            return sec_identity_create(identity)  // accesses only OUR key (ACL-granted)
        }
    }
    return nil
}

// Exercise the private key once at startup with a throwaway signature. Creating
// the identity doesn't touch the key — only the TLS handshake does — so without
// this the keychain authorization prompt (shown for each freshly built, unsigned
// binary) would appear on MoneyMoney's first connection. Doing it here moves the
// prompt to install/restart time instead.
func warmUpPrivateKey(_ identity: SecIdentity) {
    var priv: SecKey?
    guard SecIdentityCopyPrivateKey(identity, &priv) == errSecSuccess, let priv = priv else { return }
    var err: Unmanaged<CFError>?
    _ = SecKeyCreateSignature(priv, .rsaSignatureMessagePKCS1v15SHA256,
                              Data("pp-bridge-warmup".utf8) as CFData, &err)
    err?.release()
    log("TLS private key ready")
}

// Load a PKCS#12 (.p12) into a sec_identity_t for TLS. MoneyMoney's Connection
// is HTTPS-only, so the helper must serve TLS with a cert macOS trusts.
// MARK: - ZIP (single entry, deflate) — the .portfolio container

enum PPError: Error { case format(String) }

func readLE16(_ d: Data, _ o: Int) -> Int { Int(d[o]) | (Int(d[o+1]) << 8) }
func readLE32(_ d: Data, _ o: Int) -> Int {
    Int(d[o]) | (Int(d[o+1]) << 8) | (Int(d[o+2]) << 16) | (Int(d[o+3]) << 24)
}

// Returns the decompressed bytes of the entry whose name ends with `suffix`.
func unzipEntry(_ zip: Data, suffix: String) throws -> Data {
    let n = zip.count
    let base = zip.startIndex
    func at(_ i: Int) -> Int { base + i }
    // Find End Of Central Directory (sig 0x06054b50), scanning backwards.
    var eocd = -1
    var i = n - 22
    while i >= 0 {
        if readLE32(zip, at(i)) == 0x06054b50 { eocd = i; break }
        i -= 1
    }
    if eocd < 0 { throw PPError.format("no EOCD; not a zip") }
    let count = readLE16(zip, at(eocd + 10))
    var cd = readLE32(zip, at(eocd + 16))    // central directory offset
    for _ in 0..<count {
        if readLE32(zip, at(cd)) != 0x02014b50 { throw PPError.format("bad central dir entry") }
        let method = readLE16(zip, at(cd + 10))
        let compSize = readLE32(zip, at(cd + 20))
        let uncompSize = readLE32(zip, at(cd + 24))
        let nameLen = readLE16(zip, at(cd + 28))
        let extraLen = readLE16(zip, at(cd + 30))
        let commentLen = readLE16(zip, at(cd + 32))
        let lho = readLE32(zip, at(cd + 42))   // local header offset
        let nameStart = at(cd + 46)
        let name = String(data: zip.subdata(in: nameStart..<(nameStart + nameLen)), encoding: .utf8) ?? ""
        if name.hasSuffix(suffix) {
            // Parse local file header to find where data begins.
            if readLE32(zip, at(lho)) != 0x04034b50 { throw PPError.format("bad local header") }
            let lNameLen = readLE16(zip, at(lho + 26))
            let lExtraLen = readLE16(zip, at(lho + 28))
            let dataStart = at(lho + 30 + lNameLen + lExtraLen)
            let comp = zip.subdata(in: dataStart..<(dataStart + compSize))
            if method == 0 { return comp }                    // stored
            return try inflate(comp, expected: uncompSize)     // deflate
        }
        cd += 46 + nameLen + extraLen + commentLen
    }
    throw PPError.format("entry *\(suffix) not found in zip")
}

// Raw DEFLATE (as stored in zip) -> bytes, using Apple's Compression framework.
func inflate(_ input: Data, expected: Int) throws -> Data {
    var dst = Data(count: max(expected, 1))
    let produced = dst.withUnsafeMutableBytes { (dstPtr: UnsafeMutableRawBufferPointer) -> Int in
        input.withUnsafeBytes { (srcPtr: UnsafeRawBufferPointer) -> Int in
            compression_decode_buffer(
                dstPtr.bindMemory(to: UInt8.self).baseAddress!, expected,
                srcPtr.bindMemory(to: UInt8.self).baseAddress!, input.count,
                nil, COMPRESSION_ZLIB)   // COMPRESSION_ZLIB decodes raw DEFLATE on Apple platforms
        }
    }
    if produced == 0 { throw PPError.format("inflate failed") }
    return dst.prefix(produced)
}

// MARK: - Protobuf wire reader (proto3, only what we need)

struct PBField { let wire: Int; let varint: UInt64; let bytes: Data }

// Parse a message body into field number -> [values].
func pbParse(_ data: Data) -> [Int: [PBField]] {
    var out: [Int: [PBField]] = [:]
    var i = data.startIndex
    let end = data.endIndex
    func varint() -> UInt64 {
        var shift: UInt64 = 0, result: UInt64 = 0
        while i < end {
            let b = data[i]; i += 1
            result |= UInt64(b & 0x7f) << shift
            if b & 0x80 == 0 { break }
            shift += 7
        }
        return result
    }
    while i < end {
        let key = varint()
        let fn = Int(key >> 3), wt = Int(key & 7)
        switch wt {
        case 0:
            let v = varint()
            out[fn, default: []].append(PBField(wire: 0, varint: v, bytes: Data()))
        case 2:
            let len = Int(varint())
            let sub = data.subdata(in: i..<(i + len)); i += len
            out[fn, default: []].append(PBField(wire: 2, varint: 0, bytes: sub))
        case 5:
            let sub = data.subdata(in: i..<(i + 4)); i += 4
            out[fn, default: []].append(PBField(wire: 5, varint: 0, bytes: sub))
        case 1:
            let sub = data.subdata(in: i..<(i + 8)); i += 8
            out[fn, default: []].append(PBField(wire: 1, varint: 0, bytes: sub))
        default:
            return out // unknown wire type: stop (defensive)
        }
    }
    return out
}

extension Dictionary where Key == Int, Value == [PBField] {
    func str(_ fn: Int) -> String? {
        guard let b = self[fn]?.first?.bytes else { return nil }
        return String(data: b, encoding: .utf8)
    }
    func int(_ fn: Int) -> Int64? {
        guard let v = self[fn]?.first?.varint else { return nil }
        return Int64(bitPattern: v)
    }
    func msg(_ fn: Int) -> [Int: [PBField]]? {
        guard let b = self[fn]?.first?.bytes else { return nil }
        return pbParse(b)
    }
    func msgs(_ fn: Int) -> [[Int: [PBField]]] {
        (self[fn] ?? []).map { pbParse($0.bytes) }
    }
}

// MARK: - PP domain model & scaling

// PortfolioPerformance fixed-point scaling factors.
let SHARE = 1e8      // Values.Share  (8 decimals)
let MONEY = 100.0    // Values.Amount (2 decimals, "cents")
let QUOTE = 1e8      // Values.Quote  (8 decimals)

struct Security {
    let uuid: String
    let name: String
    let currency: String?
    let isin: String?
    let ticker: String?
    let wkn: String?
    let price: Double?       // latest close, in `currency`
    let priceDate: Int64?    // epoch day
}

struct TxOut {
    let date: Int64          // epoch seconds (UTC)
    let type: String         // display label, e.g. "Kauf"
    let amount: Double       // signed cash effect (buys negative, sells/dividends positive)
    let securityName: String?
    let shares: Double
    let note: String?
}

struct PortfolioOut {
    let uuid: String
    let name: String
    let currency: String
    let retired: Bool
    // purchase = moving-average cost basis per share (base currency), or nil if unknown.
    var positions: [(sec: Security, shares: Double, purchase: Double?)]
    var transactions: [TxOut] = []
}

// Label + cash-effect sign for a PP transaction type, or nil for types that
// don't belong on a per-portfolio ledger (pure cash: DEPOSIT/REMOVAL/CASH_TRANSFER).
func txMeta(_ type: Int) -> (label: String, sign: Double)? {
    switch type {
    case 0:  return ("Kauf", -1)                 // PURCHASE
    case 1:  return ("Verkauf", 1)               // SALE
    case 2:  return ("Einlieferung", -1)         // INBOUND_DELIVERY (value as cost basis)
    case 3:  return ("Auslieferung", 1)          // OUTBOUND_DELIVERY
    case 4:  return ("Übertrag", 0)              // SECURITY_TRANSFER (no cash)
    case 8:  return ("Dividende", 1)             // DIVIDEND
    case 9:  return ("Zinsen", 1)                // INTEREST
    case 10: return ("Zinsbelastung", -1)        // INTEREST_CHARGE
    case 11: return ("Steuer", -1)               // TAX
    case 12: return ("Steuererstattung", 1)      // TAX_REFUND
    case 13: return ("Gebühr", -1)               // FEE
    case 14: return ("Gebührenerstattung", 1)    // FEE_REFUND
    default: return nil                          // DEPOSIT / REMOVAL / CASH_TRANSFER
    }
}

struct AccountOut {
    let uuid: String
    let name: String
    let currency: String
    let retired: Bool
    var balance: Double
}

struct Parsed {
    var baseCurrency: String
    var portfolios: [PortfolioOut]
    var accounts: [AccountOut]
    var version: Int64
}

func epochDayToISO(_ day: Int64) -> String {
    let secs = TimeInterval(day) * 86400
    let d = Date(timeIntervalSince1970: secs)
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd"; f.timeZone = TimeZone(identifier: "UTC")
    return f.string(from: d)
}

func timestampSeconds(_ ts: [Int: [PBField]]?) -> Int64? { ts?.int(1) }

func parsePortfolio(_ raw: Data) throws -> Parsed {
    guard raw.count > 6, raw.prefix(6) == Data("PPPBV1".utf8) else {
        throw PPError.format("missing PPPBV1 signature (not the binary format?)")
    }
    let client = pbParse(raw.subdata(in: (raw.startIndex + 6)..<raw.endIndex))
    let base = client.str(12) ?? "EUR"
    let version = client.int(1) ?? 0

    // Securities (field 2)
    var secByUuid: [String: Security] = [:]
    for s in client.msgs(2) {
        guard let uuid = s.str(1) else { continue }
        var price: Double? = nil; var pdate: Int64? = nil
        if let latest = s.msg(16), let close = latest.int(2) {   // PFullHistoricalPrice
            price = Double(close) / QUOTE; pdate = latest.int(1)
        } else if let last = s[13]?.last {                       // fall back to last historical price
            let p = pbParse(last.bytes)
            if let close = p.int(2) { price = Double(close) / QUOTE; pdate = p.int(1) }
        }
        secByUuid[uuid] = Security(
            uuid: uuid, name: s.str(3) ?? uuid, currency: s.str(4),
            isin: s.str(7), ticker: s.str(8), wkn: s.str(9),
            price: price, priceDate: pdate)
    }

    // Accounts (field 3) and Portfolios (field 4)
    var accounts: [String: AccountOut] = [:]
    for a in client.msgs(3) {
        guard let uuid = a.str(1) else { continue }
        accounts[uuid] = AccountOut(uuid: uuid, name: a.str(2) ?? uuid,
            currency: a.str(3) ?? base, retired: (a.int(5) ?? 0) != 0, balance: 0)
    }
    var portfolios: [String: PortfolioOut] = [:]
    var portfolioOrder: [String] = []
    for p in client.msgs(4) {
        guard let uuid = p.str(1) else { continue }
        portfolios[uuid] = PortfolioOut(uuid: uuid, name: p.str(2) ?? uuid,
            currency: base, retired: (p.int(4) ?? 0) != 0, positions: [])
        portfolioOrder.append(uuid)
    }

    // Holdings & balances from transactions (field 5). Refs are by UUID.
    let txns = client.msgs(5)

    // A security -> portfolio map, so dividends/taxes (which carry a security
    // but no portfolio) can be attributed to the right portfolio's ledger.
    var secToPortfolio: [String: String] = [:]
    for t in txns {
        if let port = t.str(4), let sec = t.str(14) { secToPortfolio[sec] = port }
    }
    // Per-portfolio cash ledger (buys/sells/dividends/...).
    // PP stores a transaction's `amount` as the NET cash that moved, with fees
    // and taxes broken out in `units` (PTransactionUnit: type 1=TAX, 2=FEE).
    // We itemise: the trade line carries the GROSS value and separate Gebühr/
    // Steuer lines carry the deductions, so the three sum back to PP's net.
    var portfolioTxns: [String: [TxOut]] = [:]
    for t in txns {
        let type = Int(t.int(2) ?? 0)
        guard let meta = txMeta(type) else { continue }
        guard let port = t.str(4) ?? t.str(14).flatMap({ secToPortfolio[$0] }) else { continue }
        let amt = Double(t.int(11) ?? 0) / MONEY
        let date = timestampSeconds(t.msg(9)) ?? 0
        let secName = t.str(14).flatMap { secByUuid[$0]?.name }
        let shares = Double(t.int(12) ?? 0) / SHARE
        let note = t.str(13)

        var fee = 0.0, tax = 0.0
        for u in t.msgs(15) {
            let ua = Double(u.int(2) ?? 0) / MONEY
            switch Int(u.int(1) ?? 0) {
            case 2: fee += ua     // FEE
            case 1: tax += ua     // TAX
            default: break        // GROSS_VALUE — derived below
            }
        }
        // Net (signed) = main + (−fee) + (−tax)  ⇒  main = sign·amount + fee + tax.
        let mainAmount = meta.sign * amt + fee + tax
        portfolioTxns[port, default: []].append(TxOut(
            date: date, type: meta.label, amount: mainAmount,
            securityName: secName, shares: shares, note: note))
        if fee != 0 {
            portfolioTxns[port, default: []].append(TxOut(
                date: date, type: "Gebühr", amount: -fee,
                securityName: secName, shares: 0, note: note))
        }
        if tax != 0 {
            portfolioTxns[port, default: []].append(TxOut(
                date: date, type: "Steuer", amount: -tax,
                securityName: secName, shares: 0, note: note))
        }
    }

    // shares per (portfolio uuid, security uuid)
    var holdings: [String: [String: Double]] = [:]
    for t in txns {
        let type = Int(t.int(2) ?? 0)
        let amount = Double(t.int(11) ?? 0) / MONEY
        let shares = Double(t.int(12) ?? 0) / SHARE
        let acct = t.str(3), port = t.str(4)
        let oacct = t.str(5), oport = t.str(6), sec = t.str(14)
        // share movements
        if let port = port, let sec = sec {
            switch type {
            case 0, 2: holdings[port, default: [:]][sec, default: 0] += shares   // PURCHASE, INBOUND_DELIVERY
            case 1, 3: holdings[port, default: [:]][sec, default: 0] -= shares   // SALE, OUTBOUND_DELIVERY
            case 4:                                                              // SECURITY_TRANSFER
                holdings[port, default: [:]][sec, default: 0] -= shares
                if let oport = oport { holdings[oport, default: [:]][sec, default: 0] += shares }
            default: break
            }
        }
        // cash movements
        if let acct = acct, var a = accounts[acct] {
            switch type {
            case 0: a.balance -= amount   // PURCHASE
            case 1: a.balance += amount   // SALE
            case 6: a.balance += amount   // DEPOSIT
            case 7: a.balance -= amount   // REMOVAL
            case 8: a.balance += amount   // DIVIDEND
            case 9: a.balance += amount   // INTEREST
            case 10: a.balance -= amount  // INTEREST_CHARGE
            case 11: a.balance -= amount  // TAX
            case 12: a.balance += amount  // TAX_REFUND
            case 13: a.balance -= amount  // FEE
            case 14: a.balance += amount  // FEE_REFUND
            case 5:                       // CASH_TRANSFER
                a.balance -= amount
                if let oacct = oacct, var o = accounts[oacct] { o.balance += amount; accounts[oacct] = o }
            default: break
            }
            accounts[acct] = a
        }
    }

    // Cost basis per (portfolio uuid, security uuid), in base currency, by moving
    // average — so a partial sale reduces the basis proportionally, matching the
    // "Einstandskurs" a broker reports. PP stores a buy's field-11 `amount` as the
    // total cash that moved (gross + fee + tax, the fee/tax broken out in `units`).
    // We include the purchase fee in the basis (acquisition cost, as a broker
    // reports it) but not tax, so the share cost is amount − tax. Sales reduce
    // shares and basis at the running average; a security transfer carries its
    // basis to the receiving portfolio. Processed in date order so transfers see a
    // basis that already exists on the source side.
    var costBasis: [String: [String: Double]] = [:]   // port -> sec -> total cost
    var runShares: [String: [String: Double]] = [:]   // port -> sec -> running shares
    let dated = txns.map { (t: $0, date: timestampSeconds($0.msg(9)) ?? 0) }
                    .sorted { $0.date < $1.date }
    for e in dated {
        let t = e.t
        let type = Int(t.int(2) ?? 0)
        guard let sec = t.str(14) else { continue }
        let qty = Double(t.int(12) ?? 0) / SHARE
        let amt = Double(t.int(11) ?? 0) / MONEY
        var tax = 0.0
        for u in t.msgs(15) {
            let ua = Double(u.int(2) ?? 0) / MONEY
            if Int(u.int(1) ?? 0) == 1 { tax += ua }   // 1 = TAX (fee is kept in the basis)
        }
        func avg(_ port: String) -> Double {
            let s = runShares[port]?[sec] ?? 0
            return s > 1e-12 ? (costBasis[port]?[sec] ?? 0) / s : 0
        }
        switch type {
        case 0, 2:  // PURCHASE, INBOUND_DELIVERY — acquisition cost incl. fee (cash paid minus tax)
            guard let port = t.str(4) else { continue }
            costBasis[port, default: [:]][sec, default: 0] += (amt - tax)
            runShares[port, default: [:]][sec, default: 0] += qty
        case 1, 3:  // SALE, OUTBOUND_DELIVERY — drop basis at the running average
            guard let port = t.str(4) else { continue }
            let a = avg(port)
            costBasis[port, default: [:]][sec, default: 0] -= a * qty
            runShares[port, default: [:]][sec, default: 0] -= qty
        case 4:     // SECURITY_TRANSFER — move basis with the shares
            guard let port = t.str(4) else { continue }
            let a = avg(port)
            costBasis[port, default: [:]][sec, default: 0] -= a * qty
            runShares[port, default: [:]][sec, default: 0] -= qty
            if let oport = t.str(6) {
                costBasis[oport, default: [:]][sec, default: 0] += a * qty
                runShares[oport, default: [:]][sec, default: 0] += qty
            }
        default: break
        }
    }

    // Assemble portfolios with positions in original order.
    var outPortfolios: [PortfolioOut] = []
    for uuid in portfolioOrder {
        guard var p = portfolios[uuid] else { continue }
        let held = holdings[uuid] ?? [:]
        for (su, sh) in held where abs(sh) > 1e-9 {
            if let sec = secByUuid[su] {
                // Per-share purchase price; only when we have a positive cost basis
                // (avoids showing a fake 100% gain for airdrops / unfunded holdings).
                let cost = costBasis[uuid]?[su] ?? 0
                let pp = cost > 1e-6 ? cost / sh : nil
                p.positions.append((sec, sh, pp))
            }
        }
        // sort positions by descending value (nicer display)
        p.positions.sort { (a, b) in
            (a.shares * (a.sec.price ?? 0)) > (b.shares * (b.sec.price ?? 0))
        }
        p.transactions = (portfolioTxns[uuid] ?? []).sorted { $0.date > $1.date }
        outPortfolios.append(p)
    }
    return Parsed(baseCurrency: base, portfolios: outPortfolios,
                  accounts: Array(accounts.values), version: version)
}

// MARK: - JSON output

// Format a share quantity without trailing zeros (e.g. 15.0 -> "15", 0.42 -> "0.42").
func trimShares(_ x: Double) -> String {
    if x == x.rounded() { return String(Int(x)) }
    return String(format: "%g", x)
}

func buildJSON(_ parsed: Parsed, config: Config, generatedAt: String) -> Data {
    func secJSON(_ sec: Security, _ shares: Double, _ purchase: Double?) -> [String: Any] {
        let price = sec.price ?? 0
        var o: [String: Any] = [
            "name": sec.name,
            "quantity": shares,
            "price": price,
            "currency": sec.currency ?? parsed.baseCurrency,
            "amount": shares * price,
        ]
        if let v = sec.isin { o["isin"] = v }
        if let v = sec.ticker { o["ticker"] = v }
        if let v = sec.wkn { o["wkn"] = v }
        if let d = sec.priceDate {
            o["priceDate"] = epochDayToISO(d)
            o["priceTimestamp"] = d * 86400   // POSIX seconds (UTC midnight of the quote day)
        }
        // Cost basis per share ("Einstandskurs"), so MoneyMoney can show gain/loss.
        // It's derived from PP's cash transactions and so is in the base currency;
        // only emit it when the security is priced in that same currency, otherwise
        // MoneyMoney would compare an EUR purchase price against a foreign `price`.
        if let pp = purchase, (sec.currency ?? parsed.baseCurrency) == parsed.baseCurrency {
            o["purchasePrice"] = pp
            o["purchaseCurrency"] = parsed.baseCurrency
        }
        return o
    }
    func txJSON(_ t: TxOut) -> [String: Any] {
        // Build a readable purpose: type + security + share count where relevant.
        var purpose = t.type
        if let s = t.securityName {
            purpose += ": \(s)"
            if abs(t.shares) > 1e-9 { purpose += " (\(trimShares(t.shares)))" }
        }
        if let n = t.note, !n.isEmpty { purpose += " — \(n)" }
        var o: [String: Any] = [
            "date": t.date,
            "type": t.type,
            "amount": t.amount,
            "purpose": purpose,
        ]
        if let s = t.securityName { o["security"] = s }
        if abs(t.shares) > 1e-9 { o["shares"] = t.shares }
        return o
    }
    var accountsArr: [[String: Any]] = []
    for p in parsed.portfolios {
        if config.skipRetired && p.retired { continue }
        // Stock (holdings) account — hidden when it has no positions if skipEmpty.
        let showStock = !(config.skipEmpty && p.positions.isEmpty)
        if showStock {
            let secs = p.positions.map { secJSON($0.sec, $0.shares, $0.purchase) }
            let total = secs.reduce(0.0) { $0 + (($1["amount"] as? Double) ?? 0) }
            accountsArr.append([
                "id": p.uuid, "name": p.name, "kind": "portfolio",
                "currency": p.currency, "balance": total, "securities": secs,
            ])
        }
        // Companion ledger account holding this portfolio's trade transactions.
        // Created whenever the portfolio is shown (or already has transactions) so
        // it exists for future activity even when currently empty — e.g. a wallet
        // that only ever received an incoming transfer. Reported balance is 0:
        // it's a pass-through ledger (the funding side lives in your real
        // accounts); use pp-cash-migrate.py to reconcile it.
        if config.includeTransactions && (showStock || !p.transactions.isEmpty) {
            let txs = p.transactions.map(txJSON)
            accountsArr.append([
                "id": p.uuid + "-tx", "name": p.name + " (Verrechnung)",
                "kind": "transactions", "currency": p.currency,
                "balance": 0, "transactions": txs,
            ])
        }
    }
    if config.includeAccounts {
        for a in parsed.accounts {
            if config.skipRetired && a.retired { continue }
            accountsArr.append([
                "id": a.uuid, "name": a.name, "kind": "cash",
                "currency": a.currency, "balance": a.balance,
            ])
        }
    }
    let root: [String: Any] = [
        "generatedAt": generatedAt,
        "baseCurrency": parsed.baseCurrency,
        "ppVersion": parsed.version,
        "accounts": accountsArr,
    ]
    return (try? JSONSerialization.data(withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys])) ?? Data("{}".utf8)
}

// MARK: - Cache (re-read file only when it changes)

final class Cache {
    let config: Config
    private var sig: String = ""
    private var payload: Data = Data("{}".utf8)
    private let lock = NSLock()
    init(_ config: Config) { self.config = config }

    func current() -> Data {
        lock.lock(); defer { lock.unlock() }
        let attrs = try? FileManager.default.attributesOfItem(atPath: config.file)
        let mtime = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs?[.size] as? Int) ?? 0
        let newSig = "\(mtime)-\(size)"
        if newSig != sig {
            do {
                guard let zip = FileManager.default.contents(atPath: config.file) else {
                    throw PPError.format("cannot read file at \(config.file)")
                }
                let inner: Data
                if zip.prefix(2) == Data([0x50, 0x4b]) {            // "PK" -> zip container
                    inner = try unzipEntry(zip, suffix: ".portfolio")
                } else {
                    inner = zip                                     // plain PPPBV1 (or xml, which would fail below)
                }
                let parsed = try parsePortfolio(inner)
                let stamp = ISO8601DateFormatter().string(from: Date())
                payload = buildJSON(parsed, config: config, generatedAt: stamp)
                sig = newSig
                log("reloaded \(config.file): \(parsed.portfolios.count) portfolios")
            } catch {
                let msg = "\(error)"
                payload = Data("{\"error\":\(jsonString(msg))}".utf8)
                log("parse error: \(msg)")
            }
        }
        return payload
    }
}

func jsonString(_ s: String) -> String {
    let d = try? JSONSerialization.data(withJSONObject: [s])
    let arr = String(data: d ?? Data("[\"\"]".utf8), encoding: .utf8) ?? "[\"\"]"
    return String(arr.dropFirst().dropLast())  // strip [ ]
}

func log(_ s: String) {
    FileHandle.standardError.write("pp-bridge: \(s)\n".data(using: .utf8)!)
}

// MARK: - Minimal HTTP server (loopback only)

final class Server {
    let cache: Cache
    let config: Config
    let queue = DispatchQueue(label: "pp-bridge.server")
    init(_ cache: Cache) { self.cache = cache; self.config = cache.config }

    func start() {
        // TLS identity comes only from the keychain (never a file on disk).
        guard let secId = keychainIdentity(sha256Hex: config.certSHA256) else {
            log("no TLS identity in keychain (label \(config.keychainService)); refusing to start")
            exit(1)
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, secId)
        let params = NWParameters(tls: tls)
        let scheme = "https"
        // Bind to loopback only — never reachable from the network.
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1",
            port: NWEndpoint.Port(rawValue: config.port)!)
        guard let listener = try? NWListener(using: params) else {
            log("failed to listen on 127.0.0.1:\(config.port)"); exit(1)
        }
        listener.newConnectionHandler = { [weak self] conn in self?.handle(conn) }
        listener.stateUpdateHandler = { state in
            if case .ready = state { log("listening on \(scheme)://127.0.0.1:\(self.config.port)") }
            if case .failed(let e) = state { log("listener failed: \(e)"); exit(1) }
        }
        listener.start(queue: queue)
        dispatchMain()
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            var buf = buffer
            if let data = data { buf.append(data) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(conn, request: buf.subdata(in: buf.startIndex..<range.lowerBound))
            } else if isComplete || error != nil {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)   // keep reading headers
            }
        }
    }

    private func respond(_ conn: NWConnection, request: Data) {
        let head = String(data: request, encoding: .utf8) ?? ""
        let lines = head.split(separator: "\r\n", omittingEmptySubsequences: false)
        let requestLine = lines.first.map(String.init) ?? ""
        let parts = requestLine.split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1]) : "/"

        // Auth: token via "Authorization: Bearer X" or "?token=X". Empty config token = open.
        if !config.token.isEmpty {
            var provided = ""
            for l in lines {
                if l.lowercased().hasPrefix("authorization:") {
                    provided = l.split(separator: " ").last.map(String.init) ?? ""
                }
            }
            if provided.isEmpty, let q = path.split(separator: "?").last,
               let tok = q.split(separator: "&").first(where: { $0.hasPrefix("token=") }) {
                provided = String(tok.dropFirst("token=".count))
            }
            if provided != config.token {
                self.send(conn, status: "401 Unauthorized",
                          body: Data("{\"error\":\"unauthorized\"}".utf8))
                return
            }
        }

        let route = path.split(separator: "?").first.map(String.init) ?? "/"
        switch route {
        case "/", "/accounts", "/health":
            send(conn, status: "200 OK", body: cache.current())
        default:
            send(conn, status: "404 Not Found", body: Data("{\"error\":\"not found\"}".utf8))
        }
    }

    private func send(_ conn: NWConnection, status: String, body: Data) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: application/json; charset=utf-8\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n\r\n"
        var out = Data(header.utf8); out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
    }
}

// MARK: - main

let defaultConfig = ("~/.config/pp-bridge/config.json" as NSString).expandingTildeInPath
let configPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : defaultConfig
var config = loadConfig(configPath)
// Token comes only from the keychain. No file fallback; refuse to run without it.
guard let token = keychainPassword(service: config.keychainService, account: "token"),
      !token.isEmpty else {
    log("no auth token in keychain (service \(config.keychainService)); refusing to start")
    exit(2)
}
config.token = token
let cache = Cache(config)
_ = cache.current()   // warm + surface parse errors at startup
Server(cache).start()
