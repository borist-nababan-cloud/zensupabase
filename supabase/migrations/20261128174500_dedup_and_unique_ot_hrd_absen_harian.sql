-- ============================================================================
-- Migration: Deduplicate and Enforce Unique Key on public.ot_hrd_absen_harian
-- Date: 2026-11-28
-- Description:
--   1. For duplicate groups sharing (kode_outlet, kodekaryawan, tanggal), merge
--      earliest clock-in and latest clock-out (keeping fp_out NULL when it does
--      not exceed fp_in) onto the winning row (created_at ASC, id ASC).
--   2. Delete extra duplicate rows in those groups.
--   3. Add UNIQUE constraint uq_ot_hrd_absen_outlet_karyawan_tanggal on
--      (kode_outlet, kodekaryawan, tanggal) idempotently so SyncAgent can perform
--      atomic bulk UPSERT without duplicates.
-- ============================================================================

-- 1. Merge fp_in / fp_out on duplicate groups onto the winning row
WITH ranked AS (
  SELECT
    id,
    kode_outlet,
    kodekaryawan,
    tanggal,
    ROW_NUMBER() OVER (
      PARTITION BY kode_outlet, kodekaryawan, tanggal
      ORDER BY created_at ASC NULLS LAST, id ASC
    ) AS rn,
    COUNT(*) OVER (
      PARTITION BY kode_outlet, kodekaryawan, tanggal
    ) AS grp_cnt,
    MIN(fp_in) OVER (
      PARTITION BY kode_outlet, kodekaryawan, tanggal
    ) AS min_fp_in,
    MAX(fp_in) OVER (
      PARTITION BY kode_outlet, kodekaryawan, tanggal
    ) AS max_fp_in,
    MAX(fp_out) OVER (
      PARTITION BY kode_outlet, kodekaryawan, tanggal
    ) AS max_fp_out
  FROM public.ot_hrd_absen_harian
  WHERE kode_outlet IS NOT NULL
    AND kodekaryawan IS NOT NULL
    AND tanggal IS NOT NULL
),
merged AS (
  SELECT
    id,
    min_fp_in AS merged_fp_in,
    CASE
      WHEN max_fp_out IS NOT NULL AND min_fp_in IS NOT NULL AND max_fp_out > min_fp_in
        THEN GREATEST(max_fp_out, COALESCE(max_fp_in, max_fp_out))
      WHEN max_fp_in IS NOT NULL AND min_fp_in IS NOT NULL AND max_fp_in > min_fp_in
        THEN max_fp_in
      ELSE NULL
    END AS merged_fp_out
  FROM ranked
  WHERE grp_cnt > 1 AND rn = 1
)
UPDATE public.ot_hrd_absen_harian t
SET
  fp_in = m.merged_fp_in,
  fp_out = m.merged_fp_out,
  updated_at = NOW()
FROM merged m
WHERE t.id = m.id;

-- 2. Delete extra duplicate rows
WITH dup_rows AS (
  SELECT
    id,
    ROW_NUMBER() OVER (
      PARTITION BY kode_outlet, kodekaryawan, tanggal
      ORDER BY created_at ASC NULLS LAST, id ASC
    ) AS rn
  FROM public.ot_hrd_absen_harian
  WHERE kode_outlet IS NOT NULL
    AND kodekaryawan IS NOT NULL
    AND tanggal IS NOT NULL
)
DELETE FROM public.ot_hrd_absen_harian t
USING dup_rows d
WHERE t.id = d.id
  AND d.rn > 1;

-- 3. Add UNIQUE constraint idempotently
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'uq_ot_hrd_absen_outlet_karyawan_tanggal'
      AND conrelid = 'public.ot_hrd_absen_harian'::regclass
  ) THEN
    ALTER TABLE public.ot_hrd_absen_harian
      ADD CONSTRAINT uq_ot_hrd_absen_outlet_karyawan_tanggal
      UNIQUE (kode_outlet, kodekaryawan, tanggal);
  END IF;
END
$$;
