-- ============================================================================
-- Migration: Add Custom Expiry Date Option (Min Today+1, Supports >120 Days)
--            to GC Compliment Activation & Align GC Extension Eligibility
-- Date: 2026-11-30
-- Author: Zen Family Spa Architect
-- Description:
--   1. Drops 4-arg activate_pos_gc_compliments(UUID[], TEXT, INTEGER, TEXT) and
--      recreates 5-arg activate_pos_gc_compliments(p_gc_uids, p_pack_number,
--      p_validity_months, p_timezone, p_expired_date):
--        - If p_expired_date IS NOT NULL:
--            * Enforces p_expired_date >= (today_user + 1) and <= (today_user + 3650).
--            * Stores ot_pos_gc_compliment.validity_months = NULL.
--            * Sets v_validity_days = (p_expired_date - today_user).
--        - Else uses p_validity_months IN (1, 2, 3, 4) => 30/60/90/120 days.
--        - For v_validity_days <= 120:
--            * buy_at = ((expired_date - 120)::text || ' 12:00:00+07:00')::timestamptz
--            * original_buy_at = activated_at when v_validity_days <> 120
--        - For v_validity_days > 120:
--            * buy_at = activated_at (authentic activation time, never future-dated)
--            * original_buy_at = NULL (validated via expired_date in ZenSystem)
--   2. Updates extend_pos_gc_expiry(...) to evaluate expiry against
--      COALESCE(v_gc.expired_date, v_buy_date_user + 120) so GCs with
--      expired_date > buy_at + 120 days are never falsely marked expired early.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Recreate public.activate_pos_gc_compliments(...) with p_expired_date
-- ----------------------------------------------------------------------------
DROP FUNCTION IF EXISTS public.activate_pos_gc_compliments(UUID[], TEXT, INTEGER, TEXT);

CREATE OR REPLACE FUNCTION public.activate_pos_gc_compliments(
  p_gc_uids UUID[],
  p_pack_number TEXT,
  p_validity_months INTEGER DEFAULT 1,
  p_timezone TEXT DEFAULT 'Asia/Jakarta',
  p_expired_date DATE DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_uid UUID;
  v_actor_role INTEGER;
  v_actor_outlet TEXT;
  v_actor_name TEXT;

  v_unique_uids UUID[];
  v_pack TEXT := TRIM(COALESCE(p_pack_number, ''));
  v_requested_tz TEXT := NULLIF(TRIM(COALESCE(p_timezone, '')), '');
  v_tz TEXT := 'Asia/Jakarta';
  v_activated_at TIMESTAMPTZ := now();
  v_today_user DATE;
  v_stored_validity_months INTEGER;
  v_validity_days INTEGER;
  v_expired_date DATE;
  v_pos_buy_at TIMESTAMPTZ;
  v_original_buy_at TIMESTAMPTZ;
  v_id_payment TEXT;

  v_locked_count INTEGER := 0;
  v_rec RECORD;
  v_rows JSONB := '[]'::jsonb;
BEGIN
  SELECT user_uid, user_role, user_outlet, user_name
  INTO v_actor_uid, v_actor_role, v_actor_outlet, v_actor_name
  FROM public._assert_gc_compliment_access();

  SELECT array_agg(DISTINCT u)
  INTO v_unique_uids
  FROM unnest(COALESCE(p_gc_uids, ARRAY[]::UUID[])) u
  WHERE u IS NOT NULL;

  IF v_unique_uids IS NULL OR COALESCE(array_length(v_unique_uids, 1), 0) = 0 THEN
    RAISE EXCEPTION 'Pilih minimal 1 GC Compliment yang akan diaktifkan.' USING ERRCODE = '22023';
  END IF;

  IF v_pack = '' THEN
    RAISE EXCEPTION 'Pack Number wajib diisi saat mengaktifkan GC.' USING ERRCODE = '22023';
  END IF;

  -- Validate user timezone safely against PostgreSQL IANA timezone catalog
  IF v_requested_tz IS NOT NULL THEN
    SELECT name
    INTO v_tz
    FROM pg_catalog.pg_timezone_names
    WHERE name = v_requested_tz
    LIMIT 1;

    IF v_tz IS NULL THEN
      v_tz := 'Asia/Jakarta';
    END IF;
  END IF;

  v_today_user := (v_activated_at AT TIME ZONE v_tz)::date;

  IF p_expired_date IS NOT NULL THEN
    IF p_expired_date < (v_today_user + 1) THEN
      RAISE EXCEPTION 'Tanggal kadaluarsa minimal besok (%).',
        to_char(v_today_user + 1, 'DD/MM/YYYY')
        USING ERRCODE = '22023';
    END IF;

    IF p_expired_date > (v_today_user + 3650) THEN
      RAISE EXCEPTION 'Tanggal kadaluarsa maksimal 10 tahun dari hari ini.'
        USING ERRCODE = '22023';
    END IF;

    v_expired_date := p_expired_date;
    v_validity_days := (v_expired_date - v_today_user);
    v_stored_validity_months := NULL;
  ELSE
    IF p_validity_months IS NULL OR p_validity_months NOT IN (1, 2, 3, 4) THEN
      RAISE EXCEPTION 'Pilihan Masa Berlaku tidak valid. Pilih 1 Bulan, 2 Bulan, 3 Bulan, 4 Bulan, atau Pilih Tanggal.'
        USING ERRCODE = '22023';
    END IF;

    v_validity_days := p_validity_months * 30;
    v_expired_date := v_today_user + v_validity_days;
    v_stored_validity_months := p_validity_months;
  END IF;

  -- For <= 120 days, keep buy_at aligned to (expired_date - 120 days) 12:00 WIB
  -- so even legacy 120-day desktop guards evaluate the exact chosen expiry.
  -- For > 120 days, preserve authentic activation timestamp in buy_at (never future-dated);
  -- ZenSystem Desktop prioritizes expired_date when present.
  IF v_validity_days <= 120 THEN
    v_pos_buy_at := (((v_expired_date - 120)::text || ' 12:00:00+07:00')::timestamptz);
    v_original_buy_at := CASE WHEN v_validity_days <> 120 THEN v_activated_at ELSE NULL END;
  ELSE
    v_pos_buy_at := v_activated_at;
    v_original_buy_at := NULL;
  END IF;

  v_id_payment := 'WHMAPP.111.'
    || to_char(v_activated_at AT TIME ZONE 'Asia/Jakarta', 'YYYYMMDDHH24MISS')
    || '.'
    || UPPER(substr(replace(gen_random_uuid()::text, '-', ''), 1, 4));

  -- Lock all target rows atomically in deterministic order
  FOR v_rec IN
    SELECT *
    FROM public.ot_pos_gc_compliment
    WHERE uid = ANY(v_unique_uids)
    ORDER BY gc_number ASC
    FOR UPDATE
  LOOP
    v_locked_count := v_locked_count + 1;

    IF v_rec.is_active = true THEN
      RAISE EXCEPTION 'GC % sudah aktif sebelumnya dan tidak dapat diaktifkan ulang.', v_rec.gc_number
        USING ERRCODE = '22023';
    END IF;

    IF EXISTS (SELECT 1 FROM public.ot_pos_gc_transaction WHERE gc_number = v_rec.gc_number) THEN
      RAISE EXCEPTION 'Nomor GC % sudah terdaftar pada transaksi POS (ot_pos_gc_transaction).', v_rec.gc_number
        USING ERRCODE = '23505';
    END IF;

    IF EXISTS (SELECT 1 FROM public.ot_pos_gc_transaction WHERE qrcode = v_rec.qrcode) THEN
      RAISE EXCEPTION 'QR Code untuk GC % sudah terdaftar pada transaksi POS (ot_pos_gc_transaction).', v_rec.gc_number
        USING ERRCODE = '23505';
    END IF;
  END LOOP;

  IF v_locked_count <> array_length(v_unique_uids, 1) THEN
    RAISE EXCEPTION 'Sebagian data GC Compliment tidak ditemukan.' USING ERRCODE = 'P0002';
  END IF;

  -- Insert all selected GCs into public.ot_pos_gc_transaction
  INSERT INTO public.ot_pos_gc_transaction (
    gc_number,
    gc_barcode,
    qrcode,
    pack_number,
    nama_gc,
    value,
    buy_at,
    original_buy_at,
    expired_date,
    has_used,
    is_active,
    id_payment_buy,
    kode_outlet_buy,
    created_at,
    created_by
  )
  SELECT
    c.gc_number,
    c.gc_barcode,
    c.qrcode,
    v_pack,
    c.nama_gc,
    COALESCE(c.harga_jasa, 0)::double precision,
    v_pos_buy_at,
    v_original_buy_at,
    v_expired_date,
    false,
    true,
    v_id_payment,
    '111',
    now(),
    v_actor_uid
  FROM public.ot_pos_gc_compliment c
  WHERE c.uid = ANY(v_unique_uids);

  -- Update compliment registry status & true activation audit metadata
  UPDATE public.ot_pos_gc_compliment
  SET
    is_active = true,
    is_sold = true,
    pack_number = v_pack,
    id_payment_buy = v_id_payment,
    expired_date = v_expired_date,
    validity_months = v_stored_validity_months,
    activated_at = v_activated_at,
    activated_by = v_actor_uid,
    activated_by_name = v_actor_name
  WHERE uid = ANY(v_unique_uids);

  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'uid', c.uid,
        'gc_number', c.gc_number,
        'gc_barcode', c.gc_barcode,
        'qrcode', c.qrcode,
        'pack_number', c.pack_number,
        'nama_gc', c.nama_gc,
        'duration_minutes', c.duration_minutes,
        'background_image_url', c.background_image_url,
        'expired_date', c.expired_date,
        'validity_months', c.validity_months,
        'id_payment_buy', c.id_payment_buy,
        'activated_at', c.activated_at
      )
      ORDER BY c.gc_number ASC
    ),
    '[]'::jsonb
  )
  INTO v_rows
  FROM public.ot_pos_gc_compliment c
  WHERE c.uid = ANY(v_unique_uids);

  RETURN jsonb_build_object(
    'id_payment_buy', v_id_payment,
    'pack_number', v_pack,
    'buy_at', v_pos_buy_at,
    'original_buy_at', v_original_buy_at,
    'activated_at', v_activated_at,
    'validity_months', v_stored_validity_months,
    'validity_days', v_validity_days,
    'expired_date', v_expired_date,
    'activated_count', v_locked_count,
    'rows', v_rows
  );
END;
$$;

REVOKE ALL ON FUNCTION public.activate_pos_gc_compliments(UUID[], TEXT, INTEGER, TEXT, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.activate_pos_gc_compliments(UUID[], TEXT, INTEGER, TEXT, DATE) TO authenticated, service_role;

-- ----------------------------------------------------------------------------
-- 2. Align public.extend_pos_gc_expiry(...) to respect expired_date > buy_at + 120
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.extend_pos_gc_expiry(
  p_gc_uid UUID,
  p_extension_days INTEGER,
  p_notes TEXT,
  p_timezone TEXT DEFAULT 'Asia/Jakarta'
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_user_role INTEGER;
  v_user_name TEXT;
  v_clean_notes TEXT := TRIM(COALESCE(p_notes, ''));
  v_requested_tz TEXT := NULLIF(TRIM(COALESCE(p_timezone, '')), '');
  v_tz TEXT := 'Asia/Jakarta';
  v_today_user DATE;
  v_buy_date_user DATE;
  v_pos_expired_date DATE;
  v_days_since_expired INTEGER;
  v_allowance_days INTEGER;
  v_total_added_days INTEGER;
  v_old_expired_date DATE;
  v_new_expired_date DATE;
  v_new_buy_at TIMESTAMPTZ;
  v_original_buy_at TIMESTAMPTZ;

  v_gc RECORD;
  v_log RECORD;
BEGIN
  -- 1. Auth & Strict RBAC Check (ONLY Roles 5, 8, 13)
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
  END IF;

  SELECT
    user_role,
    COALESCE(NULLIF(TRIM(full_name), ''), NULLIF(TRIM(email), ''), v_uid::text)
  INTO v_user_role, v_user_name
  FROM public.users_profile
  WHERE uid = v_uid;

  IF v_user_role IS NULL OR v_user_role NOT IN (5, 8, 13) THEN
    RAISE EXCEPTION 'Akses ditolak. Hanya Role 5, 8, dan 13 yang berwenang menambah masa kadaluarsa GC.'
      USING ERRCODE = '42501';
  END IF;

  -- 2. Validate user timezone safely against PostgreSQL IANA timezone catalog
  IF v_requested_tz IS NOT NULL THEN
    SELECT name
    INTO v_tz
    FROM pg_catalog.pg_timezone_names
    WHERE name = v_requested_tz
    LIMIT 1;

    IF v_tz IS NULL THEN
      v_tz := 'Asia/Jakarta';
    END IF;
  END IF;

  v_today_user := (now() AT TIME ZONE v_tz)::date;

  -- 3. Input Validation
  IF p_gc_uid IS NULL THEN
    RAISE EXCEPTION 'UID Gift Certificate wajib diisi.' USING ERRCODE = '22023';
  END IF;

  IF p_extension_days IS NULL OR p_extension_days NOT IN (1, 7, 14, 21, 28) THEN
    RAISE EXCEPTION 'Pilihan perpanjangan tidak valid. Pilih 1 Hari, 1 Minggu, 2 Minggu, 3 Minggu, atau 4 Minggu.'
      USING ERRCODE = '22023';
  END IF;

  IF length(v_clean_notes) < 10 THEN
    RAISE EXCEPTION 'Catatan / keterangan wajib diisi minimal 10 karakter.'
      USING ERRCODE = '22023';
  END IF;

  -- 4. Row-level Lock & Business Guards
  SELECT
    uid,
    gc_number,
    buy_at,
    original_buy_at,
    expired_date,
    COALESCE(has_used, false) AS has_used,
    COALESCE(is_active, true) AS is_active
  INTO v_gc
  FROM public.ot_pos_gc_transaction
  WHERE uid = p_gc_uid
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Data Gift Certificate tidak ditemukan.' USING ERRCODE = 'P0002';
  END IF;

  IF v_gc.is_active = false THEN
    RAISE EXCEPTION 'GC berstatus Non-Aktif tidak dapat diperpanjang masa kadaluarsanya.'
      USING ERRCODE = '22023';
  END IF;

  IF v_gc.has_used = true THEN
    RAISE EXCEPTION 'GC yang sudah dipakai tidak dapat diperpanjang masa kadaluarsanya.'
      USING ERRCODE = '22023';
  END IF;

  -- 5. Strictly One-Time Extension Check
  IF EXISTS (SELECT 1 FROM public.ot_pos_gc_expiry_logs WHERE gc_uid = p_gc_uid) THEN
    RAISE EXCEPTION 'Masa kadaluarsa GC ini sudah pernah diperpanjang sebelumnya (maksimal 1 kali perpanjangan).'
      USING ERRCODE = '22023';
  END IF;

  -- 6. Option B Eligibility Check against authoritative expired_date (fallback buy_at + 120)
  IF v_gc.buy_at IS NULL AND v_gc.expired_date IS NULL THEN
    RAISE EXCEPTION 'Tanggal beli (buy_at) dan tanggal kadaluarsa tidak tersedia pada data GC ini sehingga masa berlaku tidak dapat dihitung.'
      USING ERRCODE = '22023';
  END IF;

  v_buy_date_user := CASE
    WHEN v_gc.buy_at IS NOT NULL THEN (v_gc.buy_at AT TIME ZONE v_tz)::date
    ELSE NULL
  END;
  v_pos_expired_date := COALESCE(v_gc.expired_date, v_buy_date_user + 120);
  v_days_since_expired := v_today_user - v_pos_expired_date;

  IF v_days_since_expired <= 0 THEN
    RAISE EXCEPTION 'GC masih berlaku hingga %. Perpanjangan hanya diizinkan untuk GC yang sudah kadaluarsa 1 hingga 30 hari.',
      to_char(v_pos_expired_date, 'DD/MM/YYYY')
      USING ERRCODE = '22023';
  END IF;

  IF v_days_since_expired > 30 THEN
    RAISE EXCEPTION 'Masa kadaluarsa GC sudah melewati batas maksimal 30 hari (% hari sejak %). Perpanjangan tidak diizinkan.',
      v_days_since_expired,
      to_char(v_pos_expired_date, 'DD/MM/YYYY')
      USING ERRCODE = '22023';
  END IF;

  -- 7. Duration Mapping (from today_user) + ZenSystem 120-Day Sync
  v_allowance_days := CASE WHEN p_extension_days = 1 THEN 1 ELSE 0 END;
  v_total_added_days := CASE WHEN p_extension_days = 1 THEN 2 ELSE p_extension_days END;
  v_old_expired_date := COALESCE(v_gc.expired_date, v_pos_expired_date);
  v_new_expired_date := v_today_user + v_total_added_days;

  v_new_buy_at := (((v_new_expired_date - 120)::text || ' 12:00:00+07:00')::timestamptz);
  v_original_buy_at := COALESCE(v_gc.original_buy_at, v_gc.buy_at);

  -- 8. Atomic Update + Audit Log Insert
  UPDATE public.ot_pos_gc_transaction
  SET
    original_buy_at = v_original_buy_at,
    buy_at = v_new_buy_at,
    expired_date = v_new_expired_date
  WHERE uid = p_gc_uid;

  INSERT INTO public.ot_pos_gc_expiry_logs (
    gc_uid,
    gc_number,
    extension_days,
    allowance_days,
    total_added_days,
    old_buy_at,
    new_buy_at,
    old_expired_date,
    new_expired_date,
    notes,
    extended_by,
    extended_by_name,
    extended_by_role
  )
  VALUES (
    p_gc_uid,
    v_gc.gc_number,
    p_extension_days,
    v_allowance_days,
    v_total_added_days,
    v_gc.buy_at,
    v_new_buy_at,
    v_old_expired_date,
    v_new_expired_date,
    v_clean_notes,
    v_uid,
    v_user_name,
    v_user_role
  )
  RETURNING * INTO v_log;

  RETURN jsonb_build_object(
    'uid', p_gc_uid,
    'gc_number', v_gc.gc_number,
    'buy_at', v_new_buy_at,
    'original_buy_at', v_original_buy_at,
    'expired_date', v_new_expired_date,
    'is_expired', false,
    'has_been_extended', true,
    'extension_log', jsonb_build_object(
      'id', v_log.id,
      'extension_days', v_log.extension_days,
      'allowance_days', v_log.allowance_days,
      'total_added_days', v_log.total_added_days,
      'old_buy_at', v_log.old_buy_at,
      'new_buy_at', v_log.new_buy_at,
      'old_expired_date', v_log.old_expired_date,
      'new_expired_date', v_log.new_expired_date,
      'notes', v_log.notes,
      'extended_by', v_log.extended_by,
      'extended_by_name', v_log.extended_by_name,
      'extended_by_role', v_log.extended_by_role,
      'created_at', v_log.created_at
    )
  );
END;
$$;

REVOKE ALL ON FUNCTION public.extend_pos_gc_expiry(UUID, INTEGER, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.extend_pos_gc_expiry(UUID, INTEGER, TEXT, TEXT) TO authenticated, service_role;

-- Reload PostgREST schema cache
NOTIFY pgrst, 'reload schema';
