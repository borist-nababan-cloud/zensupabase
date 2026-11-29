-- ============================================================================
-- Migration: Dual-Competency Therapist Linking (BM <-> RF) & Therapist Flow Union
-- Date: 2026-11-29
-- Author: Zen Family Spa Architect
-- Description:
--   1. Adds cloud-only self-referencing column `primary_kodekaryawan` to
--      `public.ot_hrd_karyawan_info` (safe from SyncAgent / Desktop upserts).
--   2. Adds FK, self-link check constraint, unique index per (primary, dept),
--      and integrity trigger `trg_validate_karyawan_primary_link` enforcing:
--      - Same `kode_outlet`
--      - Both records must be `TB` or `TR` with opposite departments (`TB` <-> `TR`)
--      - No self-linking, no 2-level chaining, and no duplicate dept alias per primary
--   3. Creates SECURITY DEFINER RPC `public.set_karyawan_primary_link(...)`
--      enforcing WHM `/hrd/karyawan-info` RBAC (Roles 2, 5, 6, 8, 13, 14, 15)
--      with server-side outlet locking for Roles 6, 14, 15.
--   4. Updates SECURITY DEFINER RPC `public.get_pos_therapist_flow(...)` to merge
--      attendance and guest transactions across linked `TB`/`TR` identities
--      (Option A: combined timeline with `BM`/`RF` cross-dept tags, zero
--      double-counting on `bm_guests`, `rf_guests`, and `total_active_started`).
-- ============================================================================

SET ROLE postgres;

-- ----------------------------------------------------------------------------
-- 1. Schema Column, Constraints & Indexes on public.ot_hrd_karyawan_info
-- ----------------------------------------------------------------------------
ALTER TABLE public.ot_hrd_karyawan_info
  ADD COLUMN IF NOT EXISTS primary_kodekaryawan TEXT NULL;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'fk_ot_hrd_karyawan_primary_kode'
      AND conrelid = 'public.ot_hrd_karyawan_info'::regclass
  ) THEN
    ALTER TABLE public.ot_hrd_karyawan_info
      ADD CONSTRAINT fk_ot_hrd_karyawan_primary_kode
      FOREIGN KEY (primary_kodekaryawan)
      REFERENCES public.ot_hrd_karyawan_info (kodekaryawan)
      ON DELETE SET NULL
      ON UPDATE CASCADE;
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'chk_ot_hrd_karyawan_primary_not_self'
      AND conrelid = 'public.ot_hrd_karyawan_info'::regclass
  ) THEN
    ALTER TABLE public.ot_hrd_karyawan_info
      ADD CONSTRAINT chk_ot_hrd_karyawan_primary_not_self
      CHECK (primary_kodekaryawan IS NULL OR primary_kodekaryawan <> kodekaryawan);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_ot_hrd_karyawan_primary_kode
  ON public.ot_hrd_karyawan_info (primary_kodekaryawan)
  WHERE primary_kodekaryawan IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_ot_hrd_karyawan_primary_dept
  ON public.ot_hrd_karyawan_info (primary_kodekaryawan, UPPER(TRIM(COALESCE(departemen, ''))))
  WHERE primary_kodekaryawan IS NOT NULL;

-- ----------------------------------------------------------------------------
-- 2. Integrity Trigger for primary_kodekaryawan Linking
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.fn_validate_karyawan_primary_link()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_sec_dept TEXT;
  v_pri_dept TEXT;
  v_pri RECORD;
BEGIN
  NEW.primary_kodekaryawan := NULLIF(TRIM(COALESCE(NEW.primary_kodekaryawan, '')), '');

  -- Only run link validations when primary_kodekaryawan is actively being set/changed
  -- so routine SyncAgent / ZenSystem Desktop upserts are never blocked.
  IF NEW.primary_kodekaryawan IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.primary_kodekaryawan IS DISTINCT FROM OLD.primary_kodekaryawan) THEN

    IF NEW.primary_kodekaryawan = TRIM(COALESCE(NEW.kodekaryawan, '')) THEN
      RAISE EXCEPTION 'Karyawan tidak dapat ditautkan ke kode miliknya sendiri (%).', NEW.kodekaryawan
        USING ERRCODE = '22023';
    END IF;

    v_sec_dept := UPPER(TRIM(COALESCE(NEW.departemen, '')));
    IF v_sec_dept NOT IN ('TB', 'TR') THEN
      RAISE EXCEPTION 'Penautan dual kompetensi hanya berlaku untuk departemen TB (Body Massage) dan TR (Reflexology).'
        USING ERRCODE = '22023';
    END IF;

    SELECT kodekaryawan, kode_outlet, departemen, primary_kodekaryawan
    INTO v_pri
    FROM public.ot_hrd_karyawan_info
    WHERE kodekaryawan = NEW.primary_kodekaryawan;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Kode karyawan utama (%) tidak ditemukan.', NEW.primary_kodekaryawan
        USING ERRCODE = '23503';
    END IF;

    IF TRIM(COALESCE(v_pri.kode_outlet, '')) <> TRIM(COALESCE(NEW.kode_outlet, '')) THEN
      RAISE EXCEPTION 'Penautan gagal: karyawan utama (%) dan alias (%) harus berada di outlet yang sama.',
        NEW.primary_kodekaryawan, NEW.kodekaryawan
        USING ERRCODE = '22023';
    END IF;

    v_pri_dept := UPPER(TRIM(COALESCE(v_pri.departemen, '')));
    IF v_pri_dept NOT IN ('TB', 'TR') THEN
      RAISE EXCEPTION 'Karyawan utama (%) harus berasal dari departemen TB atau TR.', NEW.primary_kodekaryawan
        USING ERRCODE = '22023';
    END IF;

    IF v_pri_dept = v_sec_dept THEN
      RAISE EXCEPTION 'Penautan dual kompetensi harus menghubungkan departemen yang berbeda (TB <-> TR), bukan % dengan %.',
        v_pri_dept, v_sec_dept
        USING ERRCODE = '22023';
    END IF;

    IF NULLIF(TRIM(COALESCE(v_pri.primary_kodekaryawan, '')), '') IS NOT NULL THEN
      RAISE EXCEPTION 'Karyawan target (%) sudah berstatus alias dari %. Pilih ID Utama secara langsung.',
        NEW.primary_kodekaryawan, v_pri.primary_kodekaryawan
        USING ERRCODE = '22023';
    END IF;

    IF EXISTS (
      SELECT 1
      FROM public.ot_hrd_karyawan_info c
      WHERE c.primary_kodekaryawan = NEW.kodekaryawan
        AND c.kodekaryawan <> NEW.kodekaryawan
    ) THEN
      RAISE EXCEPTION 'Karyawan % sudah menjadi ID Utama bagi kode lain dan tidak dapat dijadikan alias.',
        NEW.kodekaryawan
        USING ERRCODE = '22023';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_validate_karyawan_primary_link ON public.ot_hrd_karyawan_info;
CREATE TRIGGER trg_validate_karyawan_primary_link
  BEFORE INSERT OR UPDATE ON public.ot_hrd_karyawan_info
  FOR EACH ROW
  EXECUTE FUNCTION public.fn_validate_karyawan_primary_link();

-- ----------------------------------------------------------------------------
-- 3. RPC: public.set_karyawan_primary_link(p_secondary_kodekaryawan, p_primary_kodekaryawan)
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_karyawan_primary_link(
  p_secondary_kodekaryawan TEXT,
  p_primary_kodekaryawan TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_user_role INTEGER;
  v_user_outlet TEXT;
  v_sec TEXT := NULLIF(TRIM(COALESCE(p_secondary_kodekaryawan, '')), '');
  v_pri TEXT := NULLIF(TRIM(COALESCE(p_primary_kodekaryawan, '')), '');
  v_sec_row RECORD;
  v_pri_row RECORD;
  v_sec_dept TEXT;
  v_pri_dept TEXT;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
  END IF;

  SELECT user_role, NULLIF(TRIM(kode_outlet), '')
  INTO v_user_role, v_user_outlet
  FROM public.users_profile
  WHERE uid = v_uid;

  IF v_user_role IS NULL OR v_user_role NOT IN (2, 5, 6, 8, 13, 14, 15) THEN
    RAISE EXCEPTION 'Akses ditolak. Role Anda tidak berwenang mengubah tautan karyawan.'
      USING ERRCODE = '42501';
  END IF;

  IF v_sec IS NULL THEN
    RAISE EXCEPTION 'Kode karyawan alias wajib diisi.' USING ERRCODE = '22023';
  END IF;

  SELECT kodekaryawan, idkaryawan, namakaryawan, kode_outlet, departemen, primary_kodekaryawan
  INTO v_sec_row
  FROM public.ot_hrd_karyawan_info
  WHERE kodekaryawan = v_sec
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Data karyawan (%) tidak ditemukan.', v_sec USING ERRCODE = 'P0002';
  END IF;

  IF v_user_role IN (6, 14, 15) THEN
    IF v_user_outlet IS NULL THEN
      RAISE EXCEPTION 'Kode outlet wajib terdaftar pada profil pengguna Anda.' USING ERRCODE = '22023';
    END IF;
    IF TRIM(COALESCE(v_sec_row.kode_outlet, '')) <> v_user_outlet THEN
      RAISE EXCEPTION 'Akses ditolak. Anda hanya dapat mengelola karyawan pada outlet %.', v_user_outlet
        USING ERRCODE = '42501';
    END IF;
  END IF;

  -- Mode UNLINK
  IF v_pri IS NULL THEN
    UPDATE public.ot_hrd_karyawan_info
    SET primary_kodekaryawan = NULL,
        updated_at = now()
    WHERE kodekaryawan = v_sec;

    RETURN jsonb_build_object(
      'success', true,
      'action', 'UNLINKED',
      'kodekaryawan', v_sec,
      'primary_kodekaryawan', NULL
    );
  END IF;

  -- Mode LINK
  IF v_pri = v_sec THEN
    RAISE EXCEPTION 'Karyawan tidak dapat ditautkan ke kode miliknya sendiri.' USING ERRCODE = '22023';
  END IF;

  v_sec_dept := UPPER(TRIM(COALESCE(v_sec_row.departemen, '')));
  IF v_sec_dept NOT IN ('TB', 'TR') THEN
    RAISE EXCEPTION 'Penautan dual kompetensi hanya berlaku untuk departemen TB dan TR.'
      USING ERRCODE = '22023';
  END IF;

  SELECT kodekaryawan, idkaryawan, namakaryawan, kode_outlet, departemen, primary_kodekaryawan
  INTO v_pri_row
  FROM public.ot_hrd_karyawan_info
  WHERE kodekaryawan = v_pri
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Kode karyawan utama (%) tidak ditemukan.', v_pri USING ERRCODE = 'P0002';
  END IF;

  IF v_user_role IN (6, 14, 15) AND TRIM(COALESCE(v_pri_row.kode_outlet, '')) <> v_user_outlet THEN
    RAISE EXCEPTION 'Akses ditolak. Karyawan utama harus berada pada outlet %.', v_user_outlet
      USING ERRCODE = '42501';
  END IF;

  IF TRIM(COALESCE(v_pri_row.kode_outlet, '')) <> TRIM(COALESCE(v_sec_row.kode_outlet, '')) THEN
    RAISE EXCEPTION 'Karyawan utama (%) dan alias (%) harus berada pada outlet yang sama.', v_pri, v_sec
      USING ERRCODE = '22023';
  END IF;

  v_pri_dept := UPPER(TRIM(COALESCE(v_pri_row.departemen, '')));
  IF v_pri_dept NOT IN ('TB', 'TR') THEN
    RAISE EXCEPTION 'Karyawan utama (%) harus berasal dari departemen TB atau TR.', v_pri
      USING ERRCODE = '22023';
  END IF;

  IF v_pri_dept = v_sec_dept THEN
    RAISE EXCEPTION 'Penautan harus menghubungkan departemen berbeda (TB <-> TR), bukan % dengan %.',
      v_pri_dept, v_sec_dept
      USING ERRCODE = '22023';
  END IF;

  IF NULLIF(TRIM(COALESCE(v_pri_row.primary_kodekaryawan, '')), '') IS NOT NULL THEN
    RAISE EXCEPTION 'Karyawan % sudah berstatus alias dari %. Pilih ID Utama langsung.',
      v_pri, v_pri_row.primary_kodekaryawan
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.ot_hrd_karyawan_info c
    WHERE c.primary_kodekaryawan = v_sec
      AND c.kodekaryawan <> v_sec
  ) THEN
    RAISE EXCEPTION 'Karyawan % sudah memiliki alias tertaut dan tidak dapat dijadikan alias.', v_sec
      USING ERRCODE = '22023';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.ot_hrd_karyawan_info c
    WHERE c.primary_kodekaryawan = v_pri
      AND UPPER(TRIM(COALESCE(c.departemen, ''))) = v_sec_dept
      AND c.kodekaryawan <> v_sec
  ) THEN
    RAISE EXCEPTION 'ID Utama % sudah memiliki alias aktif untuk departemen %.', v_pri, v_sec_dept
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.ot_hrd_karyawan_info
  SET primary_kodekaryawan = v_pri,
      updated_at = now()
  WHERE kodekaryawan = v_sec;

  RETURN jsonb_build_object(
    'success', true,
    'action', 'LINKED',
    'kodekaryawan', v_sec,
    'primary_kodekaryawan', v_pri,
    'primary_namakaryawan', v_pri_row.namakaryawan,
    'primary_departemen', v_pri_dept
  );
END;
$$;

REVOKE ALL ON FUNCTION public.set_karyawan_primary_link(TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_karyawan_primary_link(TEXT, TEXT) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 4. Update RPC: public.get_pos_therapist_flow(p_kode_outlet, p_tanggal)
-- ----------------------------------------------------------------------------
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

  v_status_slot SMALLINT := 0;
  v_source TEXT := 'DEFAULT';
  v_updated_by TEXT := NULL;
  v_updated_at TIMESTAMPTZ := NULL;
  v_master_found BOOLEAN := false;
  v_prev_slot SMALLINT := NULL;

  v_bm_rows JSONB := '[]'::jsonb;
  v_rf_rows JSONB := '[]'::jsonb;
  v_bm_therapists INTEGER := 0;
  v_bm_present INTEGER := 0;
  v_bm_guests INTEGER := 0;
  v_rf_therapists INTEGER := 0;
  v_rf_present INTEGER := 0;
  v_rf_guests INTEGER := 0;
  v_total_active_started INTEGER := 0;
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

  SELECT mo.name_outlet
  INTO v_name_outlet
  FROM public.master_outlet mo
  WHERE mo.kode_outlet = v_target_outlet;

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

  -- 4. Compute Therapist Flow rows with Dual-Competency Identity Merge (Option A)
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
      END AS tx_service_label
    FROM trans_day_base tb
  ),
  flow_enriched AS (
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
      tr.guests,
      tr.total_guests,
      tr.own_dept_guests,
      GREATEST(0, tr.total_guests - tr.own_dept_guests)::integer AS cross_dept_guests,
      tr.active_started_count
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
    LEFT JOIN LATERAL (
      SELECT
        COALESCE(
          jsonb_agg(
            jsonb_build_object(
              'trans_id', td.trans_id,
              'start_time', CASE WHEN td.start_time IS NOT NULL THEN to_char(td.start_time, 'HH24:MI:SS') ELSE NULL END,
              'end_time', CASE WHEN td.end_time IS NOT NULL THEN to_char(td.end_time, 'HH24:MI:SS') ELSE NULL END,
              'nama_customer', td.nama_customer,
              'room_id', td.room_id,
              'status_trans', td.status_trans,
              'byrequest', td.byrequest,
              'typejasa', td.typejasa,
              'rcpt', td.rcpt,
              'guest_kodekaryawan', td.tx_kodekaryawan,
              'guest_departemen', td.tx_departemen,
              'guest_service_label', td.tx_service_label,
              'is_cross_dept', (td.tx_departemen IS NOT NULL AND td.tx_departemen <> UPPER(TRIM(d.departemen)))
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
    WHERE d.kode_outlet = v_target_outlet
      AND d.departemen IN ('TB', 'TR')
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
          'total_guests', f.total_guests,
          'own_dept_guests', f.own_dept_guests,
          'cross_dept_guests', f.cross_dept_guests,
          'active_started_count', f.active_started_count,
          'guests', f.guests
        )
        ORDER BY
          f.group_num ASC NULLS LAST,
          COALESCE(NULLIF(f.ngroup, ''), 'zzzzzz') ASC,
          CASE WHEN v_status_slot = 0 THEN f.slot_num ELSE NULL END ASC NULLS LAST,
          CASE WHEN v_status_slot = 0 THEN COALESCE(NULLIF(f.noslot, ''), 'zzzzzz') ELSE '' END ASC,
          CASE WHEN v_status_slot = 1 THEN f.slot_num ELSE NULL END DESC NULLS LAST,
          CASE WHEN v_status_slot = 1 THEN f.noslot ELSE '' END DESC,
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
          'total_guests', f.total_guests,
          'own_dept_guests', f.own_dept_guests,
          'cross_dept_guests', f.cross_dept_guests,
          'active_started_count', f.active_started_count,
          'guests', f.guests
        )
        ORDER BY
          f.group_num ASC NULLS LAST,
          COALESCE(NULLIF(f.ngroup, ''), 'zzzzzz') ASC,
          CASE WHEN v_status_slot = 0 THEN f.slot_num ELSE NULL END ASC NULLS LAST,
          CASE WHEN v_status_slot = 0 THEN COALESCE(NULLIF(f.noslot, ''), 'zzzzzz') ELSE '' END ASC,
          CASE WHEN v_status_slot = 1 THEN f.slot_num ELSE NULL END DESC NULLS LAST,
          CASE WHEN v_status_slot = 1 THEN f.noslot ELSE '' END DESC,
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
    COALESCE((SELECT ass.total_active_started FROM active_started_summary ass), 0)::integer
  INTO
    v_bm_rows,
    v_rf_rows,
    v_bm_therapists,
    v_bm_present,
    v_bm_guests,
    v_rf_therapists,
    v_rf_present,
    v_rf_guests,
    v_total_active_started
  FROM flow_enriched f;

  RETURN jsonb_build_object(
    'kode_outlet', v_target_outlet,
    'name_outlet', COALESCE(v_name_outlet, v_target_outlet),
    'tanggal', v_target_date,
    'today_wib', v_today_wib,
    'is_outlet_locked', v_is_locked,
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
      'total_active_started', COALESCE(v_total_active_started, 0)
    ),
    'bm_rows', COALESCE(v_bm_rows, '[]'::jsonb),
    'rf_rows', COALESCE(v_rf_rows, '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION public.get_pos_therapist_flow(TEXT, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_pos_therapist_flow(TEXT, DATE) TO authenticated, service_role;

-- Reload PostgREST schema cache
NOTIFY pgrst, 'reload schema';
