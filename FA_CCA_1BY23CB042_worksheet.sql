-- Financial Analytics (BCB701) CCA  |  Roll number R = 42
-- Basket: TECHM, SIEMENS, TCS, MARUTI, JSWSTEEL  |  Benchmark: NSEI  |  Crypto: SOL_USD
-- Rf 6.2%  |  VaR 99%, 5 day horizon  |  Weight cap 40%  |  PD 3%, LGD 35%, EAD Rs 5 lakh
-- FIRST run the whole worksheet once with Run All (Ctrl + Shift + Enter) so every table and view exists.
-- Then highlight individual SELECT queries and press Ctrl + Enter to see each result for screenshots.

USE WAREHOUSE FA_WH; USE DATABASE FA_DB; USE SCHEMA MARKET;

----------------------------------------------------------------------
-- PART A : rows loaded per instrument
----------------------------------------------------------------------
SELECT ticker, COUNT(*) AS rows_loaded,
       MIN(trade_date) AS first_day, MAX(trade_date) AS last_day
FROM PRICES_RAW GROUP BY ticker ORDER BY ticker;

----------------------------------------------------------------------
-- PART B : cleaning
----------------------------------------------------------------------
-- B1. Quality checks on the raw table
SELECT ticker,
       COUNT(*)                                   AS total_rows,
       COUNT(*) - COUNT(DISTINCT trade_date)      AS duplicate_rows,
       SUM(IFF(close IS NULL, 1, 0))              AS null_close
FROM PRICES_RAW GROUP BY ticker ORDER BY ticker;

-- B2. Remove duplicates (keep one row per ticker and date)
CREATE OR REPLACE TABLE PRICES_DEDUP AS
SELECT * FROM PRICES_RAW
QUALIFY ROW_NUMBER() OVER (PARTITION BY ticker, trade_date ORDER BY trade_date) = 1;

-- B3. Common trading calendar = NSE trading days (NIFTY 50 dates)
CREATE OR REPLACE TABLE NSE_CALENDAR AS
SELECT DISTINCT trade_date FROM PRICES_DEDUP WHERE ticker = 'NSEI';

-- B4. Align the 5 stocks and NIFTY to the calendar and forward fill missing prices
CREATE OR REPLACE TABLE PRICES_CLEAN AS
WITH grid AS (
    SELECT t.ticker, c.trade_date
    FROM (SELECT DISTINCT ticker FROM PRICES_DEDUP WHERE ticker <> 'SOL_USD') t
    CROSS JOIN NSE_CALENDAR c
)
SELECT g.ticker, g.trade_date,
       p.close AS close_raw,
       IFF(p.close IS NULL, 1, 0) AS was_filled,
       LAST_VALUE(p.close) IGNORE NULLS OVER (
           PARTITION BY g.ticker ORDER BY g.trade_date
           ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS close,
       p.open, p.high, p.low, p.volume
FROM grid g
LEFT JOIN PRICES_DEDUP p
       ON p.ticker = g.ticker AND p.trade_date = g.trade_date;

-- Crypto trades every day, so it keeps its own 7 day calendar
INSERT INTO PRICES_CLEAN
SELECT ticker, trade_date, close, 0, close, open, high, low, volume
FROM PRICES_DEDUP WHERE ticker = 'SOL_USD' AND close IS NOT NULL;

-- B5. Cleaning report: rows before and after, gaps filled
SELECT r.ticker, r.rows_before, d.rows_after_dedup, c.rows_after_align, c.gaps_filled
FROM (SELECT ticker, COUNT(*) rows_before FROM PRICES_RAW GROUP BY ticker) r
JOIN (SELECT ticker, COUNT(*) rows_after_dedup FROM PRICES_DEDUP GROUP BY ticker) d USING (ticker)
JOIN (SELECT ticker, COUNT(*) rows_after_align, SUM(was_filled) gaps_filled
      FROM PRICES_CLEAN GROUP BY ticker) c USING (ticker)
ORDER BY r.ticker;

-- B6. Daily log returns with LAG
CREATE OR REPLACE VIEW RETURNS_V AS
SELECT ticker, trade_date, close, LN(close / prev_close) AS ret
FROM (SELECT ticker, trade_date, close,
             LAG(close) OVER (PARTITION BY ticker ORDER BY trade_date) AS prev_close
      FROM PRICES_CLEAN)
WHERE prev_close IS NOT NULL;

SELECT * FROM RETURNS_V ORDER BY ticker, trade_date LIMIT 20;

----------------------------------------------------------------------
-- PART C : descriptive statistics
----------------------------------------------------------------------
SELECT ticker,
       COUNT(*)            AS n,
       AVG(ret)            AS mean_ret,
       MEDIAN(ret)         AS median_ret,
       STDDEV_SAMP(ret)    AS sd_daily,
       STDDEV_SAMP(ret) * SQRT(252) AS sd_annual,
       SKEW(ret)           AS skewness,
       KURTOSIS(ret)       AS excess_kurtosis
FROM RETURNS_V
GROUP BY ticker ORDER BY excess_kurtosis DESC;

----------------------------------------------------------------------
-- PART D : correlation matrix (pairwise CORR)
----------------------------------------------------------------------
CREATE OR REPLACE VIEW STOCK_RET AS
SELECT * FROM RETURNS_V WHERE ticker IN ('TECHM','SIEMENS','TCS','MARUTI','JSWSTEEL');

SELECT a.ticker AS stock_a, b.ticker AS stock_b, CORR(a.ret, b.ret) AS correlation
FROM STOCK_RET a JOIN STOCK_RET b ON a.trade_date = b.trade_date
GROUP BY a.ticker, b.ticker ORDER BY stock_a, stock_b;

-- Base 100 normalised prices (for the chart)
SELECT ticker, trade_date,
       100 * close / FIRST_VALUE(close) OVER (PARTITION BY ticker ORDER BY trade_date) AS idx_100
FROM PRICES_CLEAN
WHERE ticker IN ('TECHM','SIEMENS','TCS','MARUTI','JSWSTEEL')
ORDER BY ticker, trade_date;

----------------------------------------------------------------------
-- PART E : risk analytics  (99% confidence, 5 day horizon, Rs 10,00,000)
-- Position stock = highest weight stock in the maximum Sharpe portfolio (Part F).

----------------------------------------------------------------------
SET var_stock = 'MARUTI';   -- highest weight in the maximum Sharpe portfolio (39.8%)
SET pos_amt   = 1000000;

-- E1. Historical simulation VaR (1 day and 5 day)
SELECT stock, ret_1pct,
       -$pos_amt * (EXP(ret_1pct) - 1)           AS hist_var_1d,
       -$pos_amt * (EXP(ret_1pct) - 1) * SQRT(5) AS hist_var_5d
FROM (SELECT $var_stock AS stock,
             PERCENTILE_CONT(0.01) WITHIN GROUP (ORDER BY ret) AS ret_1pct
      FROM RETURNS_V WHERE ticker = $var_stock);

-- E2. Parametric (normal) VaR, z(99%) = 2.326
SELECT stock, mu, sigma,
       $pos_amt * (2.326 * sigma - mu)           AS param_var_1d,
       $pos_amt * (2.326 * sigma - mu) * SQRT(5) AS param_var_5d
FROM (SELECT $var_stock AS stock, AVG(ret) AS mu, STDDEV_SAMP(ret) AS sigma
      FROM RETURNS_V WHERE ticker = $var_stock);

-- E3. Credit expected loss: EL = PD x LGD x EAD, then PD tripled
SELECT 0.03 AS pd, 0.35 AS lgd, 500000 AS ead,
       0.03 * 0.35 * 500000       AS expected_loss,
       (3 * 0.03) * 0.35 * 500000 AS stressed_el;

----------------------------------------------------------------------
-- PART F : portfolio inputs, beta, rolling volatility
----------------------------------------------------------------------
-- F1. Annualised return and volatility
SELECT ticker, AVG(ret) * 252 AS ann_return, STDDEV_SAMP(ret) * SQRT(252) AS ann_vol
FROM STOCK_RET GROUP BY ticker ORDER BY ann_return DESC;

-- F2. Annualised covariance matrix
SELECT a.ticker AS stock_a, b.ticker AS stock_b, COVAR_SAMP(a.ret, b.ret) * 252 AS ann_cov
FROM STOCK_RET a JOIN STOCK_RET b ON a.trade_date = b.trade_date
GROUP BY a.ticker, b.ticker ORDER BY stock_a, stock_b;

-- F3. Beta against NIFTY 50
SELECT s.ticker,
       REGR_SLOPE(s.ret, m.ret)              AS beta,
       COVAR_SAMP(s.ret, m.ret) / VAR_SAMP(m.ret) AS beta_check
FROM STOCK_RET s JOIN RETURNS_V m
  ON m.ticker = 'NSEI' AND m.trade_date = s.trade_date
GROUP BY s.ticker ORDER BY beta DESC;

-- F4. 30 day rolling volatility (annualised) for JSWSTEEL
SELECT trade_date, ret,
       STDDEV_SAMP(ret) OVER (ORDER BY trade_date ROWS BETWEEN 29 PRECEDING AND CURRENT ROW) * SQRT(252) AS roll_vol_30d
FROM RETURNS_V WHERE ticker = 'JSWSTEEL'
ORDER BY trade_date;

----------------------------------------------------------------------
-- PART G : anomaly detection and crypto comparison
----------------------------------------------------------------------
-- G1. Abnormal days: |z| > 3
CREATE OR REPLACE VIEW ANOMALIES_V AS
SELECT * FROM (
    SELECT ticker, trade_date, ret,
           (ret - AVG(ret) OVER (PARTITION BY ticker)) / STDDEV_SAMP(ret) OVER (PARTITION BY ticker) AS z
    FROM STOCK_RET)
WHERE ABS(z) > 3;

SELECT ticker, COUNT(*) AS abnormal_days FROM ANOMALIES_V GROUP BY ticker ORDER BY abnormal_days DESC;
SELECT * FROM ANOMALIES_V ORDER BY ABS(z) DESC;

-- G2. Crypto against the stocks (crypto annualised with 365 days)
SELECT ticker,
       STDDEV_SAMP(ret) AS sd_daily,
       STDDEV_SAMP(ret) * SQRT(IFF(ticker = 'SOL_USD', 365, 252)) AS ann_vol,
       KURTOSIS(ret) AS excess_kurtosis,
       MIN(ret) AS worst_day, MAX(ret) AS best_day
FROM RETURNS_V WHERE ticker <> 'NSEI'
GROUP BY ticker ORDER BY ann_vol DESC;
