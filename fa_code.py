!pip install yfinance "snowflake-connector-python[pandas]" -q

import yfinance as yf, pandas as pd

tickers = {"TECHM.NS":"TECHM","SIEMENS.NS":"SIEMENS","TCS.NS":"TCS",
           "MARUTI.NS":"MARUTI","JSWSTEEL.NS":"JSWSTEEL",
           "^NSEI":"NSEI","SOL-USD":"SOL_USD"}

frames = []
for tk, name in tickers.items():
    df = yf.download(tk, start="2022-11-01", end="2025-10-31", auto_adjust=True, progress=False)
    if isinstance(df.columns, pd.MultiIndex):
        df.columns = df.columns.get_level_values(0)
    df = df.reset_index()[["Date","Open","High","Low","Close","Volume"]]
    df.columns = ["trade_date","open","high","low","close","volume"]
    df.insert(0, "ticker", name)
    frames.append(df)
    print(name, len(df), "rows")

allp = pd.concat(frames, ignore_index=True)
allp["trade_date"] = pd.to_datetime(allp["trade_date"]).dt.date
allp.to_csv("all_prices.csv", index=False)
print("Total rows:", len(allp))

# Download the CSV to your computer (upload it back to Claude)
from google.colab import files
files.download("all_prices.csv")

import snowflake.connector, getpass
from snowflake.connector.pandas_tools import write_pandas

account  = input("Snowflake account identifier: ")
user     = input("Snowflake username: ")
password = getpass.getpass("Snowflake password: ")

conn = snowflake.connector.connect(account=account, user=user, password=password)
cur = conn.cursor()
for q in ["CREATE WAREHOUSE IF NOT EXISTS FA_WH WAREHOUSE_SIZE='XSMALL' AUTO_SUSPEND=60 AUTO_RESUME=TRUE",
          "CREATE DATABASE IF NOT EXISTS FA_DB",
          "CREATE SCHEMA IF NOT EXISTS FA_DB.MARKET",
          "USE WAREHOUSE FA_WH", "USE DATABASE FA_DB", "USE SCHEMA MARKET"]:
    cur.execute(q)

df = pd.read_csv("all_prices.csv", parse_dates=["trade_date"])
df["trade_date"] = df["trade_date"].dt.date
df.columns = [c.upper() for c in df.columns]
ok, nchunks, nrows, _ = write_pandas(conn, df, "PRICES_RAW", auto_create_table=True, overwrite=True)
print("Loaded:", ok, nrows, "rows into FA_DB.MARKET.PRICES_RAW")
cur.execute("SELECT ticker, COUNT(*) FROM PRICES_RAW GROUP BY ticker ORDER BY ticker")
for r in cur.fetchall(): print(r)
conn.close()

