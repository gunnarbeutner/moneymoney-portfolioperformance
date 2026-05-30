-- PortfolioPerformance — MoneyMoney Web Banking Extension
--
-- Imports PortfolioPerformance "portfolios" (Depots) into MoneyMoney as
-- securities/stock accounts, so non-bank holdings (crypto, real estate, ...)
-- show up automatically instead of being maintained by hand.
--
-- MoneyMoney's Lua sandbox cannot read local files, so this extension talks to
-- the companion "pp-bridge" helper over HTTP. The helper reads your .portfolio
-- file and serves the current holdings as JSON on http://127.0.0.1:<port>.
-- See bridge/pp-bridge.swift and the README for setup.
--
-- Account setup in MoneyMoney (Add account -> "PortfolioPerformance"):
--   Username: the helper URL, e.g.  http://127.0.0.1:9000   (leave blank for the default)
--   Password: the helper token (from ~/.config/pp-bridge/config.json), or blank if none.
--
-- This extension is unsigned. Place it in MoneyMoney's Extensions folder and,
-- if needed, enable unsigned extensions (see README).

WebBanking{
  version       = 1.0,
  country       = "de",
  services      = { "PortfolioPerformance" },
  description   = "Sync PortfolioPerformance portfolios (crypto, real estate, ...) into MoneyMoney via the local pp-bridge helper."
}

local DEFAULT_URL = "https://127.0.0.1:9000"

local baseUrl       -- helper base URL
local token         -- optional bearer token
local connection    -- Connection()
local dataCache     -- decoded JSON from the helper, fetched once per session

-- ---------------------------------------------------------------------------

function SupportsBank (protocol, bankCode)
  return protocol == ProtocolWebBanking and bankCode == "PortfolioPerformance"
end

function InitializeSession (protocol, bankCode, username, reserved, password)
  baseUrl = (username and username:gsub("%s+", "") ~= "") and username:gsub("%s+$", "") or DEFAULT_URL
  baseUrl = baseUrl:gsub("/+$", "")           -- strip trailing slashes
  -- MoneyMoney's Connection is HTTPS-only; normalise so the URL is explicit.
  baseUrl = baseUrl:gsub("^http://", "https://")
  if not baseUrl:match("^https://") then baseUrl = "https://" .. baseUrl end
  token = password
  connection = Connection()
  -- Fail fast with a clear message if the helper isn't reachable.
  fetchData()
end

function ListAccounts (knownAccounts)
  local data = fetchData()
  local accounts = {}
  for _, a in ipairs(data["accounts"] or {}) do
    if a["kind"] == "portfolio" then
      accounts[#accounts + 1] = {
        name          = a["name"],
        accountNumber = a["id"],
        currency      = a["currency"],
        portfolio     = true,
        type          = "AccountTypePortfolio"
      }
    else  -- cash account (only present if the helper has includeAccounts = true)
      accounts[#accounts + 1] = {
        name          = a["name"],
        accountNumber = a["id"],
        currency      = a["currency"],
        type          = "AccountTypeOther"
      }
    end
  end
  return accounts
end

function RefreshAccount (account, since)
  local entry = findAccount(account.accountNumber)
  if not entry then
    return { securities = {} }
  end

  if entry["kind"] == "portfolio" then
    local securities = {}
    for _, s in ipairs(entry["securities"] or {}) do
      securities[#securities + 1] = {
        name           = s["name"],
        isin           = s["isin"],
        securityNumber = s["wkn"],
        market         = s["ticker"],
        quantity       = s["quantity"],
        price          = s["price"],
        currencyOfPrice = s["currency"],
        amount         = s["amount"],
        currencyOfOriginalAmount = s["currency"],
        purchasePrice  = s["purchasePrice"],            -- Einstandskurs (cost basis/share)
        currencyOfPurchasePrice = s["purchaseCurrency"],
        tradeTimestamp = s["priceTimestamp"]
      }
    end
    return { securities = securities }
  elseif entry["kind"] == "transactions" then
    -- companion ledger: the portfolio's buys/sells/dividends as transactions
    local txns = {}
    for _, t in ipairs(entry["transactions"] or {}) do
      txns[#txns + 1] = {
        bookingDate = t["date"],          -- POSIX timestamp
        valueDate   = t["date"],
        amount      = t["amount"],         -- signed (buys negative, sells/dividends positive)
        currency    = entry["currency"],
        name        = t["type"],           -- e.g. "Kauf", "Verkauf", "Dividende"
        purpose     = t["purpose"],
        booked      = true
      }
    end
    return { balance = entry["balance"], transactions = txns }
  else
    -- plain cash account (only present if the helper has includeAccounts = true)
    return { balance = entry["balance"], transactions = {} }
  end
end

function EndSession ()
end

-- ---------------------------------------------------------------------------
-- Helpers

-- Fetch and cache the helper's JSON for the duration of the session.
function fetchData ()
  if dataCache then return dataCache end

  local headers = {}
  if token and token ~= "" then
    headers["Authorization"] = "Bearer " .. token
  end

  local url = baseUrl .. "/accounts"
  local content = connection:request("GET", url, nil, nil, headers)
  if not content or content == "" then
    error(MM.localizeText("Could not reach the pp-bridge helper at ") .. baseUrl ..
          MM.localizeText(". Is it running?"))
  end

  local data = JSON(content):dictionary()
  if data["error"] then
    error(MM.localizeText("pp-bridge error: ") .. tostring(data["error"]))
  end
  dataCache = data
  return dataCache
end

function findAccount (id)
  local data = fetchData()
  for _, a in ipairs(data["accounts"] or {}) do
    if a["id"] == id then return a end
  end
  return nil
end
