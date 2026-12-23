-- ==============================================================================
-- Migration: Fix HTTP 409 Conflict (23505) on POS Booking Number Generation
-- Date: 2026-12-23
-- Root Cause:
--   `create_pos_booking` and `approve_and_post_booking_request` generated
--   `booking_number` (`BK.<OUTLET>.<YYMMDD>.<0001>`) using:
--     WHERE kode_outlet = v_user_outlet
--       AND booking_date = p_booking_date
--       AND booking_number LIKE v_prefix || '%'
--   When an existing booking was rescheduled via `update_pos_booking` to another
--   `booking_date`, its immutable `booking_number` retained the original date
--   prefix while `booking_date` changed. Subsequent inserts for the original
--   date excluded the rescheduled row from MAX(...), regenerating an existing
--   `booking_number` and violating `web_bookings_booking_number_key` (SQLSTATE
--   23505 -> PostgREST HTTP 409 Conflict).
--
-- Fix:
--   1. Add `text_pattern_ops` B-Tree indexes on `web_bookings(booking_number)`
--      and `web_booking_requests(request_number)` for O(log N) prefix lookup.
--   2. Introduce internal helper `public.next_web_booking_number(TEXT, DATE)`
--      that locks per (outlet, date prefix) and computes MAX suffix globally by
--      `booking_number` prefix (without filtering `booking_date`), with safe
--      numeric regex validation.
--   3. Update `create_pos_booking`, `approve_and_post_booking_request`,
--      `create_member_booking_request`, and `update_pos_booking` (plus defensive
--      `web_members` existence checks to prevent stale FK 23503 / HTTP 409).
-- ==============================================================================

-- 1. Prefix-search indexes (collation-independent O(log N) LIKE 'prefix%' scan)
CREATE INDEX IF NOT EXISTS idx_web_bookings_booking_number_pattern
    ON public.web_bookings (booking_number text_pattern_ops);

CREATE INDEX IF NOT EXISTS idx_web_booking_requests_request_number_pattern
    ON public.web_booking_requests (request_number text_pattern_ops);

-- 2. Internal concurrency-safe booking number generator (BK.<OUTLET>.<YYMMDD>.<0001>)
CREATE OR REPLACE FUNCTION public.next_web_booking_number(
    p_kode_outlet TEXT,
    p_booking_date DATE
)
RETURNS TEXT
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_outlet TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
    v_prefix TEXT;
    v_next_seq INTEGER;
BEGIN
    IF v_outlet IS NULL OR p_booking_date IS NULL THEN
        RAISE EXCEPTION 'Kode outlet dan tanggal booking wajib diisi untuk pembuatan nomor booking.'
            USING ERRCODE = '22023';
    END IF;

    PERFORM pg_advisory_xact_lock(
        hashtext('web_booking_' || v_outlet || '_' || to_char(p_booking_date, 'YYYYMMDD'))
    );

    v_prefix := 'BK.' || v_outlet || '.' || to_char(p_booking_date, 'YYMMDD') || '.';

    SELECT COALESCE(
        MAX(
            CASE
                WHEN substring(b.booking_number from length(v_prefix) + 1) ~ '^[0-9]+$'
                THEN substring(b.booking_number from length(v_prefix) + 1)::INTEGER
                ELSE NULL
            END
        ),
        0
    ) + 1
    INTO v_next_seq
    FROM public.web_bookings b
    WHERE b.booking_number LIKE v_prefix || '%'
      AND left(b.booking_number, length(v_prefix)) = v_prefix;

    RETURN v_prefix || lpad(v_next_seq::text, 4, '0');
END;
$$;

REVOKE ALL ON FUNCTION public.next_web_booking_number(TEXT, DATE) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.next_web_booking_number(TEXT, DATE) TO service_role;

-- 3. Fix RPC: create_pos_booking (STRICTLY Role 19 ONLY)
CREATE OR REPLACE FUNCTION public.create_pos_booking(
    p_booking_date DATE,
    p_booking_time TIME,
    p_contact_name TEXT,
    p_contact_phone_wa TEXT DEFAULT NULL,
    p_contact_member_id UUID DEFAULT NULL,
    p_notes TEXT DEFAULT NULL,
    p_guests JSONB DEFAULT '[]'::jsonb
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
    v_contact_name TEXT := NULLIF(TRIM(COALESCE(p_contact_name, '')), '');
    v_contact_phone TEXT := public.normalize_id_phone_wa(p_contact_phone_wa);
    v_contact_member_id UUID := p_contact_member_id;
    v_booking_number TEXT;
    v_booking_id UUID;
    v_guest JSONB;
    v_guest_idx INTEGER := 0;
    v_guest_name TEXT;
    v_guest_phone TEXT;
    v_guest_gender TEXT;
    v_guest_member_id UUID;
    v_service_type TEXT;
    v_expected_dept TEXT;
    v_therapist_kode TEXT;
    v_therapist_id TEXT;
    v_therapist_name TEXT;
    v_guest_notes TEXT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS DISTINCT FROM 19 THEN
        RAISE EXCEPTION 'Akses ditolak. Hanya Resepsionis Cabang (Role 19) yang dapat menambah booking.' USING ERRCODE = '42501';
    END IF;

    IF v_user_outlet IS NULL THEN
        RAISE EXCEPTION 'Kode outlet wajib terdaftar pada profil resepsionis Anda.' USING ERRCODE = '22023';
    END IF;

    IF p_booking_date IS NULL OR p_booking_time IS NULL THEN
        RAISE EXCEPTION 'Tanggal dan jam booking wajib diisi.' USING ERRCODE = '22023';
    END IF;

    IF v_contact_name IS NULL THEN
        RAISE EXCEPTION 'Nama pemesan utama wajib diisi.' USING ERRCODE = '22023';
    END IF;

    IF p_guests IS NULL OR jsonb_typeof(p_guests) <> 'array' OR jsonb_array_length(p_guests) < 1 OR jsonb_array_length(p_guests) > 50 THEN
        RAISE EXCEPTION 'Minimal 1 tamu dan maksimal 50 tamu dalam satu booking.' USING ERRCODE = '22023';
    END IF;

    -- Defensive FK guard: clear stale contact_member_id before fallback lookup
    IF v_contact_member_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM public.web_members m WHERE m.id = v_contact_member_id) THEN
            v_contact_member_id := NULL;
        END IF;
    END IF;

    -- Auto-resolve contact_member_id from phone if omitted
    IF v_contact_member_id IS NULL AND v_contact_phone IS NOT NULL THEN
        SELECT m.id INTO v_contact_member_id
        FROM public.web_members m
        WHERE m.active = true
          AND public.normalize_id_phone_wa(m.phone_wa) = v_contact_phone
        ORDER BY m.phone_otentication DESC, m.created_at ASC
        LIMIT 1;
    END IF;

    -- Concurrency-safe, reschedule-safe sequential booking_number
    v_booking_number := public.next_web_booking_number(v_user_outlet, p_booking_date);

    INSERT INTO public.web_bookings (
        booking_number,
        kode_outlet,
        booking_date,
        booking_time,
        contact_name,
        contact_phone_wa,
        contact_member_id,
        guest_count,
        source,
        status,
        notes,
        created_by,
        updated_by
    ) VALUES (
        v_booking_number,
        v_user_outlet,
        p_booking_date,
        p_booking_time,
        v_contact_name,
        v_contact_phone,
        v_contact_member_id,
        jsonb_array_length(p_guests),
        'WHMS',
        'CONFIRMED',
        NULLIF(TRIM(COALESCE(p_notes, '')), ''),
        v_uid,
        v_uid
    )
    RETURNING id INTO v_booking_id;

    FOR v_guest IN SELECT * FROM jsonb_array_elements(p_guests)
    LOOP
        v_guest_idx := v_guest_idx + 1;
        v_guest_name := NULLIF(TRIM(COALESCE(v_guest->>'guest_name', '')), '');
        IF v_guest_name IS NULL THEN
            RAISE EXCEPTION 'Nama tamu ke-% wajib diisi.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_guest_phone := public.normalize_id_phone_wa(v_guest->>'guest_phone_wa');
        v_guest_gender := NULLIF(UPPER(TRIM(COALESCE(v_guest->>'guest_gender', ''))), '');
        IF v_guest_gender IS NOT NULL AND v_guest_gender NOT IN ('L', 'P') THEN
            RAISE EXCEPTION 'Gender tamu ke-% harus L atau P.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_service_type := UPPER(TRIM(COALESCE(v_guest->>'service_type', '')));
        IF v_service_type = 'RF' THEN
            v_expected_dept := 'TR';
        ELSIF v_service_type = 'BM' THEN
            v_expected_dept := 'TB';
        ELSE
            RAISE EXCEPTION 'Jenis layanan tamu ke-% wajib RF atau BM.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_guest_member_id := NULLIF(TRIM(COALESCE(v_guest->>'member_id', '')), '')::UUID;
        IF v_guest_member_id IS NOT NULL THEN
            IF NOT EXISTS (SELECT 1 FROM public.web_members m WHERE m.id = v_guest_member_id) THEN
                v_guest_member_id := NULL;
            END IF;
        END IF;
        IF v_guest_member_id IS NULL AND v_guest_phone IS NOT NULL THEN
            SELECT m.id INTO v_guest_member_id
            FROM public.web_members m
            WHERE m.active = true
              AND public.normalize_id_phone_wa(m.phone_wa) = v_guest_phone
            ORDER BY m.phone_otentication DESC, m.created_at ASC
            LIMIT 1;
        END IF;

        v_therapist_kode := NULLIF(TRIM(COALESCE(v_guest->>'therapist_kodekaryawan', '')), '');
        v_therapist_id := NULL;
        v_therapist_name := NULL;

        IF v_therapist_kode IS NOT NULL THEN
            SELECT k.idkaryawan, k.namakaryawan
            INTO v_therapist_id, v_therapist_name
            FROM public.ot_hrd_karyawan_info k
            WHERE k.kodekaryawan = v_therapist_kode
              AND k.kode_outlet = v_user_outlet
              AND k.active = 'Y'
              AND k.departemen = v_expected_dept;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Terapis tamu ke-% tidak ditemukan atau tidak sesuai departemen % pada outlet %.', v_guest_idx, v_expected_dept, v_user_outlet USING ERRCODE = '22023';
            END IF;
        END IF;

        v_guest_notes := NULLIF(TRIM(COALESCE(v_guest->>'guest_notes', '')), '');

        INSERT INTO public.web_booking_guests (
            booking_id,
            guest_order,
            guest_name,
            guest_phone_wa,
            guest_gender,
            member_id,
            service_type,
            therapist_kodekaryawan,
            therapist_idkaryawan,
            therapist_name,
            guest_notes
        ) VALUES (
            v_booking_id,
            v_guest_idx,
            v_guest_name,
            v_guest_phone,
            v_guest_gender,
            v_guest_member_id,
            v_service_type,
            v_therapist_kode,
            v_therapist_id,
            v_therapist_name,
            v_guest_notes
        );
    END LOOP;

    RETURN jsonb_build_object(
        'success', true,
        'id', v_booking_id,
        'booking_number', v_booking_number
    );
END;
$$;

REVOKE ALL ON FUNCTION public.create_pos_booking(DATE, TIME, TEXT, TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_pos_booking(DATE, TIME, TEXT, TEXT, UUID, TEXT, JSONB) TO authenticated, service_role;

-- 4. Harden RPC: update_pos_booking (defensive web_members FK guard)
CREATE OR REPLACE FUNCTION public.update_pos_booking(
    p_booking_id UUID,
    p_booking_date DATE,
    p_booking_time TIME,
    p_contact_name TEXT,
    p_contact_phone_wa TEXT DEFAULT NULL,
    p_contact_member_id UUID DEFAULT NULL,
    p_notes TEXT DEFAULT NULL,
    p_guests JSONB DEFAULT '[]'::jsonb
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
    v_existing RECORD;
    v_contact_name TEXT := NULLIF(TRIM(COALESCE(p_contact_name, '')), '');
    v_contact_phone TEXT := public.normalize_id_phone_wa(p_contact_phone_wa);
    v_contact_member_id UUID := p_contact_member_id;
    v_guest JSONB;
    v_guest_idx INTEGER := 0;
    v_guest_name TEXT;
    v_guest_phone TEXT;
    v_guest_gender TEXT;
    v_guest_member_id UUID;
    v_service_type TEXT;
    v_expected_dept TEXT;
    v_therapist_kode TEXT;
    v_therapist_id TEXT;
    v_therapist_name TEXT;
    v_guest_notes TEXT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS DISTINCT FROM 19 THEN
        RAISE EXCEPTION 'Akses ditolak. Hanya Resepsionis Cabang (Role 19) yang dapat mengubah booking.' USING ERRCODE = '42501';
    END IF;

    IF v_user_outlet IS NULL THEN
        RAISE EXCEPTION 'Kode outlet wajib terdaftar pada profil resepsionis Anda.' USING ERRCODE = '22023';
    END IF;

    SELECT * INTO v_existing
    FROM public.web_bookings
    WHERE id = p_booking_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Data booking tidak ditemukan.' USING ERRCODE = 'P0002';
    END IF;

    IF v_existing.kode_outlet <> v_user_outlet THEN
        RAISE EXCEPTION 'Akses ditolak. Booking ini milik outlet lain (%).', v_existing.kode_outlet USING ERRCODE = '42501';
    END IF;

    IF v_existing.status IN ('COMPLETED', 'CANCELLED') THEN
        RAISE EXCEPTION 'Booking berstatus % tidak dapat diubah lagi.', v_existing.status USING ERRCODE = '22023';
    END IF;

    IF p_booking_date IS NULL OR p_booking_time IS NULL THEN
        RAISE EXCEPTION 'Tanggal dan jam booking wajib diisi.' USING ERRCODE = '22023';
    END IF;

    IF v_contact_name IS NULL THEN
        RAISE EXCEPTION 'Nama pemesan utama wajib diisi.' USING ERRCODE = '22023';
    END IF;

    IF p_guests IS NULL OR jsonb_typeof(p_guests) <> 'array' OR jsonb_array_length(p_guests) < 1 OR jsonb_array_length(p_guests) > 50 THEN
        RAISE EXCEPTION 'Minimal 1 tamu dan maksimal 50 tamu dalam satu booking.' USING ERRCODE = '22023';
    END IF;

    IF v_contact_member_id IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM public.web_members m WHERE m.id = v_contact_member_id) THEN
            v_contact_member_id := NULL;
        END IF;
    END IF;

    IF v_contact_member_id IS NULL AND v_contact_phone IS NOT NULL THEN
        SELECT m.id INTO v_contact_member_id
        FROM public.web_members m
        WHERE m.active = true
          AND public.normalize_id_phone_wa(m.phone_wa) = v_contact_phone
        ORDER BY m.phone_otentication DESC, m.created_at ASC
        LIMIT 1;
    END IF;

    UPDATE public.web_bookings
    SET
        booking_date = p_booking_date,
        booking_time = p_booking_time,
        contact_name = v_contact_name,
        contact_phone_wa = v_contact_phone,
        contact_member_id = v_contact_member_id,
        guest_count = jsonb_array_length(p_guests),
        notes = NULLIF(TRIM(COALESCE(p_notes, '')), ''),
        updated_by = v_uid,
        updated_at = now()
    WHERE id = p_booking_id;

    DELETE FROM public.web_booking_guests
    WHERE booking_id = p_booking_id;

    FOR v_guest IN SELECT * FROM jsonb_array_elements(p_guests)
    LOOP
        v_guest_idx := v_guest_idx + 1;
        v_guest_name := NULLIF(TRIM(COALESCE(v_guest->>'guest_name', '')), '');
        IF v_guest_name IS NULL THEN
            RAISE EXCEPTION 'Nama tamu ke-% wajib diisi.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_guest_phone := public.normalize_id_phone_wa(v_guest->>'guest_phone_wa');
        v_guest_gender := NULLIF(UPPER(TRIM(COALESCE(v_guest->>'guest_gender', ''))), '');
        IF v_guest_gender IS NOT NULL AND v_guest_gender NOT IN ('L', 'P') THEN
            RAISE EXCEPTION 'Gender tamu ke-% harus L atau P.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_service_type := UPPER(TRIM(COALESCE(v_guest->>'service_type', '')));
        IF v_service_type = 'RF' THEN
            v_expected_dept := 'TR';
        ELSIF v_service_type = 'BM' THEN
            v_expected_dept := 'TB';
        ELSE
            RAISE EXCEPTION 'Jenis layanan tamu ke-% wajib RF atau BM.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_guest_member_id := NULLIF(TRIM(COALESCE(v_guest->>'member_id', '')), '')::UUID;
        IF v_guest_member_id IS NOT NULL THEN
            IF NOT EXISTS (SELECT 1 FROM public.web_members m WHERE m.id = v_guest_member_id) THEN
                v_guest_member_id := NULL;
            END IF;
        END IF;
        IF v_guest_member_id IS NULL AND v_guest_phone IS NOT NULL THEN
            SELECT m.id INTO v_guest_member_id
            FROM public.web_members m
            WHERE m.active = true
              AND public.normalize_id_phone_wa(m.phone_wa) = v_guest_phone
            ORDER BY m.phone_otentication DESC, m.created_at ASC
            LIMIT 1;
        END IF;

        v_therapist_kode := NULLIF(TRIM(COALESCE(v_guest->>'therapist_kodekaryawan', '')), '');
        v_therapist_id := NULL;
        v_therapist_name := NULL;

        IF v_therapist_kode IS NOT NULL THEN
            SELECT k.idkaryawan, k.namakaryawan
            INTO v_therapist_id, v_therapist_name
            FROM public.ot_hrd_karyawan_info k
            WHERE k.kodekaryawan = v_therapist_kode
              AND k.kode_outlet = v_user_outlet
              AND k.active = 'Y'
              AND k.departemen = v_expected_dept;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Terapis tamu ke-% tidak ditemukan atau tidak sesuai departemen % pada outlet %.', v_guest_idx, v_expected_dept, v_user_outlet USING ERRCODE = '22023';
            END IF;
        END IF;

        v_guest_notes := NULLIF(TRIM(COALESCE(v_guest->>'guest_notes', '')), '');

        INSERT INTO public.web_booking_guests (
            booking_id,
            guest_order,
            guest_name,
            guest_phone_wa,
            guest_gender,
            member_id,
            service_type,
            therapist_kodekaryawan,
            therapist_idkaryawan,
            therapist_name,
            guest_notes
        ) VALUES (
            p_booking_id,
            v_guest_idx,
            v_guest_name,
            v_guest_phone,
            v_guest_gender,
            v_guest_member_id,
            v_service_type,
            v_therapist_kode,
            v_therapist_id,
            v_therapist_name,
            v_guest_notes
        );
    END LOOP;

    RETURN jsonb_build_object(
        'success', true,
        'id', p_booking_id,
        'booking_number', v_existing.booking_number
    );
END;
$$;

REVOKE ALL ON FUNCTION public.update_pos_booking(UUID, DATE, TIME, TEXT, TEXT, UUID, TEXT, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_pos_booking(UUID, DATE, TIME, TEXT, TEXT, UUID, TEXT, JSONB) TO authenticated, service_role;

-- 5. Fix RPC: approve_and_post_booking_request (STRICTLY Role 19 ONLY)
CREATE OR REPLACE FUNCTION public.approve_and_post_booking_request(
    p_request_id UUID,
    p_booking_date DATE,
    p_booking_time TIME,
    p_contact_name TEXT,
    p_contact_phone_wa TEXT DEFAULT NULL,
    p_notes TEXT DEFAULT NULL,
    p_guests JSONB DEFAULT '[]'::jsonb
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
    v_req RECORD;
    v_contact_name TEXT := NULLIF(TRIM(COALESCE(p_contact_name, '')), '');
    v_contact_phone TEXT;
    v_booking_number TEXT;
    v_booking_id UUID;
    v_guest JSONB;
    v_guest_idx INTEGER := 0;
    v_guest_name TEXT;
    v_guest_phone TEXT;
    v_guest_gender TEXT;
    v_guest_member_id UUID;
    v_service_type TEXT;
    v_expected_dept TEXT;
    v_therapist_kode TEXT;
    v_therapist_id TEXT;
    v_therapist_name TEXT;
    v_guest_notes TEXT;
    v_confirm_msg TEXT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS DISTINCT FROM 19 THEN
        RAISE EXCEPTION 'Akses ditolak. Hanya Resepsionis Cabang (Role 19) yang dapat menyetujui dan memposting booking.' USING ERRCODE = '42501';
    END IF;

    IF v_user_outlet IS NULL THEN
        RAISE EXCEPTION 'Kode outlet wajib terdaftar pada profil resepsionis Anda.' USING ERRCODE = '22023';
    END IF;

    SELECT *
    INTO v_req
    FROM public.web_booking_requests
    WHERE id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Permintaan booking tidak ditemukan.' USING ERRCODE = 'P0002';
    END IF;

    IF v_req.kode_outlet <> v_user_outlet THEN
        RAISE EXCEPTION 'Akses ditolak. Permintaan ini milik outlet lain (%).', v_req.kode_outlet USING ERRCODE = '42501';
    END IF;

    IF v_req.status NOT IN ('PENDING_CONFIRMATION', 'IN_DISCUSSION') OR v_req.posted_booking_id IS NOT NULL THEN
        RAISE EXCEPTION 'Permintaan ini sudah diproses (status: %).', v_req.status USING ERRCODE = '22023';
    END IF;

    IF p_booking_date IS NULL OR p_booking_time IS NULL THEN
        RAISE EXCEPTION 'Tanggal dan jam booking wajib diisi.' USING ERRCODE = '22023';
    END IF;

    v_contact_name := COALESCE(v_contact_name, v_req.contact_name);
    v_contact_phone := COALESCE(public.normalize_id_phone_wa(p_contact_phone_wa), v_req.contact_phone_wa);

    IF p_guests IS NULL OR jsonb_typeof(p_guests) <> 'array' OR jsonb_array_length(p_guests) < 1 OR jsonb_array_length(p_guests) > 50 THEN
        RAISE EXCEPTION 'Minimal 1 tamu dan maksimal 50 tamu dalam satu booking.' USING ERRCODE = '22023';
    END IF;

    -- Concurrency-safe, reschedule-safe sequential booking_number
    v_booking_number := public.next_web_booking_number(v_user_outlet, p_booking_date);

    INSERT INTO public.web_bookings (
        booking_number,
        kode_outlet,
        booking_date,
        booking_time,
        contact_name,
        contact_phone_wa,
        contact_member_id,
        guest_count,
        source,
        status,
        notes,
        created_by,
        updated_by
    ) VALUES (
        v_booking_number,
        v_user_outlet,
        p_booking_date,
        p_booking_time,
        v_contact_name,
        v_contact_phone,
        v_req.member_id,
        jsonb_array_length(p_guests),
        'MEMBERS_APP',
        'CONFIRMED',
        NULLIF(TRIM(COALESCE(p_notes, '')), ''),
        v_uid,
        v_uid
    )
    RETURNING id INTO v_booking_id;

    FOR v_guest IN SELECT * FROM jsonb_array_elements(p_guests)
    LOOP
        v_guest_idx := v_guest_idx + 1;
        v_guest_name := NULLIF(TRIM(COALESCE(v_guest->>'guest_name', '')), '');
        IF v_guest_name IS NULL THEN
            RAISE EXCEPTION 'Nama tamu ke-% wajib diisi.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_guest_phone := public.normalize_id_phone_wa(v_guest->>'guest_phone_wa');
        v_guest_gender := NULLIF(UPPER(TRIM(COALESCE(v_guest->>'guest_gender', ''))), '');
        IF v_guest_gender IS NOT NULL AND v_guest_gender NOT IN ('L', 'P') THEN
            RAISE EXCEPTION 'Gender tamu ke-% harus L atau P.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_service_type := UPPER(TRIM(COALESCE(v_guest->>'service_type', '')));
        IF v_service_type = 'RF' THEN
            v_expected_dept := 'TR';
        ELSIF v_service_type = 'BM' THEN
            v_expected_dept := 'TB';
        ELSE
            RAISE EXCEPTION 'Jenis layanan tamu ke-% wajib RF atau BM.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_guest_member_id := NULL;
        IF NULLIF(TRIM(COALESCE(v_guest->>'member_id', '')), '') IS NOT NULL THEN
            v_guest_member_id := NULLIF(TRIM(v_guest->>'member_id'), '')::UUID;
            IF NOT EXISTS (SELECT 1 FROM public.web_members m WHERE m.id = v_guest_member_id) THEN
                v_guest_member_id := NULL;
            END IF;
        ELSIF v_guest_idx = 1 THEN
            v_guest_member_id := v_req.member_id;
        END IF;

        v_therapist_kode := NULLIF(TRIM(COALESCE(v_guest->>'therapist_kodekaryawan', '')), '');
        v_therapist_id := NULL;
        v_therapist_name := NULL;

        IF v_therapist_kode IS NOT NULL THEN
            SELECT k.idkaryawan, k.namakaryawan
            INTO v_therapist_id, v_therapist_name
            FROM public.ot_hrd_karyawan_info k
            WHERE k.kodekaryawan = v_therapist_kode
              AND k.kode_outlet = v_user_outlet
              AND k.active = 'Y'
              AND k.departemen = v_expected_dept;

            IF NOT FOUND THEN
                RAISE EXCEPTION 'Terapis tamu ke-% tidak ditemukan atau tidak sesuai departemen % pada outlet %.', v_guest_idx, v_expected_dept, v_user_outlet USING ERRCODE = '22023';
            END IF;
        END IF;

        v_guest_notes := NULLIF(TRIM(COALESCE(v_guest->>'guest_notes', '')), '');

        INSERT INTO public.web_booking_guests (
            booking_id,
            guest_order,
            guest_name,
            guest_phone_wa,
            guest_gender,
            member_id,
            service_type,
            therapist_kodekaryawan,
            therapist_idkaryawan,
            therapist_name,
            guest_notes
        ) VALUES (
            v_booking_id,
            v_guest_idx,
            v_guest_name,
            v_guest_phone,
            v_guest_gender,
            v_guest_member_id,
            v_service_type,
            v_therapist_kode,
            v_therapist_id,
            v_therapist_name,
            v_guest_notes
        );
    END LOOP;

    UPDATE public.web_booking_requests
    SET status = 'APPROVED',
        posted_booking_id = v_booking_id,
        posted_booking_number = v_booking_number,
        reviewed_by = v_uid,
        reviewed_at = now(),
        updated_at = now()
    WHERE id = p_request_id;

    IF v_req.chat_room_id IS NOT NULL THEN
        v_confirm_msg := format(
            E'Reservasi Anda telah DIKONFIRMASI oleh Resepsionis.\nNomor Booking: %s\nTanggal & Jam: %s pukul %s WIB\nJumlah Tamu: %s orang\nSilakan tunjukkan Nomor Booking atau Kartu Member QR Anda saat kedatangan.',
            v_booking_number,
            to_char(p_booking_date, 'DD Mon YYYY'),
            to_char(p_booking_time, 'HH24:MI'),
            v_guest_idx
        );

        INSERT INTO public.web_chat_messages (
            room_id,
            sender_type,
            sender_name,
            message_text,
            metadata
        ) VALUES (
            v_req.chat_room_id,
            'BOT',
            'Zen Assistant',
            v_confirm_msg,
            jsonb_build_object(
                'type', 'BOOKING_APPROVED',
                'request_id', v_req.id,
                'request_number', v_req.request_number,
                'booking_id', v_booking_id,
                'booking_number', v_booking_number
            )
        );

        UPDATE public.web_chat_rooms
        SET unread_by_member = true,
            unread_by_outlet = false,
            status = 'ACTIVE',
            updated_at = now()
        WHERE id = v_req.chat_room_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'request_id', p_request_id,
        'request_number', v_req.request_number,
        'booking_id', v_booking_id,
        'booking_number', v_booking_number
    );
END;
$$;

REVOKE ALL ON FUNCTION public.approve_and_post_booking_request(UUID, DATE, TIME, TEXT, TEXT, TEXT, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_and_post_booking_request(UUID, DATE, TIME, TEXT, TEXT, TEXT, JSONB) TO authenticated, service_role;

-- 6. Harden RPC: create_member_booking_request (prevent future REQ.* date-shift collision)
CREATE OR REPLACE FUNCTION public.create_member_booking_request(
    p_kode_outlet TEXT,
    p_requested_date DATE,
    p_requested_time TIME,
    p_notes TEXT DEFAULT NULL,
    p_guests JSONB DEFAULT '[]'::jsonb
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_member RECORD;
    v_outlet RECORD;
    v_today_wib DATE := (now() AT TIME ZONE 'Asia/Jakarta')::date;
    v_kode_outlet TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
    v_active_count INTEGER := 0;
    v_prefix TEXT;
    v_next_seq INTEGER;
    v_request_number TEXT;
    v_request_id UUID;
    v_chat_room_id UUID;
    v_guest JSONB;
    v_guest_idx INTEGER := 0;
    v_guest_name TEXT;
    v_guest_gender TEXT;
    v_service_type TEXT;
    v_pref_tr_gender TEXT;
    v_guest_notes TEXT;
    v_guests_clean JSONB := '[]'::jsonb;
    v_summary_lines TEXT := '';
    v_member_msg TEXT;
    v_bot_msg TEXT;
    v_notes_clean TEXT := NULLIF(TRIM(COALESCE(p_notes, '')), '');
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
    END IF;

    SELECT *
    INTO v_member
    FROM public.web_members
    WHERE auth_user_id = v_uid
      AND active = true
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Member profile not found.' USING ERRCODE = 'P0002';
    END IF;

    IF NOT COALESCE(v_member.phone_otentication, false) OR NULLIF(TRIM(COALESCE(v_member.phone_wa, '')), '') IS NULL THEN
        RAISE EXCEPTION 'WhatsApp number must be verified before submitting a booking request.' USING ERRCODE = '42501';
    END IF;

    IF v_kode_outlet IS NULL THEN
        RAISE EXCEPTION 'Branch outlet is required.' USING ERRCODE = '22023';
    END IF;

    SELECT kode_outlet, name_outlet, city
    INTO v_outlet
    FROM public.master_outlet
    WHERE kode_outlet = v_kode_outlet
      AND active = true
    LIMIT 1;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Selected outlet is not active or not found.' USING ERRCODE = '22023';
    END IF;

    IF p_requested_date IS NULL OR p_requested_time IS NULL THEN
        RAISE EXCEPTION 'Requested date and time are required.' USING ERRCODE = '22023';
    END IF;

    IF p_requested_date < v_today_wib OR p_requested_date > (v_today_wib + 60) THEN
        RAISE EXCEPTION 'Requested date must be between today and 60 days ahead.' USING ERRCODE = '22023';
    END IF;

    SELECT COUNT(*)::int
    INTO v_active_count
    FROM public.web_booking_requests
    WHERE auth_user_id = v_uid
      AND status IN ('PENDING_CONFIRMATION', 'IN_DISCUSSION');

    IF v_active_count >= 3 THEN
        RAISE EXCEPTION 'Maximum 3 active booking requests allowed at the same time.' USING ERRCODE = '22023';
    END IF;

    IF p_guests IS NULL OR jsonb_typeof(p_guests) <> 'array' OR jsonb_array_length(p_guests) < 1 OR jsonb_array_length(p_guests) > 20 THEN
        RAISE EXCEPTION 'Between 1 and 20 guests are required per booking request.' USING ERRCODE = '22023';
    END IF;

    FOR v_guest IN SELECT * FROM jsonb_array_elements(p_guests)
    LOOP
        v_guest_idx := v_guest_idx + 1;
        v_guest_name := NULLIF(TRIM(COALESCE(v_guest->>'guest_name', '')), '');
        IF v_guest_name IS NULL THEN
            RAISE EXCEPTION 'Guest #% name is required.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_guest_gender := NULLIF(UPPER(TRIM(COALESCE(v_guest->>'guest_gender', ''))), '');
        IF v_guest_gender IS NOT NULL AND v_guest_gender NOT IN ('L', 'P') THEN
            RAISE EXCEPTION 'Guest #% gender must be L or P.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_service_type := UPPER(TRIM(COALESCE(v_guest->>'service_type', '')));
        IF v_service_type NOT IN ('RF', 'BM') THEN
            RAISE EXCEPTION 'Guest #% service type must be RF or BM.', v_guest_idx USING ERRCODE = '22023';
        END IF;

        v_pref_tr_gender := LOWER(TRIM(COALESCE(v_guest->>'preferred_therapist_gender', 'any')));
        IF v_pref_tr_gender NOT IN ('any', 'male', 'female') THEN
            v_pref_tr_gender := 'any';
        END IF;

        v_guest_notes := NULLIF(TRIM(COALESCE(v_guest->>'guest_notes', '')), '');

        v_guests_clean := v_guests_clean || jsonb_build_array(
            jsonb_build_object(
                'guest_order', v_guest_idx,
                'guest_name', v_guest_name,
                'guest_gender', v_guest_gender,
                'service_type', v_service_type,
                'preferred_therapist_gender', v_pref_tr_gender,
                'guest_notes', v_guest_notes
            )
        );

        v_summary_lines := v_summary_lines || format(
            E'\n%s. %s (%s%s)',
            v_guest_idx,
            v_guest_name,
            CASE WHEN v_service_type = 'RF' THEN 'Foot Reflexology' ELSE 'Body Massage' END,
            CASE WHEN v_guest_gender IS NOT NULL THEN ', ' || v_guest_gender ELSE '' END
        );
    END LOOP;

    -- Concurrency-safe sequential request_number: REQ.<OUTLET>.<YYMMDD>.<0001>
    PERFORM pg_advisory_xact_lock(hashtext('web_booking_req_' || v_kode_outlet || '_' || to_char(p_requested_date, 'YYYYMMDD')));
    v_prefix := 'REQ.' || v_kode_outlet || '.' || to_char(p_requested_date, 'YYMMDD') || '.';

    SELECT COALESCE(
        MAX(
            CASE
                WHEN substring(r.request_number from length(v_prefix) + 1) ~ '^[0-9]+$'
                THEN substring(r.request_number from length(v_prefix) + 1)::INTEGER
                ELSE NULL
            END
        ),
        0
    ) + 1
    INTO v_next_seq
    FROM public.web_booking_requests r
    WHERE r.request_number LIKE v_prefix || '%'
      AND left(r.request_number, length(v_prefix)) = v_prefix;

    v_request_number := v_prefix || lpad(v_next_seq::text, 4, '0');

    -- Create dedicated RESERVASI chat room for this booking request
    INSERT INTO public.web_chat_rooms (
        member_id,
        auth_user_id,
        member_name,
        member_phone,
        kode_outlet,
        category,
        status,
        unread_by_outlet,
        unread_by_admin,
        unread_by_member
    ) VALUES (
        v_member.id,
        v_uid,
        v_member.full_name,
        v_member.phone_wa,
        v_kode_outlet,
        'RESERVASI',
        'WAITING_STAFF',
        true,
        false,
        false
    )
    RETURNING id INTO v_chat_room_id;

    -- Create pre-confirmation booking request
    INSERT INTO public.web_booking_requests (
        request_number,
        kode_outlet,
        member_id,
        auth_user_id,
        contact_name,
        contact_phone_wa,
        requested_date,
        requested_time,
        guest_count,
        guests_payload,
        wellness_snapshot,
        notes,
        chat_room_id,
        status
    ) VALUES (
        v_request_number,
        v_kode_outlet,
        v_member.id,
        v_uid,
        v_member.full_name,
        v_member.phone_wa,
        p_requested_date,
        p_requested_time,
        v_guest_idx,
        v_guests_clean,
        COALESCE(v_member.wellness_notes, '{}'::jsonb),
        v_notes_clean,
        v_chat_room_id,
        'PENDING_CONFIRMATION'
    )
    RETURNING id INTO v_request_id;

    -- Insert initial member booking request message
    v_member_msg := format(
        E'[Permintaan Booking %s]\nCabang: %s\nTanggal & Jam: %s pukul %s WIB\nJumlah Tamu: %s orang%s%s',
        v_request_number,
        v_outlet.name_outlet,
        to_char(p_requested_date, 'DD Mon YYYY'),
        to_char(p_requested_time, 'HH24:MI'),
        v_guest_idx,
        v_summary_lines,
        CASE WHEN v_notes_clean IS NOT NULL THEN E'\nCatatan: ' || v_notes_clean ELSE '' END
    );

    INSERT INTO public.web_chat_messages (
        room_id,
        sender_type,
        sender_name,
        sender_id,
        message_text,
        metadata
    ) VALUES (
        v_chat_room_id,
        'MEMBER',
        v_member.full_name,
        v_uid,
        v_member_msg,
        jsonb_build_object(
            'type', 'BOOKING_REQUEST',
            'request_id', v_request_id,
            'request_number', v_request_number
        )
    );

    -- Insert automatic assistant acknowledgement
    v_bot_msg := format(
        'Permintaan booking %s untuk %s telah dikirim ke Resepsionis cabang. Silakan gunakan ruang chat ini untuk konfirmasi ketersediaan jadwal bersama resepsionis kami.',
        v_request_number,
        v_outlet.name_outlet
    );

    INSERT INTO public.web_chat_messages (
        room_id,
        sender_type,
        sender_name,
        message_text,
        metadata
    ) VALUES (
        v_chat_room_id,
        'BOT',
        'Zen Assistant',
        v_bot_msg,
        jsonb_build_object(
            'type', 'BOOKING_REQUEST_ACK',
            'request_id', v_request_id,
            'request_number', v_request_number
        )
    );

    -- Ensure chat room remains flagged for outlet staff and desktop tmrWebChat alert
    UPDATE public.web_chat_rooms
    SET status = 'WAITING_STAFF',
        unread_by_outlet = true,
        unread_by_member = false,
        last_message = v_member_msg,
        last_message_at = now(),
        updated_at = now()
    WHERE id = v_chat_room_id;

    RETURN jsonb_build_object(
        'success', true,
        'id', v_request_id,
        'request_number', v_request_number,
        'chat_room_id', v_chat_room_id,
        'status', 'PENDING_CONFIRMATION'
    );
END;
$$;

REVOKE ALL ON FUNCTION public.create_member_booking_request(TEXT, DATE, TIME, TEXT, JSONB) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_member_booking_request(TEXT, DATE, TIME, TEXT, JSONB) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
