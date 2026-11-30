-- ============================================================================
-- Migration: Enforce Max 120 Days Custom Expiry Date on GC Compliment Activation
-- Date: 2026-11-30
-- Author: Zen Family Spa Architect
-- Description:
--   Restricts custom p_expired_date in public.activate_pos_gc_compliments(...)
--   to strictly [today_user + 1 .. today_user + 120] so every activated GC
--   always remains 100% compatible with ZenSystem Desktop's 120-day rule
--   (buy_at = expired_date - 120 days @ 12:00 WIB) with zero Delphi changes.
-- ============================================================================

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

    IF p_expired_date > (v_today_user + 120) THEN
      RAISE EXCEPTION 'Tanggal kadaluarsa maksimal 120 hari dari hari ini (%).',
        to_char(v_today_user + 120, 'DD/MM/YYYY')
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

  -- Always sync buy_at to (expired_date - 120 days) at 12:00:00+07:00
  -- so ZenSystem Desktop's 120-day redemption check matches the chosen expiry.
  v_pos_buy_at := (((v_expired_date - 120)::text || ' 12:00:00+07:00')::timestamptz);
  v_original_buy_at := CASE WHEN v_validity_days <> 120 THEN v_activated_at ELSE NULL END;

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

-- Reload PostgREST schema cache
NOTIFY pgrst, 'reload schema';
