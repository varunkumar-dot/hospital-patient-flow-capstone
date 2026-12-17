-- =====================================================================
-- Hospital Patient Flow & Bed Occupancy  |  SQL layer (MySQL 8)
-- Run top to bottom. Source: fact_patient_intervals_clean.csv
-- =====================================================================
CREATE DATABASE IF NOT EXISTS capstone_patient_flow;
USE capstone_patient_flow;

-- 1. Raw/clean fact table ------------------------------------------------
DROP TABLE IF EXISTS fact_patient_intervals;
CREATE TABLE fact_patient_intervals (
    RoomAlias       INT         NOT NULL,
    StudyDay        INT         NOT NULL,
    IntervalNumber  INT         NOT NULL,
    StartTime       TIME        NOT NULL,
    EndTime         TIME        NOT NULL,
    PatientID       VARCHAR(20) NOT NULL,   -- pseudonymous ID, no direct identifiers
    RoomStatus      VARCHAR(10) NOT NULL,   -- 'Occupied' or 'Empty'
    DurationMinutes DECIMAL(10,2) NOT NULL,
    OverlapFlag     TINYINT     NOT NULL,   -- 1 = room-day total exceeds 1440 min
    PRIMARY KEY (RoomAlias, StudyDay, IntervalNumber)
);

-- 2. Load -------------------------------------------------------------
-- Option A (needs: SET GLOBAL local_infile = 1; and local_infile=1 in the client):
-- LOAD DATA LOCAL INFILE 'C:/path/to/fact_patient_intervals_clean.csv'
-- INTO TABLE fact_patient_intervals
-- FIELDS TERMINATED BY ',' LINES TERMINATED BY '\n' IGNORE 1 ROWS;
-- Option B (easier): MySQL Workbench -> right-click table -> Table Data Import Wizard.

-- 3. Dimension / KPI views ---------------------------------------------
-- One row per patient (encounter grain)
CREATE OR REPLACE VIEW v_patient AS
SELECT PatientID,
       MIN(StudyDay)                    AS AdmitDay,
       MAX(StudyDay)                    AS DischargeDay,
       MAX(StudyDay) - MIN(StudyDay) + 1 AS LOS_Days,
       COUNT(DISTINCT RoomAlias)        AS RoomCount,
       SUM(DurationMinutes)             AS OccupiedMinutes,
       CASE WHEN MIN(StudyDay) = 1  THEN 0 ELSE 1 END AS AdmissionCounted,   -- day 1 = carry-over
       CASE WHEN MAX(StudyDay) = 56 THEN 0 ELSE 1 END AS DischargeCounted    -- day 56 = still admitted
FROM fact_patient_intervals
WHERE RoomStatus = 'Occupied'
GROUP BY PatientID;

-- One row per study day
CREATE OR REPLACE VIEW v_daily AS
SELECT d.StudyDay,
       d.OccupiedMinutes,
       ROUND(d.OccupiedMinutes / (20 * 1440) * 100, 2) AS OccupancyPct,   -- 20 rooms assumed usable
       COALESCE(a.n, 0) AS Admissions,
       COALESCE(x.n, 0) AS Discharges
FROM (SELECT StudyDay, SUM(DurationMinutes) AS OccupiedMinutes
      FROM fact_patient_intervals WHERE RoomStatus = 'Occupied'
      GROUP BY StudyDay) d
LEFT JOIN (SELECT AdmitDay AS StudyDay, COUNT(*) n FROM v_patient
           WHERE AdmissionCounted = 1 GROUP BY AdmitDay) a ON a.StudyDay = d.StudyDay
LEFT JOIN (SELECT DischargeDay AS StudyDay, COUNT(*) n FROM v_patient
           WHERE DischargeCounted = 1 GROUP BY DischargeDay) x ON x.StudyDay = d.StudyDay;

-- One row per room
CREATE OR REPLACE VIEW v_room_summary AS
SELECT RoomAlias,
       COUNT(DISTINCT PatientID)                        AS Patients,
       ROUND(SUM(CASE WHEN RoomStatus='Occupied' THEN DurationMinutes END)
             / (56 * 1440) * 100, 2)                    AS OccupancyPct,
       COUNT(*) - COUNT(DISTINCT StudyDay)              AS ExtraIntervals,  -- patient changes within a day
       SUM(OverlapFlag)                                 AS OverlapRows
FROM fact_patient_intervals
GROUP BY RoomAlias;

-- Discharge timing (hour of last interval end, excluding end-of-day and day 56)
CREATE OR REPLACE VIEW v_discharge_hour AS
SELECT HOUR(f.EndTime) AS DischargeHour, COUNT(*) AS Discharges
FROM fact_patient_intervals f
JOIN v_patient p ON p.PatientID = f.PatientID AND p.DischargeDay = f.StudyDay
WHERE f.RoomStatus = 'Occupied' AND p.DischargeDay < 56
  AND f.IntervalNumber = (SELECT MAX(IntervalNumber) FROM fact_patient_intervals g
                          WHERE g.PatientID = f.PatientID AND g.StudyDay = f.StudyDay
                            AND g.RoomStatus = 'Occupied')
GROUP BY HOUR(f.EndTime);

-- 4. Validation queries (compare with Power BI / Excel) -------------------
SELECT COUNT(*)                                  AS total_rows        FROM fact_patient_intervals;  -- expect 1476
SELECT COUNT(DISTINCT PatientID)                 AS patients          FROM v_patient;               -- expect 363
SELECT ROUND(SUM(DurationMinutes),2)             AS occupied_minutes
  FROM fact_patient_intervals WHERE RoomStatus='Occupied';                                           -- expect ~1,613,863.65
SELECT SUM(AdmissionCounted) AS admissions, SUM(DischargeCounted) AS discharges FROM v_patient;     -- expect 326 / 332
SELECT ROUND(AVG(LOS_Days),2) AS avg_los FROM v_patient;                                             -- expect 4.02
SELECT COUNT(*) AS invalid_time_order FROM fact_patient_intervals WHERE EndTime < StartTime AND EndTime <> '00:00:00'; -- expect 0
SELECT RoomStatus, COUNT(*) FROM fact_patient_intervals GROUP BY RoomStatus;                         -- 1471 / 5
SELECT SUM(OverlapFlag) AS flagged_overlap_rows FROM fact_patient_intervals;                         -- expect 15
