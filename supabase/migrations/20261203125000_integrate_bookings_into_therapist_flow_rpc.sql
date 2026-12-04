-- ============================================================================
-- Migration: 20261203125000_integrate_bookings_into_therapist_flow_rpc.sql
-- Purpose:
--   Integrate today/future active bookings (`public.web_bookings` +
--   `public.web_booking_guests`) into `public.get_pos_therapist_flow` while
--   keeping `Flow Kemarin` (`p_tanggal < v_today_wib`) purely historical POS:
--     1. Excludes `CHECKED_IN`, `COMPLETED`, `CANCELLED`, `NO_SHOW` bookings to
--        prevent double counting with `ot_pos_trans_master`.
--     2. Uses standard 60 minutes estimated duration for both RF and BM, plus
--        dynamic outlet/global extra buffer minutes (`pos_tr_flow_settings`).
--     3. Links assigned bookings via `canonical_kodekaryawan` (Dual Competency
--        Option A support) into each therapist row (`bookings`, `total_bookings`,
--        `own_dept_bookings`, `cross_dept_bookings`).
--     4. Collects unassigned bookings (`therapist_kodekaryawan IS NULL` or
--        unlisted therapist in `ot_pos_tr_flow_detail`) into root
--        `unassigned_bookings` for display above FlowTable & pinned top row of
--        Hourly Gantt.
--     5. Exposes `can_manage_booking` = (user_role = 19) strictly.
-- ============================================================================

SET ROLE postgres;

CREATE OR REPLACE FUNCTION public.get_pos_therapist_flow(
  p_kode_outlet TEXT DEFAULT NULL,
  p_tanggal DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_user_role INTEGER;
  v_user_outlet TEXT;
  v_is_locked BOOLEAN := false;
  v_target_outlet TEXT;
  v_name_outlet TEXT;
  v_today_wib DATE := (now() AT TIME ZONE 'Asia/Jakarta')::date;
  v_target_date DATE;
  v_include_bookings BOOLEAN := false;

  v_global_rf_min INTEGER := 30;
  v_global_bm_min INTEGER := 60;
  v_global_notes TEXT := NULL;
  v_global_updated_by TEXT := NULL;
  v_global_updated_at TIMESTAMPTZ := NULL;

  v_rf_extra_min INTEGER := 30;
  v_bm_extra_min INTEGER := 60;
  v_settings_scope TEXT := 'ALL';
  v_is_outlet_override BOOLEAN := false;
  v_settings_notes TEXT := NULL;
  v_settings_updated_by TEXT := NULL;
  v_settings_updated_at TIMESTAMPTZ := NULL;

  v_status_slot SMALLINT := 0;
  v_source TEXT := 'DEFAULT';
  v_updated_by TEXT := NULL;
  v_updated_at TIMESTAMPTZ := NULL;
  v_master_found BOOLEAN := false;
  v_prev_slot SMALLINT := NULL;

  v_bm_rows JSONB := '[]'::jsonb;
  v_rf_rows JSONB := '[]'::jsonb;
  v_unassigned_bookings JSONB := '[]'::jsonb;
  v_bm_therapists INTEGER := 0;
  v_bm_present INTEGER := 0;
  v_bm_guests INTEGER := 0;
  v_rf_therapists INTEGER := 0;
  v_rf_present INTEGER := 0;
  v_rf_guests INTEGER := 0;
  v_total_active_started INTEGER := 0;

  v_bm_bookings INTEGER := 0;
  v_rf_bookings INTEGER := 0;
  v_unassigned_bm_bookings INTEGER := 0;
  v_unassigned_rf_bookings INTEGER := 0;
  v_total_active_bookings INTEGER := 0;
BEGIN
  -- 1. Auth & RBAC Validation (Roles 5, 6, 8, 11, 13, 14, 15, 16, 19, 20 ONLY)
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
  END IF;

  SELECT user_role, NULLIF(TRIM(kode_outlet), '')
  INTO v_user_role, v_user_outlet
  FROM public.users_profile
  WHERE uid = v_uid;

  IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 19, 20) THEN
    RAISE EXCEPTION 'Akses ditolak. Role Anda tidak berwenang membuka menu Therapist Flow.' USING ERRCODE = '42501';
  END IF;

  -- 2. Outlet Scoping (Locked vs Single-Outlet Multi-Outlet Selector)
  v_is_locked := v_user_role IN (6, 11, 14, 15, 19);

  IF v_is_locked THEN
    IF v_user_outlet IS NULL THEN
      RAISE EXCEPTION 'Kode outlet wajib terdaftar pada profil pengguna Anda.' USING ERRCODE = '22023';
    END IF;
    v_target_outlet := v_user_outlet;
  ELSE
    IF UPPER(TRIM(COALESCE(p_kode_outlet, ''))) = 'ALL' THEN
      RAISE EXCEPTION 'Pilih 1 outlet spesifik (opsi Semua Outlet tidak diizinkan).' USING ERRCODE = '22023';
    END IF;
    v_target_outlet := COALESCE(NULLIF(TRIM(p_kode_outlet), ''), '101');
  END IF;

  v_target_date := COALESCE(p_tanggal, v_today_wib);
  v_include_bookings := (v_target_date >= v_today_wib);

  SELECT mo.name_outlet
  INTO v_name_outlet
  FROM public.master_outlet mo
  WHERE mo.kode_outlet = v_target_outlet;

  -- 2B. Resolve Extra Buffer Minutes Settings (Outlet override > 'ALL' Global > 30/60)
  SELECT s.rf_extra_minutes, s.bm_extra_minutes, s.notes, s.updated_by, s.updated_at
  INTO v_global_rf_min, v_global_bm_min, v_global_notes, v_global_updated_by, v_global_updated_at
  FROM public.pos_tr_flow_settings s
  WHERE s.kode_outlet = 'ALL'
  LIMIT 1;

  v_global_rf_min := COALESCE(v_global_rf_min, 30);
  v_global_bm_min := COALESCE(v_global_bm_min, 60);

  SELECT s.rf_extra_minutes, s.bm_extra_minutes, s.notes, s.updated_by, s.updated_at
  INTO v_rf_extra_min, v_bm_extra_min, v_settings_notes, v_settings_updated_by, v_settings_updated_at
  FROM public.pos_tr_flow_settings s
  WHERE s.kode_outlet = v_target_outlet
  LIMIT 1;

  IF FOUND THEN
    v_settings_scope := v_target_outlet;
    v_is_outlet_override := true;
  ELSE
    v_rf_extra_min := v_global_rf_min;
    v_bm_extra_min := v_global_bm_min;
    v_settings_scope := 'ALL';
    v_is_outlet_override := false;
    v_settings_notes := v_global_notes;
    v_settings_updated_by := v_global_updated_by;
    v_settings_updated_at := v_global_updated_at;
  END IF;

  -- 3. Resolve status_slot from ot_pos_tr_flow_master (0=ATAS/ASC, 1=BAWAH/DESC)
  SELECT m.status_slot, m.source, m.updated_by, m.updated_at
  INTO v_status_slot, v_source, v_updated_by, v_updated_at
  FROM public.ot_pos_tr_flow_master m
  WHERE m.kode_outlet = v_target_outlet
    AND m.tanggal = v_target_date
  LIMIT 1;

  IF FOUND THEN
    v_master_found := true;
  ELSE
    v_master_found := false;
    IF v_target_date = v_today_wib THEN
      SELECT m.status_slot
      INTO v_prev_slot
      FROM public.ot_pos_tr_flow_master m
      WHERE m.kode_outlet = v_target_outlet
        AND m.tanggal = (v_target_date - INTERVAL '1 day')::date
      LIMIT 1;

      IF FOUND THEN
        v_status_slot := CASE WHEN v_prev_slot = 0 THEN 1 ELSE 0 END;
        v_source := 'ESTIMATED_FLIP';
      ELSE
        v_status_slot := 0;
        v_source := 'DEFAULT';
      END IF;
    ELSE
      v_status_slot := 0;
      v_source := 'DEFAULT';
    END IF;
  END IF;

  -- 4. Compute Therapist Flow rows + Today's Active Booking Schedule (assigned & unassigned)
  WITH karyawan_identity AS (
    SELECT
      NULLIF(TRIM(k.kodekaryawan), '') AS kodekaryawan,
      NULLIF(TRIM(k.idkaryawan), '') AS idkaryawan,
      UPPER(TRIM(COALESCE(k.departemen, ''))) AS departemen,
      NULLIF(TRIM(k.primary_kodekaryawan), '') AS primary_kodekaryawan,
      COALESCE(
        NULLIF(TRIM(k.primary_kodekaryawan), ''),
        NULLIF(TRIM(k.kodekaryawan), '')
      ) AS canonical_kodekaryawan
    FROM public.ot_hrd_karyawan_info k
    WHERE k.kode_outlet = v_target_outlet
      AND NULLIF(TRIM(k.kodekaryawan), '') IS NOT NULL
  ),
  canonical_meta AS (
    SELECT
      ki.canonical_kodekaryawan,
      (COUNT(DISTINCT ki.kodekaryawan) > 1) AS is_dual_competency
    FROM karyawan_identity ki
    GROUP BY ki.canonical_kodekaryawan
  ),
  absen_day AS (
    SELECT
      COALESCE(
        ki_code.canonical_kodekaryawan,
        ki_id.canonical_kodekaryawan,
        NULLIF(TRIM(a.kodekaryawan), '')
      ) AS canonical_kodekaryawan,
      NULLIF(TRIM(a.kodekaryawan), '') AS kodekaryawan,
      NULLIF(TRIM(a.id_karyawan), '') AS id_karyawan,
      a.fp_in,
      a.fp_out
    FROM public.ot_hrd_absen_harian a
    LEFT JOIN karyawan_identity ki_code
      ON ki_code.kodekaryawan = NULLIF(TRIM(a.kodekaryawan), '')
    LEFT JOIN LATERAL (
      SELECT ki.canonical_kodekaryawan
      FROM karyawan_identity ki
      WHERE NULLIF(TRIM(a.kodekaryawan), '') IS NULL
        AND NULLIF(TRIM(a.id_karyawan), '') IS NOT NULL
        AND ki.idkaryawan = NULLIF(TRIM(a.id_karyawan), '')
      ORDER BY CASE WHEN ki.primary_kodekaryawan IS NULL THEN 0 ELSE 1 END, ki.kodekaryawan ASC
      LIMIT 1
    ) ki_id ON true
    WHERE a.kode_outlet = v_target_outlet
      AND a.tanggal = v_target_date
  ),
  jadwal_day AS (
    SELECT DISTINCT ON (canonical_kodekaryawan)
      canonical_kodekaryawan,
      is_off,
      shift_name,
      resolved_jmasuk AS jadwal_jmasuk,
      resolved_jkeluar AS jadwal_jkeluar
    FROM (
      SELECT
        COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(j.kodekaryawan), '')) AS canonical_kodekaryawan,
        (
          COALESCE(j.is_off, false)
          OR UPPER(TRIM(COALESCE(j.nama_shift, ''))) = 'OFF'
          OR (j.jmasuk = '00:00:00'::time AND j.jkeluar = '00:00:00'::time)
        ) AS is_off,
        COALESCE(
          NULLIF(TRIM(s_name.namashift), ''),
          NULLIF(TRIM(j.nama_shift), ''),
          NULLIF(TRIM(s_id.namashift), '')
        ) AS shift_name,
        CASE
          WHEN (
            COALESCE(j.is_off, false)
            OR UPPER(TRIM(COALESCE(j.nama_shift, ''))) = 'OFF'
            OR (j.jmasuk = '00:00:00'::time AND j.jkeluar = '00:00:00'::time)
          ) THEN NULL::time
          ELSE COALESCE(
            NULLIF(j.jmasuk, '00:00:00'::time),
            NULLIF(s_name.jmasuk, '00:00:00'::time),
            NULLIF(s_id.jmasuk, '00:00:00'::time),
            j.jmasuk,
            s_name.jmasuk,
            s_id.jmasuk
          )
        END AS resolved_jmasuk,
        CASE
          WHEN (
            COALESCE(j.is_off, false)
            OR UPPER(TRIM(COALESCE(j.nama_shift, ''))) = 'OFF'
            OR (j.jmasuk = '00:00:00'::time AND j.jkeluar = '00:00:00'::time)
          ) THEN NULL::time
          ELSE COALESCE(
            NULLIF(j.jkeluar, '00:00:00'::time),
            s_name.jkeluar,
            s_id.jkeluar
          )
        END AS resolved_jkeluar,
        (NULLIF(TRIM(j.kodekaryawan), '') = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(j.kodekaryawan), ''))) AS is_primary_row,
        j.lasteditdate,
        j.local_autonum
      FROM public.hrd_jadwal_harian j
      LEFT JOIN karyawan_identity ki
        ON ki.kodekaryawan = NULLIF(TRIM(j.kodekaryawan), '')
      LEFT JOIN LATERAL (
        SELECT s.namashift, s.jmasuk, s.jkeluar
        FROM public.hrd_master_shift s
        WHERE s.kode_outlet = j.kode_outlet
          AND NULLIF(TRIM(COALESCE(j.nama_shift, '')), '') IS NOT NULL
          AND LOWER(TRIM(COALESCE(s.namashift, ''))) = LOWER(TRIM(COALESCE(j.nama_shift, '')))
        ORDER BY
          CASE WHEN UPPER(COALESCE(s.aktif, '')) = 'Y' THEN 0 ELSE 1 END,
          s.local_autonum ASC
        LIMIT 1
      ) s_name ON true
      LEFT JOIN public.hrd_master_shift s_id
        ON s_id.kode_outlet = j.kode_outlet
       AND s_id.local_autonum = j.kodeshift
      WHERE j.kode_outlet = v_target_outlet
        AND j.tglmasuk = v_target_date
        AND NULLIF(TRIM(j.kodekaryawan), '') IS NOT NULL
    ) j_raw
    ORDER BY
      canonical_kodekaryawan,
      is_primary_row DESC,
      is_off ASC,
      lasteditdate DESC NULLS LAST,
      local_autonum DESC
  ),
  cuti_day AS (
    SELECT DISTINCT ON (COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(c.kodekaryawan), '')))
      COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(c.kodekaryawan), '')) AS canonical_kodekaryawan,
      UPPER(TRIM(COALESCE(NULLIF(TRIM(c.tagpresensi), ''), 'C'))) AS tag_code,
      COALESCE(NULLIF(TRIM(t.namatag), ''), 'CUTI') AS tag_label,
      NULLIF(TRIM(c.keterangan), '') AS keterangan
    FROM public.hrd_presensi_cuti c
    LEFT JOIN karyawan_identity ki
      ON ki.kodekaryawan = NULLIF(TRIM(c.kodekaryawan), '')
    LEFT JOIN public.hrd_presensi_tag t
      ON t.kode_outlet = c.kode_outlet
     AND UPPER(TRIM(COALESCE(t.tagid, ''))) = UPPER(TRIM(COALESCE(NULLIF(TRIM(c.tagpresensi), ''), 'C')))
    WHERE c.kode_outlet = v_target_outlet
      AND c.is_cancelled = false
      AND NULLIF(TRIM(c.kodekaryawan), '') IS NOT NULL
      AND (
        c.tanggal = v_target_date
        OR (
          c.tanggal IS NULL
          AND c.tglstart IS NOT NULL
          AND v_target_date BETWEEN c.tglstart AND COALESCE(c.tglend, c.tglstart)
        )
      )
    ORDER BY
      COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(c.kodekaryawan), '')),
      (NULLIF(TRIM(c.kodekaryawan), '') = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(c.kodekaryawan), ''))) DESC,
      c.lasteditdate DESC NULLS LAST,
      c.local_autonum DESC
  ),
  ijin_day AS (
    SELECT DISTINCT ON (COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(i.kodekaryawan), '')))
      COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(i.kodekaryawan), '')) AS canonical_kodekaryawan,
      UPPER(TRIM(COALESCE(i.tagpresensi, ''))) AS tag_code,
      COALESCE(NULLIF(TRIM(t.namatag), ''), NULLIF(TRIM(i.tagpresensi), ''), 'IJIN') AS tag_label,
      NULLIF(TRIM(i.keterangan), '') AS keterangan
    FROM public.hrd_presensi_ijin i
    LEFT JOIN karyawan_identity ki
      ON ki.kodekaryawan = NULLIF(TRIM(i.kodekaryawan), '')
    LEFT JOIN public.hrd_presensi_tag t
      ON t.kode_outlet = i.kode_outlet
     AND UPPER(TRIM(COALESCE(t.tagid, ''))) = UPPER(TRIM(COALESCE(i.tagpresensi, '')))
    WHERE i.kode_outlet = v_target_outlet
      AND i.is_cancelled = false
      AND NULLIF(TRIM(i.kodekaryawan), '') IS NOT NULL
      AND i.tanggal = v_target_date
    ORDER BY
      COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(i.kodekaryawan), '')),
      (NULLIF(TRIM(i.kodekaryawan), '') = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(i.kodekaryawan), ''))) DESC,
      i.lasteditdate DESC NULLS LAST,
      i.local_autonum DESC
  ),
  trans_detail_day AS (
    SELECT
      NULLIF(TRIM(tdt.trans_id), '') AS trans_id,
      COALESCE(
        jsonb_agg(
          jsonb_build_object(
            'trans_type_id', UPPER(TRIM(tdt.trans_type_id)),
            'produk_jasa_nama', TRIM(COALESCE(tdt.produk_jasa_nama, ''))
          )
          ORDER BY
            CASE UPPER(TRIM(tdt.trans_type_id))
              WHEN 'BJ' THEN 0
              WHEN 'BA' THEN 1
              ELSE 2
            END ASC,
            tdt.local_autonum ASC
        ),
        '[]'::jsonb
      ) AS services
    FROM public.ot_pos_trans_detail tdt
    WHERE tdt.kode_outlet = v_target_outlet
      AND tdt.tanggal = v_target_date
      AND UPPER(TRIM(COALESCE(tdt.trans_type_id, ''))) IN ('BJ', 'BA')
      AND NULLIF(TRIM(COALESCE(tdt.produk_jasa_nama, '')), '') IS NOT NULL
      AND NULLIF(TRIM(tdt.trans_id), '') IS NOT NULL
    GROUP BY NULLIF(TRIM(tdt.trans_id), '')
  ),
  trans_day_base AS (
    SELECT
      NULLIF(TRIM(m.kodekaryawan), '') AS tx_kodekaryawan,
      COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(m.kodekaryawan), '')) AS canonical_kodekaryawan,
      CASE
        WHEN ki.departemen IN ('TB', 'TR') THEN ki.departemen
        WHEN UPPER(TRIM(COALESCE(m.typejasa, ''))) IN ('BM', 'TB') THEN 'TB'
        WHEN UPPER(TRIM(COALESCE(m.typejasa, ''))) IN ('RF', 'TR') THEN 'TR'
        ELSE NULL
      END AS tx_departemen,
      m.trans_id,
      m.start_time,
      m.end_time,
      m.nama_customer,
      m.room_id,
      m.status_trans,
      m.byrequest,
      m.typejasa,
      m.rcpt
    FROM public.ot_pos_trans_master m
    LEFT JOIN karyawan_identity ki
      ON ki.kodekaryawan = NULLIF(TRIM(m.kodekaryawan), '')
    WHERE m.kode_outlet = v_target_outlet
      AND m.tanggal = v_target_date
      AND NULLIF(TRIM(m.kodekaryawan), '') IS NOT NULL
  ),
  trans_day AS (
    SELECT
      tb.*,
      CASE
        WHEN tb.tx_departemen = 'TB' THEN 'BM'
        WHEN tb.tx_departemen = 'TR' THEN 'RF'
        ELSE NULL
      END AS tx_service_label,
      CASE
        WHEN UPPER(TRIM(COALESCE(tb.typejasa, ''))) = 'RF' THEN v_rf_extra_min
        WHEN UPPER(TRIM(COALESCE(tb.typejasa, ''))) = 'BM' THEN v_bm_extra_min
        ELSE 0
      END AS extra_minutes,
      CASE
        WHEN tb.end_time IS NOT NULL THEN
          (tb.end_time + make_interval(mins =>
            CASE
              WHEN UPPER(TRIM(COALESCE(tb.typejasa, ''))) = 'RF' THEN v_rf_extra_min
              WHEN UPPER(TRIM(COALESCE(tb.typejasa, ''))) = 'BM' THEN v_bm_extra_min
              ELSE 0
            END
          ))
        ELSE NULL::time
      END AS adjusted_end_time,
      COALESCE(tdd.services, '[]'::jsonb) AS services
    FROM trans_day_base tb
    LEFT JOIN trans_detail_day tdd
      ON tdd.trans_id = tb.trans_id
  ),
  booking_day_base AS (
    SELECT
      g.id AS guest_id,
      b.id AS booking_id,
      b.booking_number,
      b.status AS booking_status,
      b.source,
      b.booking_time,
      (b.booking_time + interval '60 minutes')::time AS estimated_end_time,
      60::integer AS estimated_duration_minutes,
      CASE
        WHEN UPPER(TRIM(COALESCE(g.service_type, ''))) = 'RF' THEN v_rf_extra_min
        WHEN UPPER(TRIM(COALESCE(g.service_type, ''))) = 'BM' THEN v_bm_extra_min
        ELSE 0
      END AS extra_minutes,
      (b.booking_time + interval '60 minutes' + make_interval(mins =>
        CASE
          WHEN UPPER(TRIM(COALESCE(g.service_type, ''))) = 'RF' THEN v_rf_extra_min
          WHEN UPPER(TRIM(COALESCE(g.service_type, ''))) = 'BM' THEN v_bm_extra_min
          ELSE 0
        END
      ))::time AS adjusted_end_time,
      g.guest_order,
      g.guest_name,
      g.guest_gender,
      g.guest_phone_wa,
      g.guest_notes,
      b.contact_name,
      b.notes AS booking_notes,
      UPPER(TRIM(COALESCE(g.service_type, ''))) AS service_type,
      CASE
        WHEN UPPER(TRIM(COALESCE(g.service_type, ''))) = 'BM' THEN 'TB'
        WHEN UPPER(TRIM(COALESCE(g.service_type, ''))) = 'RF' THEN 'TR'
        ELSE NULL
      END AS booking_departemen,
      NULLIF(TRIM(g.therapist_kodekaryawan), '') AS therapist_kodekaryawan,
      g.therapist_idkaryawan,
      g.therapist_name,
      COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(g.therapist_kodekaryawan), '')) AS canonical_kodekaryawan
    FROM public.web_booking_guests g
    JOIN public.web_bookings b ON b.id = g.booking_id
    LEFT JOIN karyawan_identity ki
      ON ki.kodekaryawan = NULLIF(TRIM(g.therapist_kodekaryawan), '')
    WHERE v_include_bookings = true
      AND b.kode_outlet = v_target_outlet
      AND b.booking_date = v_target_date
      AND b.status IN ('PENDING_APPROVAL', 'CONFIRMED')
  ),
  flow_therapist_canons AS (
    SELECT DISTINCT
      COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), '')) AS canonical_kodekaryawan
    FROM public.ot_pos_tr_flow_detail d
    LEFT JOIN karyawan_identity ki
      ON ki.kodekaryawan = NULLIF(TRIM(d.kodekaryawan), '')
    WHERE d.kode_outlet = v_target_outlet
      AND d.departemen IN ('TB', 'TR')
      AND COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), '')) IS NOT NULL
  ),
  flow_base AS (
    SELECT
      d.kodekaryawan,
      COALESCE(d.idkaryawan, '') AS idkaryawan,
      COALESCE(d.namakaryawan, d.kodekaryawan) AS namakaryawan,
      d.departemen,
      ki.primary_kodekaryawan,
      COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), '')) AS canonical_kodekaryawan,
      COALESCE(cm.is_dual_competency, false) AS is_dual_competency,
      sib.linked_kodekaryawan,
      sib.linked_departemen,
      COALESCE(TRIM(d.ngroup), '') AS ngroup,
      COALESCE(TRIM(d.noslot), '') AS noslot,
      CASE
        WHEN TRIM(COALESCE(d.ngroup, '')) ~ '^[0-9]+$' THEN TRIM(d.ngroup)::integer
        ELSE NULL
      END AS group_num,
      CASE
        WHEN TRIM(COALESCE(d.noslot, '')) ~ '^[0-9]+$' THEN TRIM(d.noslot)::integer
        ELSE NULL
      END AS slot_num,
      att.fp_in,
      att.fp_out,
      CASE
        WHEN att.fp_in IS NOT NULL THEN to_char(att.fp_in AT TIME ZONE 'Asia/Jakarta', 'HH24:MI')
        ELSE NULL
      END AS fp_in_wib,
      CASE
        WHEN att.fp_out IS NOT NULL THEN to_char(att.fp_out AT TIME ZONE 'Asia/Jakarta', 'HH24:MI')
        ELSE NULL
      END AS fp_out_wib,
      CASE
        WHEN att.fp_in IS NULL AND att.fp_out IS NULL THEN 'ABSENT'
        WHEN att.fp_in IS NOT NULL AND att.fp_out IS NOT NULL
          AND EXTRACT(EPOCH FROM (att.fp_out - att.fp_in)) >= 7200 THEN 'CLOCKED_OUT'
        ELSE 'PRESENT'
      END AS attendance_status,
      (att.fp_in IS NOT NULL OR att.fp_out IS NOT NULL) AS has_absen,
      CASE
        WHEN COALESCE(att.fp_in, att.fp_out) IS NOT NULL
          THEN (COALESCE(att.fp_in, att.fp_out) AT TIME ZONE 'Asia/Jakarta')::time
        ELSE NULL::time
      END AS earliest_absen_time,
      (jd.canonical_kodekaryawan IS NOT NULL) AS has_jadwal,
      COALESCE(jd.is_off, false) AS jadwal_is_off,
      CASE
        WHEN jd.canonical_kodekaryawan IS NULL THEN 'NO_JADWAL'
        WHEN COALESCE(jd.is_off, false) THEN 'OFF'
        ELSE 'SCHEDULED'
      END AS jadwal_status,
      jd.shift_name AS jadwal_shift_name,
      jd.jadwal_jmasuk,
      jd.jadwal_jkeluar,
      CASE
        WHEN (att.fp_in IS NOT NULL OR att.fp_out IS NOT NULL) THEN
          CASE
            WHEN idj.canonical_kodekaryawan IS NOT NULL THEN 'IJIN'
            WHEN cd.canonical_kodekaryawan IS NOT NULL THEN 'CUTI'
            ELSE NULL
          END
        ELSE
          CASE
            WHEN cd.canonical_kodekaryawan IS NOT NULL THEN 'CUTI'
            WHEN idj.canonical_kodekaryawan IS NOT NULL THEN 'IJIN'
            ELSE NULL
          END
      END AS leave_type,
      CASE
        WHEN (att.fp_in IS NOT NULL OR att.fp_out IS NOT NULL) THEN
          COALESCE(idj.tag_code, cd.tag_code)
        ELSE
          COALESCE(cd.tag_code, idj.tag_code)
      END AS leave_tag,
      CASE
        WHEN (att.fp_in IS NOT NULL OR att.fp_out IS NOT NULL) THEN
          COALESCE(idj.tag_label, cd.tag_label)
        ELSE
          COALESCE(cd.tag_label, idj.tag_label)
      END AS leave_label,
      CASE
        WHEN (att.fp_in IS NOT NULL OR att.fp_out IS NOT NULL) THEN
          COALESCE(idj.keterangan, cd.keterangan)
        ELSE
          COALESCE(cd.keterangan, idj.keterangan)
      END AS leave_note,
      tr.guests,
      tr.total_guests,
      tr.own_dept_guests,
      GREATEST(0, tr.total_guests - tr.own_dept_guests)::integer AS cross_dept_guests,
      tr.active_started_count,
      bk.bookings,
      bk.total_bookings,
      bk.own_dept_bookings,
      GREATEST(0, bk.total_bookings - bk.own_dept_bookings)::integer AS cross_dept_bookings
    FROM public.ot_pos_tr_flow_detail d
    LEFT JOIN karyawan_identity ki
      ON ki.kodekaryawan = NULLIF(TRIM(d.kodekaryawan), '')
    LEFT JOIN canonical_meta cm
      ON cm.canonical_kodekaryawan = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), ''))
    LEFT JOIN LATERAL (
      SELECT
        ki2.kodekaryawan AS linked_kodekaryawan,
        ki2.departemen AS linked_departemen
      FROM karyawan_identity ki2
      WHERE ki2.canonical_kodekaryawan = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), ''))
        AND ki2.kodekaryawan <> NULLIF(TRIM(d.kodekaryawan), '')
      ORDER BY
        CASE WHEN ki2.primary_kodekaryawan IS NULL THEN 0 ELSE 1 END,
        ki2.kodekaryawan ASC
      LIMIT 1
    ) sib ON true
    LEFT JOIN LATERAL (
      SELECT
        MIN(ad.fp_in) AS fp_in,
        MAX(ad.fp_out) AS fp_out
      FROM absen_day ad
      WHERE ad.canonical_kodekaryawan = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), ''))
         OR (
           ad.canonical_kodekaryawan IS NULL
           AND NULLIF(TRIM(d.idkaryawan), '') IS NOT NULL
           AND ad.id_karyawan = NULLIF(TRIM(d.idkaryawan), '')
         )
    ) att ON true
    LEFT JOIN jadwal_day jd
      ON jd.canonical_kodekaryawan = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), ''))
    LEFT JOIN cuti_day cd
      ON cd.canonical_kodekaryawan = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), ''))
    LEFT JOIN ijin_day idj
      ON idj.canonical_kodekaryawan = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), ''))
    LEFT JOIN LATERAL (
      SELECT
        COALESCE(
          jsonb_agg(
            jsonb_build_object(
              'trans_id', td.trans_id,
              'start_time', CASE WHEN td.start_time IS NOT NULL THEN to_char(td.start_time, 'HH24:MI:SS') ELSE NULL END,
              'end_time', CASE WHEN td.end_time IS NOT NULL THEN to_char(td.end_time, 'HH24:MI:SS') ELSE NULL END,
              'adjusted_end_time', CASE WHEN td.adjusted_end_time IS NOT NULL THEN to_char(td.adjusted_end_time, 'HH24:MI:SS') ELSE NULL END,
              'extra_minutes', td.extra_minutes,
              'nama_customer', td.nama_customer,
              'room_id', td.room_id,
              'status_trans', td.status_trans,
              'byrequest', td.byrequest,
              'typejasa', td.typejasa,
              'rcpt', td.rcpt,
              'guest_kodekaryawan', td.tx_kodekaryawan,
              'guest_departemen', td.tx_departemen,
              'guest_service_label', td.tx_service_label,
              'is_cross_dept', (td.tx_departemen IS NOT NULL AND td.tx_departemen <> UPPER(TRIM(d.departemen))),
              'services', td.services
            )
            ORDER BY td.start_time ASC NULLS LAST, td.trans_id ASC
          ),
          '[]'::jsonb
        ) AS guests,
        COUNT(*)::integer AS total_guests,
        COUNT(*) FILTER (WHERE td.tx_kodekaryawan = NULLIF(TRIM(d.kodekaryawan), ''))::integer AS own_dept_guests,
        COUNT(*) FILTER (WHERE UPPER(COALESCE(td.status_trans, '')) = 'STARTED')::integer AS active_started_count
      FROM trans_day td
      WHERE td.canonical_kodekaryawan = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), ''))
    ) tr ON true
    LEFT JOIN LATERAL (
      SELECT
        COALESCE(
          jsonb_agg(
            jsonb_build_object(
              'guest_id', bd.guest_id,
              'booking_id', bd.booking_id,
              'booking_number', bd.booking_number,
              'booking_status', bd.booking_status,
              'source', bd.source,
              'booking_time', to_char(bd.booking_time, 'HH24:MI'),
              'estimated_end_time', to_char(bd.estimated_end_time, 'HH24:MI'),
              'adjusted_end_time', to_char(bd.adjusted_end_time, 'HH24:MI'),
              'estimated_duration_minutes', bd.estimated_duration_minutes,
              'extra_minutes', bd.extra_minutes,
              'guest_order', bd.guest_order,
              'guest_name', bd.guest_name,
              'guest_gender', bd.guest_gender,
              'guest_phone_wa', bd.guest_phone_wa,
              'guest_notes', bd.guest_notes,
              'contact_name', bd.contact_name,
              'booking_notes', bd.booking_notes,
              'service_type', bd.service_type,
              'therapist_kodekaryawan', bd.therapist_kodekaryawan,
              'therapist_idkaryawan', bd.therapist_idkaryawan,
              'therapist_name', bd.therapist_name,
              'is_cross_dept', (bd.booking_departemen IS NOT NULL AND bd.booking_departemen <> UPPER(TRIM(d.departemen))),
              'is_unlisted_therapist', false
            )
            ORDER BY bd.booking_time ASC, bd.booking_number ASC, bd.guest_order ASC
          ),
          '[]'::jsonb
        ) AS bookings,
        COUNT(*)::integer AS total_bookings,
        COUNT(*) FILTER (WHERE bd.booking_departemen = UPPER(TRIM(d.departemen)))::integer AS own_dept_bookings
      FROM booking_day_base bd
      WHERE bd.canonical_kodekaryawan = COALESCE(ki.canonical_kodekaryawan, NULLIF(TRIM(d.kodekaryawan), ''))
    ) bk ON true
    WHERE d.kode_outlet = v_target_outlet
      AND d.departemen IN ('TB', 'TR')
  ),
  therapist_shift_jmasuk AS (
    SELECT DISTINCT fb.jadwal_jmasuk AS candidate_jmasuk
    FROM flow_base fb
    WHERE fb.has_jadwal = true
      AND fb.jadwal_is_off = false
      AND fb.jadwal_jmasuk IS NOT NULL
  ),
  shift_candidates AS (
    SELECT candidate_jmasuk
    FROM therapist_shift_jmasuk
    UNION
    SELECT DISTINCT s.jmasuk AS candidate_jmasuk
    FROM public.hrd_master_shift s
    WHERE NOT EXISTS (SELECT 1 FROM therapist_shift_jmasuk)
      AND s.kode_outlet = v_target_outlet
      AND UPPER(COALESCE(s.aktif, 'Y')) = 'Y'
      AND UPPER(TRIM(COALESCE(s.namashift, ''))) <> 'OFF'
      AND s.jmasuk IS NOT NULL
      AND s.jmasuk <> '00:00:00'::time
  ),
  flow_calc AS (
    SELECT
      fb.*,
      CASE
        WHEN fb.has_absen = true
          OR (fb.has_jadwal AND NOT fb.jadwal_is_off AND fb.jadwal_jmasuk IS NOT NULL AND fb.leave_type IS NULL)
          THEN 0
        WHEN NOT fb.has_absen AND fb.leave_type IS NOT NULL THEN 1
        WHEN NOT fb.has_absen AND fb.has_jadwal AND fb.jadwal_is_off THEN 2
        ELSE 3
      END AS sort_bucket,
      CASE
        WHEN fb.has_jadwal AND NOT fb.jadwal_is_off AND fb.jadwal_jmasuk IS NOT NULL
          THEN fb.jadwal_jmasuk
        WHEN fb.has_absen = true
          THEN near.candidate_jmasuk
        ELSE NULL::time
      END AS effective_jmasuk,
      (
        fb.has_absen = true
        AND (NOT fb.has_jadwal OR fb.jadwal_is_off OR fb.jadwal_jmasuk IS NULL)
        AND near.candidate_jmasuk IS NOT NULL
      ) AS is_nearest_jmasuk
    FROM flow_base fb
    LEFT JOIN LATERAL (
      SELECT sc.candidate_jmasuk
      FROM shift_candidates sc
      WHERE fb.has_absen = true
        AND (NOT fb.has_jadwal OR fb.jadwal_is_off OR fb.jadwal_jmasuk IS NULL)
        AND fb.earliest_absen_time IS NOT NULL
      ORDER BY
        ABS(EXTRACT(EPOCH FROM (fb.earliest_absen_time - sc.candidate_jmasuk))) ASC,
        sc.candidate_jmasuk ASC
      LIMIT 1
    ) near ON true
  ),
  flow_enriched AS (
    SELECT
      fc.*,
      CASE
        WHEN fc.jadwal_jmasuk IS NOT NULL THEN to_char(fc.jadwal_jmasuk, 'HH24:MI')
        ELSE NULL
      END AS jadwal_jmasuk_wib,
      CASE
        WHEN fc.jadwal_jkeluar IS NOT NULL THEN to_char(fc.jadwal_jkeluar, 'HH24:MI')
        ELSE NULL
      END AS jadwal_jkeluar_wib,
      CASE
        WHEN fc.effective_jmasuk IS NOT NULL THEN to_char(fc.effective_jmasuk, 'HH24:MI')
        ELSE NULL
      END AS effective_jmasuk_wib,
      CASE
        WHEN fc.sort_bucket = 0 AND fc.effective_jmasuk IS NOT NULL
          THEN to_char(fc.effective_jmasuk, 'HH24:MI')
        WHEN fc.sort_bucket = 0
          THEN 'HADIR_NO_SHIFT'
        ELSE 'INACTIVE'
      END AS shift_group_key
    FROM flow_calc fc
  ),
  active_started_summary AS (
    SELECT COUNT(DISTINCT td2.trans_id)::integer AS total_active_started
    FROM trans_day td2
    WHERE UPPER(COALESCE(td2.status_trans, '')) = 'STARTED'
      AND EXISTS (
        SELECT 1
        FROM flow_enriched fe
        WHERE fe.canonical_kodekaryawan = td2.canonical_kodekaryawan
      )
  ),
  unassigned_agg AS (
    SELECT
      COALESCE(
        jsonb_agg(
          jsonb_build_object(
            'guest_id', bd.guest_id,
            'booking_id', bd.booking_id,
            'booking_number', bd.booking_number,
            'booking_status', bd.booking_status,
            'source', bd.source,
            'booking_time', to_char(bd.booking_time, 'HH24:MI'),
            'estimated_end_time', to_char(bd.estimated_end_time, 'HH24:MI'),
            'adjusted_end_time', to_char(bd.adjusted_end_time, 'HH24:MI'),
            'estimated_duration_minutes', bd.estimated_duration_minutes,
            'extra_minutes', bd.extra_minutes,
            'guest_order', bd.guest_order,
            'guest_name', bd.guest_name,
            'guest_gender', bd.guest_gender,
            'guest_phone_wa', bd.guest_phone_wa,
            'guest_notes', bd.guest_notes,
            'contact_name', bd.contact_name,
            'booking_notes', bd.booking_notes,
            'service_type', bd.service_type,
            'therapist_kodekaryawan', bd.therapist_kodekaryawan,
            'therapist_idkaryawan', bd.therapist_idkaryawan,
            'therapist_name', bd.therapist_name,
            'is_cross_dept', false,
            'is_unlisted_therapist', (bd.therapist_kodekaryawan IS NOT NULL)
          )
          ORDER BY bd.booking_time ASC, bd.booking_number ASC, bd.guest_order ASC
        ),
        '[]'::jsonb
      ) AS unassigned_json,
      COUNT(*) FILTER (WHERE bd.service_type = 'BM')::integer AS cnt_unassigned_bm,
      COUNT(*) FILTER (WHERE bd.service_type = 'RF')::integer AS cnt_unassigned_rf
    FROM booking_day_base bd
    WHERE bd.therapist_kodekaryawan IS NULL
       OR NOT EXISTS (
         SELECT 1
         FROM flow_therapist_canons ftc
         WHERE ftc.canonical_kodekaryawan = bd.canonical_kodekaryawan
       )
  ),
  booking_totals AS (
    SELECT
      COUNT(*) FILTER (WHERE bd.service_type = 'BM')::integer AS total_bm_bookings,
      COUNT(*) FILTER (WHERE bd.service_type = 'RF')::integer AS total_rf_bookings,
      COUNT(*)::integer AS total_active_bookings
    FROM booking_day_base bd
  )
  SELECT
    COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'kodekaryawan', f.kodekaryawan,
          'idkaryawan', f.idkaryawan,
          'namakaryawan', f.namakaryawan,
          'departemen', f.departemen,
          'primary_kodekaryawan', f.primary_kodekaryawan,
          'canonical_kodekaryawan', f.canonical_kodekaryawan,
          'is_dual_competency', f.is_dual_competency,
          'linked_kodekaryawan', f.linked_kodekaryawan,
          'linked_departemen', f.linked_departemen,
          'ngroup', f.ngroup,
          'noslot', f.noslot,
          'attendance_status', f.attendance_status,
          'fp_in', f.fp_in,
          'fp_out', f.fp_out,
          'fp_in_wib', f.fp_in_wib,
          'fp_out_wib', f.fp_out_wib,
          'jadwal_status', f.jadwal_status,
          'jadwal_shift_name', f.jadwal_shift_name,
          'jadwal_jmasuk_wib', f.jadwal_jmasuk_wib,
          'jadwal_jkeluar_wib', f.jadwal_jkeluar_wib,
          'effective_jmasuk_wib', f.effective_jmasuk_wib,
          'is_nearest_jmasuk', f.is_nearest_jmasuk,
          'shift_group_key', f.shift_group_key,
          'sort_bucket', f.sort_bucket,
          'leave_type', f.leave_type,
          'leave_tag', f.leave_tag,
          'leave_label', f.leave_label,
          'leave_note', f.leave_note,
          'total_guests', f.total_guests,
          'own_dept_guests', f.own_dept_guests,
          'cross_dept_guests', f.cross_dept_guests,
          'active_started_count', f.active_started_count,
          'guests', f.guests,
          'total_bookings', f.total_bookings,
          'own_dept_bookings', f.own_dept_bookings,
          'cross_dept_bookings', f.cross_dept_bookings,
          'bookings', f.bookings
        )
        ORDER BY
          f.sort_bucket ASC,
          f.effective_jmasuk ASC NULLS LAST,
          CASE WHEN v_status_slot = 0 THEN f.slot_num ELSE NULL END ASC NULLS LAST,
          CASE WHEN v_status_slot = 0 THEN COALESCE(NULLIF(f.noslot, ''), 'zzzzzz') ELSE '' END ASC,
          CASE WHEN v_status_slot = 1 THEN f.slot_num ELSE NULL END DESC NULLS LAST,
          CASE WHEN v_status_slot = 1 THEN f.noslot ELSE '' END DESC,
          f.fp_in ASC NULLS LAST,
          f.group_num ASC NULLS LAST,
          COALESCE(NULLIF(f.ngroup, ''), 'zzzzzz') ASC,
          f.namakaryawan ASC,
          f.kodekaryawan ASC
      )
      FROM flow_enriched f
      WHERE f.departemen = 'TB'
    ), '[]'::jsonb),
    COALESCE((
      SELECT jsonb_agg(
        jsonb_build_object(
          'kodekaryawan', f.kodekaryawan,
          'idkaryawan', f.idkaryawan,
          'namakaryawan', f.namakaryawan,
          'departemen', f.departemen,
          'primary_kodekaryawan', f.primary_kodekaryawan,
          'canonical_kodekaryawan', f.canonical_kodekaryawan,
          'is_dual_competency', f.is_dual_competency,
          'linked_kodekaryawan', f.linked_kodekaryawan,
          'linked_departemen', f.linked_departemen,
          'ngroup', f.ngroup,
          'noslot', f.noslot,
          'attendance_status', f.attendance_status,
          'fp_in', f.fp_in,
          'fp_out', f.fp_out,
          'fp_in_wib', f.fp_in_wib,
          'fp_out_wib', f.fp_out_wib,
          'jadwal_status', f.jadwal_status,
          'jadwal_shift_name', f.jadwal_shift_name,
          'jadwal_jmasuk_wib', f.jadwal_jmasuk_wib,
          'jadwal_jkeluar_wib', f.jadwal_jkeluar_wib,
          'effective_jmasuk_wib', f.effective_jmasuk_wib,
          'is_nearest_jmasuk', f.is_nearest_jmasuk,
          'shift_group_key', f.shift_group_key,
          'sort_bucket', f.sort_bucket,
          'leave_type', f.leave_type,
          'leave_tag', f.leave_tag,
          'leave_label', f.leave_label,
          'leave_note', f.leave_note,
          'total_guests', f.total_guests,
          'own_dept_guests', f.own_dept_guests,
          'cross_dept_guests', f.cross_dept_guests,
          'active_started_count', f.active_started_count,
          'guests', f.guests,
          'total_bookings', f.total_bookings,
          'own_dept_bookings', f.own_dept_bookings,
          'cross_dept_bookings', f.cross_dept_bookings,
          'bookings', f.bookings
        )
        ORDER BY
          f.sort_bucket ASC,
          f.effective_jmasuk ASC NULLS LAST,
          CASE WHEN v_status_slot = 0 THEN f.slot_num ELSE NULL END ASC NULLS LAST,
          CASE WHEN v_status_slot = 0 THEN COALESCE(NULLIF(f.noslot, ''), 'zzzzzz') ELSE '' END ASC,
          CASE WHEN v_status_slot = 1 THEN f.slot_num ELSE NULL END DESC NULLS LAST,
          CASE WHEN v_status_slot = 1 THEN f.noslot ELSE '' END DESC,
          f.fp_in ASC NULLS LAST,
          f.group_num ASC NULLS LAST,
          COALESCE(NULLIF(f.ngroup, ''), 'zzzzzz') ASC,
          f.namakaryawan ASC,
          f.kodekaryawan ASC
      )
      FROM flow_enriched f
      WHERE f.departemen = 'TR'
    ), '[]'::jsonb),
    COUNT(*) FILTER (WHERE f.departemen = 'TB')::integer,
    COUNT(*) FILTER (WHERE f.departemen = 'TB' AND f.attendance_status = 'PRESENT')::integer,
    COALESCE(SUM(f.own_dept_guests) FILTER (WHERE f.departemen = 'TB'), 0)::integer,
    COUNT(*) FILTER (WHERE f.departemen = 'TR')::integer,
    COUNT(*) FILTER (WHERE f.departemen = 'TR' AND f.attendance_status = 'PRESENT')::integer,
    COALESCE(SUM(f.own_dept_guests) FILTER (WHERE f.departemen = 'TR'), 0)::integer,
    COALESCE((SELECT ass.total_active_started FROM active_started_summary ass), 0)::integer,
    COALESCE((SELECT ua.unassigned_json FROM unassigned_agg ua), '[]'::jsonb),
    COALESCE((SELECT ua.cnt_unassigned_bm FROM unassigned_agg ua), 0)::integer,
    COALESCE((SELECT ua.cnt_unassigned_rf FROM unassigned_agg ua), 0)::integer,
    COALESCE((SELECT bt.total_bm_bookings FROM booking_totals bt), 0)::integer,
    COALESCE((SELECT bt.total_rf_bookings FROM booking_totals bt), 0)::integer,
    COALESCE((SELECT bt.total_active_bookings FROM booking_totals bt), 0)::integer
  INTO
    v_bm_rows,
    v_rf_rows,
    v_bm_therapists,
    v_bm_present,
    v_bm_guests,
    v_rf_therapists,
    v_rf_present,
    v_rf_guests,
    v_total_active_started,
    v_unassigned_bookings,
    v_unassigned_bm_bookings,
    v_unassigned_rf_bookings,
    v_bm_bookings,
    v_rf_bookings,
    v_total_active_bookings
  FROM flow_enriched f;

  RETURN jsonb_build_object(
    'kode_outlet', v_target_outlet,
    'name_outlet', COALESCE(v_name_outlet, v_target_outlet),
    'tanggal', v_target_date,
    'today_wib', v_today_wib,
    'is_outlet_locked', v_is_locked,
    'can_manage_booking', (v_user_role = 19),
    'settings', jsonb_build_object(
      'scope', v_settings_scope,
      'is_outlet_override', v_is_outlet_override,
      'rf_extra_minutes', v_rf_extra_min,
      'bm_extra_minutes', v_bm_extra_min,
      'global_rf_extra_minutes', v_global_rf_min,
      'global_bm_extra_minutes', v_global_bm_min,
      'notes', v_settings_notes,
      'updated_by', v_settings_updated_by,
      'updated_at', v_settings_updated_at,
      'can_manage_settings', (v_user_role IN (5, 8, 14, 20)),
      'can_manage_global_settings', (v_user_role IN (5, 8, 20))
    ),
    'master', jsonb_build_object(
      'status_slot', v_status_slot,
      'direction', CASE WHEN v_status_slot = 0 THEN 'ASC' ELSE 'DESC' END,
      'label', CASE WHEN v_status_slot = 0 THEN 'ATAS' ELSE 'BAWAH' END,
      'source', v_source,
      'master_found', v_master_found,
      'updated_by', v_updated_by,
      'updated_at', v_updated_at
    ),
    'summary', jsonb_build_object(
      'bm_therapists', COALESCE(v_bm_therapists, 0),
      'bm_present', COALESCE(v_bm_present, 0),
      'bm_guests', COALESCE(v_bm_guests, 0),
      'rf_therapists', COALESCE(v_rf_therapists, 0),
      'rf_present', COALESCE(v_rf_present, 0),
      'rf_guests', COALESCE(v_rf_guests, 0),
      'total_active_started', COALESCE(v_total_active_started, 0),
      'bm_bookings', COALESCE(v_bm_bookings, 0),
      'rf_bookings', COALESCE(v_rf_bookings, 0),
      'unassigned_bm_bookings', COALESCE(v_unassigned_bm_bookings, 0),
      'unassigned_rf_bookings', COALESCE(v_unassigned_rf_bookings, 0),
      'total_active_bookings', COALESCE(v_total_active_bookings, 0)
    ),
    'bm_rows', COALESCE(v_bm_rows, '[]'::jsonb),
    'rf_rows', COALESCE(v_rf_rows, '[]'::jsonb),
    'unassigned_bookings', COALESCE(v_unassigned_bookings, '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_pos_therapist_flow(TEXT, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_pos_therapist_flow(TEXT, DATE) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
