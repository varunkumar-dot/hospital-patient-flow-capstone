import os
import numpy as np, pandas as pd
import matplotlib; matplotlib.use("Agg")
import matplotlib.pyplot as plt
from sklearn.ensemble import RandomForestRegressor
from sklearn.linear_model import LinearRegression
from sklearn.metrics import mean_absolute_error, mean_squared_error

# 1. Load ------------------------------------------------------------------
if os.getenv("DB_URL"):
    from sqlalchemy import create_engine
    df = pd.read_sql("SELECT PatientID, StudyDay, RoomStatus FROM fact_patient_intervals",
                     create_engine(os.environ["DB_URL"]))
else:
    df = pd.read_csv("fact_patient_intervals_clean.csv")
occ = df[df.RoomStatus == "Occupied"]

# 2. Daily admissions (first day a patient appears; day 1 = carry-over, excluded)
first = occ.groupby("PatientID").StudyDay.min()
adm = first[first > 1].value_counts().reindex(range(2, 57), fill_value=0).sort_index()
d = adm.rename("admissions").rename_axis("StudyDay").reset_index()

# 3. Features known BEFORE the day being predicted -------------------------------
d["lag1"] = d.admissions.shift(1)
d["lag2"] = d.admissions.shift(2)
d["ma3"]  = d.admissions.shift(1).rolling(3).mean()
d["ma7"]  = d.admissions.shift(1).rolling(7).mean()
d["cycle_day"] = (d.StudyDay - 1) % 7 + 1        # no calendar dates in data: 7-day cycle proxy
m = d.dropna().reset_index(drop=True)

# 4. Chronological split --------------------------------------------------------
split = int(len(m) * 0.75)
feats = ["lag1", "lag2", "ma3", "cycle_day"]
Xtr, Xte, ytr, yte = m.loc[:split-1, feats], m.loc[split:, feats], m.loc[:split-1, "admissions"], m.loc[split:, "admissions"]
print(f"Train days: {len(Xtr)} | Test days: {len(Xte)}")

rf = RandomForestRegressor(n_estimators=200, random_state=42, min_samples_leaf=2).fit(Xtr, ytr)
lr = LinearRegression().fit(Xtr, ytr)

preds = {
    "Baseline: yesterday":      m.loc[split:, "lag1"],
    "Baseline: 3-day average":  m.loc[split:, "ma3"],
    "Baseline: 7-day average":  m.loc[split:, "ma7"],
    "Linear regression":        pd.Series(lr.predict(Xte), index=Xte.index),
    "Random forest":            pd.Series(rf.predict(Xte), index=Xte.index),
}

# 5. Evaluate ----------------------------------------------------------------
rows = []
for name, p in preds.items():
    rows.append({"Model": name,
                 "MAE":  round(mean_absolute_error(yte, p), 2),
                 "RMSE": round(float(np.sqrt(mean_squared_error(yte, p))), 2)})
res = pd.DataFrame(rows).sort_values("MAE").reset_index(drop=True)
print("\nMODEL COMPARISON (daily admissions, test set)\n", res.to_string(index=False))
best_base = res[res.Model.str.startswith("Baseline")].MAE.min()
rf_mae = res.loc[res.Model == "Random forest", "MAE"].iloc[0]
print(f"\nRandom forest vs best baseline MAE: {rf_mae} vs {best_base}")
print("Caution: test set is only", len(yte), "days - treat as a prototype, not a reliable forecast.")

# 6. Save outputs for Power BI / report ------------------------------------------
out = pd.DataFrame({"StudyDay": m.loc[split:, "StudyDay"], "Actual": yte,
                    "RandomForest": preds["Random forest"].round(2),
                    "Yesterday_Baseline": preds["Baseline: yesterday"],
                    "MA7_Baseline": preds["Baseline: 7-day average"].round(2)})
out.to_csv("forecast_vs_actual.csv", index=False)
res.to_csv("model_comparison.csv", index=False)
plt.figure(figsize=(9, 4))
plt.plot(out.StudyDay, out.Actual, marker="o", label="Actual")
plt.plot(out.StudyDay, out.RandomForest, marker="s", label="Random forest")
plt.plot(out.StudyDay, out.MA7_Baseline, "--", label="7-day average baseline")
plt.xlabel("Study day"); plt.ylabel("Admissions"); plt.title("Daily admissions: forecast vs actual (test period)")
plt.legend(); plt.tight_layout(); plt.savefig("forecast_vs_actual.png", dpi=150)
