-- Migration: 20261221121500_backfill_hrd_report_tr_attendance_and_treatments.sql
-- Purpose: Idempotent historical backfill of hrd_report_tr.rekap_kehadiran,
--          total_treatment, and total_by_request for legacy evaluations created
--          before those columns were populated by TrCreateEvaluationPage.tsx.
-- Safety:  Does NOT overwrite already-populated values and does NOT mutate
--          update_at / update_by audit metadata.

DO $$
DECLARE
  r RECORD;
  v_pcode TEXT;
  v_primary_kode TEXT;
  v_lookup_kode TEXT;
  v_pd JSONB;
  v_found_payroll BOOLEAN;

  v_halpa NUMERIC;
  v_hcuti NUMERIC;
  v_hlate1 NUMERIC;
  v_hlate2 NUMERIC;
  v_hsakit NUMERIC;
  v_hunder NUMERIC;
  v_hitidakabsen NUMERIC;
  v_hitidakmasuk NUMERIC;
  v_parts TEXT[];
  v_summary TEXT;

  v_year INT;
  v_start_month INT;
  v_start_day INT;
  v_end_day INT;
  v_end_year INT;
  v_end_month INT;
  v_last_start_day INT;
  v_last_end_day INT;
  v_start_date DATE;
  v_end_date DATE;
  v_total_treat INT;
  v_total_req INT;

  v_updated_kehadiran INT := 0;
  v_updated_treatment INT := 0;
BEGIN
  FOR r IN
    SELECT
      uid,
      kodekaryawan,
      payrollperiode,
      rekap_kehadiran,
      COALESCE(total_treatment, 0) AS total_treatment,
      COALESCE(total_by_request, 0) AS total_by_request
    FROM public.hrd_report_tr
    WHERE payrollperiode IS NOT NULL
      AND payrollperiode ~ '[0-9]{10}$'
      AND (
        rekap_kehadiran IS NULL
        OR (COALESCE(total_treatment, 0) = 0 AND COALESCE(total_by_request, 0) = 0)
      )
  LOOP
    v_pcode := substring(r.payrollperiode FROM '([0-9]{10})$');

    -- Part A: Backfill rekap_kehadiran when NULL
    IF r.rekap_kehadiran IS NULL THEN
      SELECT NULLIF(TRIM(k.primary_kodekaryawan), '')
      INTO v_primary_kode
      FROM public.ot_hrd_karyawan_info k
      WHERE k.kodekaryawan = r.kodekaryawan
      LIMIT 1;

      v_lookup_kode := COALESCE(v_primary_kode, r.kodekaryawan);
      v_pd := NULL;
      v_found_payroll := FALSE;

      SELECT p.payroll_data, TRUE
      INTO v_pd, v_found_payroll
      FROM public.ot_hrd_karyawan_payroll_details p
      WHERE p.payrollperiode LIKE '%' || v_pcode
        AND p.kodekaryawan IN (r.kodekaryawan, v_lookup_kode)
      ORDER BY
        CASE WHEN p.kodekaryawan = v_lookup_kode THEN 0 ELSE 1 END,
        p.local_autonum DESC NULLS LAST,
        p.updated_at DESC NULLS LAST
      LIMIT 1;

      IF COALESCE(v_found_payroll, FALSE) THEN
        v_halpa := CASE WHEN COALESCE(v_pd->>'halpa', '') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (v_pd->>'halpa')::NUMERIC ELSE 0 END;
        v_hcuti := CASE WHEN COALESCE(v_pd->>'hcuti', '') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (v_pd->>'hcuti')::NUMERIC ELSE 0 END;
        v_hlate1 := CASE WHEN COALESCE(v_pd->>'hlate1', '') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (v_pd->>'hlate1')::NUMERIC ELSE 0 END;
        v_hlate2 := CASE WHEN COALESCE(v_pd->>'hlate2', '') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (v_pd->>'hlate2')::NUMERIC ELSE 0 END;
        v_hsakit := CASE WHEN COALESCE(v_pd->>'hsakit', '') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (v_pd->>'hsakit')::NUMERIC ELSE 0 END;
        v_hunder := CASE WHEN COALESCE(v_pd->>'hunder', '') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (v_pd->>'hunder')::NUMERIC ELSE 0 END;
        v_hitidakabsen := CASE WHEN COALESCE(v_pd->>'hitidakabsen', '') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (v_pd->>'hitidakabsen')::NUMERIC ELSE 0 END;
        v_hitidakmasuk := CASE WHEN COALESCE(v_pd->>'hitidakmasuk', '') ~ '^-?[0-9]+(\.[0-9]+)?$' THEN (v_pd->>'hitidakmasuk')::NUMERIC ELSE 0 END;

        v_parts := ARRAY[]::TEXT[];
        IF v_halpa > 0 THEN v_parts := array_append(v_parts, 'Alpa: ' || trim(to_char(v_halpa, 'FM999999990.####'))); END IF;
        IF v_hcuti > 0 THEN v_parts := array_append(v_parts, 'Cuti: ' || trim(to_char(v_hcuti, 'FM999999990.####'))); END IF;
        IF v_hlate1 > 0 THEN v_parts := array_append(v_parts, 'Terlambat <30m: ' || trim(to_char(v_hlate1, 'FM999999990.####'))); END IF;
        IF v_hlate2 > 0 THEN v_parts := array_append(v_parts, 'Terlambat >30m: ' || trim(to_char(v_hlate2, 'FM999999990.####'))); END IF;
        IF v_hsakit > 0 THEN v_parts := array_append(v_parts, 'Sakit: ' || trim(to_char(v_hsakit, 'FM999999990.####'))); END IF;
        IF v_hunder > 0 THEN v_parts := array_append(v_parts, 'Under Time: ' || trim(to_char(v_hunder, 'FM999999990.####'))); END IF;
        IF v_hitidakabsen > 0 THEN v_parts := array_append(v_parts, 'Tidak Absen: ' || trim(to_char(v_hitidakabsen, 'FM999999990.####'))); END IF;
        IF v_hitidakmasuk > 0 THEN v_parts := array_append(v_parts, 'Ijin Tdk Masuk: ' || trim(to_char(v_hitidakmasuk, 'FM999999990.####'))); END IF;

        IF array_length(v_parts, 1) IS NULL THEN
          v_summary := 'Rekap Absensi 100%';
        ELSE
          v_summary := array_to_string(v_parts, ', ');
        END IF;

        -- Remove trailing decimal point if integer formatted with FM...####
        v_summary := regexp_replace(v_summary, '\.(,|$)', '\1', 'g');

        UPDATE public.hrd_report_tr
        SET rekap_kehadiran = v_summary
        WHERE uid = r.uid
          AND rekap_kehadiran IS NULL;

        v_updated_kehadiran := v_updated_kehadiran + 1;
      END IF;
    END IF;

    -- Part B: Backfill total_treatment & total_by_request when both are 0
    IF r.total_treatment = 0 AND r.total_by_request = 0 THEN
      v_year := substring(v_pcode FROM 1 FOR 4)::INT;
      v_start_month := substring(v_pcode FROM 5 FOR 2)::INT;
      v_start_day := substring(v_pcode FROM 7 FOR 2)::INT;
      v_end_day := substring(v_pcode FROM 9 FOR 2)::INT;

      IF v_start_month BETWEEN 1 AND 12 AND v_start_day BETWEEN 1 AND 31 AND v_end_day BETWEEN 1 AND 31 THEN
        v_end_year := v_year;
        v_end_month := v_start_month;

        IF v_start_day > v_end_day THEN
          v_end_month := v_start_month + 1;
          IF v_end_month > 12 THEN
            v_end_month := 1;
            v_end_year := v_year + 1;
          END IF;
        END IF;

        v_last_start_day := EXTRACT(DAY FROM (date_trunc('month', make_date(v_year, v_start_month, 1)) + interval '1 month - 1 day'))::INT;
        v_last_end_day := EXTRACT(DAY FROM (date_trunc('month', make_date(v_end_year, v_end_month, 1)) + interval '1 month - 1 day'))::INT;

        v_start_date := make_date(v_year, v_start_month, LEAST(v_start_day, v_last_start_day));
        v_end_date := make_date(v_end_year, v_end_month, LEAST(v_end_day, v_last_end_day));

        SELECT
          COUNT(*)::INT,
          COUNT(*) FILTER (WHERE UPPER(TRIM(COALESCE(m.byrequest, ''))) = 'Y')::INT
        INTO v_total_treat, v_total_req
        FROM public.ot_pos_trans_master m
        WHERE m.kodekaryawan = r.kodekaryawan
          AND m.tanggal BETWEEN v_start_date AND v_end_date
          AND m.status_trans IN ('PAID', 'CHECKOUT', 'FINISHED')
          AND COALESCE(m.subtotal, 0) > 0;

        IF COALESCE(v_total_treat, 0) > 0 THEN
          UPDATE public.hrd_report_tr
          SET total_treatment = v_total_treat,
              total_by_request = COALESCE(v_total_req, 0)
          WHERE uid = r.uid
            AND COALESCE(total_treatment, 0) = 0
            AND COALESCE(total_by_request, 0) = 0;

          v_updated_treatment := v_updated_treatment + 1;
        END IF;
      END IF;
    END IF;
  END LOOP;

  RAISE NOTICE 'Backfill complete: rekap_kehadiran updated=% rows, total_treatment/request updated=% rows',
    v_updated_kehadiran, v_updated_treatment;
END $$;
