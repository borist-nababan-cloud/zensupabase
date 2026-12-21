-- ============================================================================
-- Migration: 20261219160000_dedup_and_prevent_payroll_duplicates.sql
-- Purpose  :
--   1. Normalize missing payrollperiode values from payroll_data JSONB.
--   2. One-time idempotent cleanup of duplicate (kodekaryawan, payrollperiode)
--      rows in public.ot_hrd_karyawan_payroll_details, keeping the best single
--      record (highest local_autonum, matching ot_hrd_karyawan_info.kode_outlet,
--      latest updated_at/created_at/id).
--   3. Enforce permanent uniqueness via partial UNIQUE INDEX
--      uq_payroll_details_karyawan_periode.
--   4. Install BEFORE INSERT OR UPDATE trigger
--      trg_dedup_payroll_details_before_write so existing desktop writers
--      (SyncAgent FMain/FManualSync and ZenSystem FReportPayroll.pas using
--      ?on_conflict=kode_outlet,local_autonum) never hit 23505 or create
--      duplicate revisions again (and stale backfills are silently skipped).
-- ============================================================================

-- 1. Normalize any empty/null payrollperiode from nested payroll_data JSONB
UPDATE public.ot_hrd_karyawan_payroll_details
SET payrollperiode = NULLIF(TRIM(payroll_data->>'payrollperiode'), '')
WHERE (payrollperiode IS NULL OR TRIM(payrollperiode) = '')
  AND NULLIF(TRIM(payroll_data->>'payrollperiode'), '') IS NOT NULL;

-- 2. One-time historical cleanup of duplicates per (kodekaryawan, payrollperiode)
WITH ranked AS (
    SELECT
        d.id,
        ROW_NUMBER() OVER (
            PARTITION BY d.kodekaryawan, d.payrollperiode
            ORDER BY
                d.local_autonum DESC NULLS LAST,
                CASE WHEN k.kode_outlet IS NOT NULL AND d.kode_outlet = k.kode_outlet THEN 0 ELSE 1 END ASC,
                d.updated_at DESC NULLS LAST,
                d.created_at DESC NULLS LAST,
                d.id DESC
        ) AS rn
    FROM public.ot_hrd_karyawan_payroll_details d
    LEFT JOIN public.ot_hrd_karyawan_info k
        ON k.kodekaryawan = d.kodekaryawan
    WHERE d.kodekaryawan IS NOT NULL
      AND d.payrollperiode IS NOT NULL
)
DELETE FROM public.ot_hrd_karyawan_payroll_details target
USING ranked r
WHERE target.id = r.id
  AND r.rn > 1;

-- 3. Permanent partial UNIQUE INDEX on (kodekaryawan, payrollperiode)
CREATE UNIQUE INDEX IF NOT EXISTS uq_payroll_details_karyawan_periode
    ON public.ot_hrd_karyawan_payroll_details (kodekaryawan, payrollperiode)
    WHERE kodekaryawan IS NOT NULL AND payrollperiode IS NOT NULL;

-- 4. Anti-duplicate & anti-stale-backfill trigger function
CREATE OR REPLACE FUNCTION public.fn_dedup_payroll_details_before_write()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
    v_existing_max_autonum BIGINT;
    v_new_autonum          BIGINT;
BEGIN
    -- Normalize key columns
    NEW.kodekaryawan   := NULLIF(TRIM(COALESCE(NEW.kodekaryawan, '')), '');
    NEW.payrollperiode := COALESCE(
        NULLIF(TRIM(COALESCE(NEW.payrollperiode, '')), ''),
        NULLIF(TRIM(COALESCE(NEW.payroll_data->>'payrollperiode', '')), '')
    );
    NEW.updated_at := now();

    IF NEW.kodekaryawan IS NULL OR NEW.payrollperiode IS NULL THEN
        RETURN NEW;
    END IF;

    v_new_autonum := COALESCE(NEW.local_autonum, 0);

    IF TG_OP = 'INSERT' THEN
        -- Inspect any OTHER row with the same (kodekaryawan, payrollperiode),
        -- excluding an exact (kode_outlet, local_autonum) match which PostgREST
        -- ON CONFLICT DO UPDATE will update in place.
        SELECT MAX(COALESCE(d.local_autonum, 0))
        INTO v_existing_max_autonum
        FROM public.ot_hrd_karyawan_payroll_details d
        WHERE d.kodekaryawan = NEW.kodekaryawan
          AND d.payrollperiode = NEW.payrollperiode
          AND NOT (
              d.kode_outlet IS NOT DISTINCT FROM NEW.kode_outlet
              AND d.local_autonum IS NOT DISTINCT FROM NEW.local_autonum
          );

        IF FOUND AND v_existing_max_autonum IS NOT NULL THEN
            -- Stale backfill (older autonum): silently ignore to preserve newer revision
            IF v_existing_max_autonum > v_new_autonum THEN
                RETURN NULL;
            END IF;

            -- Newer re-POST revision or cross-outlet outlet-code mismatch:
            -- remove superseded row(s) so uq_payroll_details_karyawan_periode passes cleanly.
            DELETE FROM public.ot_hrd_karyawan_payroll_details d
            WHERE d.kodekaryawan = NEW.kodekaryawan
              AND d.payrollperiode = NEW.payrollperiode
              AND NOT (
                  d.kode_outlet IS NOT DISTINCT FROM NEW.kode_outlet
                  AND d.local_autonum IS NOT DISTINCT FROM NEW.local_autonum
              );
        END IF;
    ELSIF TG_OP = 'UPDATE' THEN
        -- Remove any other conflicting row if keys changed during UPDATE
        IF (OLD.kodekaryawan IS DISTINCT FROM NEW.kodekaryawan)
           OR (OLD.payrollperiode IS DISTINCT FROM NEW.payrollperiode) THEN
            DELETE FROM public.ot_hrd_karyawan_payroll_details d
            WHERE d.kodekaryawan = NEW.kodekaryawan
              AND d.payrollperiode = NEW.payrollperiode
              AND d.id <> OLD.id;
        END IF;
    END IF;

    RETURN NEW;
END;
$function$;

DROP TRIGGER IF EXISTS trg_dedup_payroll_details_before_write ON public.ot_hrd_karyawan_payroll_details;
CREATE TRIGGER trg_dedup_payroll_details_before_write
    BEFORE INSERT OR UPDATE ON public.ot_hrd_karyawan_payroll_details
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_dedup_payroll_details_before_write();
