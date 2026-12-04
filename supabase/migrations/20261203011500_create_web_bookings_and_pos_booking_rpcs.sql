-- ==============================================================================
-- Migration: Create web_bookings, web_booking_guests, and POS Booking RPCs
-- Date: 2026-12-03
-- Description:
--   1. Creates `public.normalize_id_phone_wa(TEXT)` helper for consistent
--      WhatsApp lookup across 08.../628.../+628... formats.
--   2. Creates `public.web_bookings` and `public.web_booking_guests` tables
--      with strict `web_*****` namespace isolation and RLS blocking direct
--      anon/authenticated writes.
--   3. Creates SECURITY DEFINER RPCs for WHMS `POS > Booking`:
--      - View Roles: (5, 6, 8, 11, 13, 14, 15, 16, 19, 20)
--      - Outlet-Locked Roles: (6, 11, 14, 15, 19)
--      - Write / Input / Edit / Assign / Status Roles: STRICTLY Role 19 ONLY
--        (Roles 5, 6, 8, 11, 13, 14, 15, 16, 20 are Read-Only).
--   4. Creates lightweight `public.get_desktop_booking_notifications(TEXT)` RPC
--      for ZenSystem Desktop (`FPosTransMain.pas` tmrRefresh) polling.
-- ==============================================================================

-- 1. Phone normalization helper
CREATE OR REPLACE FUNCTION public.normalize_id_phone_wa(p_raw TEXT)
RETURNS TEXT
LANGUAGE plpgsql
IMMUTABLE
AS $$
DECLARE
    v_digits TEXT;
BEGIN
    IF p_raw IS NULL THEN
        RETURN NULL;
    END IF;

    v_digits := regexp_replace(p_raw, '\D', '', 'g');
    IF v_digits = '' THEN
        RETURN NULL;
    END IF;

    IF left(v_digits, 2) = '62' THEN
        v_digits := '0' || substr(v_digits, 3);
    ELSIF left(v_digits, 1) = '8' THEN
        v_digits := '0' || v_digits;
    END IF;

    RETURN NULLIF(v_digits, '');
END;
$$;

-- 2. Header table: public.web_bookings
CREATE TABLE IF NOT EXISTS public.web_bookings (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_number TEXT NOT NULL UNIQUE,
    kode_outlet TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet),
    booking_date DATE NOT NULL,
    booking_time TIME NOT NULL,
    contact_name TEXT NOT NULL,
    contact_phone_wa TEXT,
    contact_member_id UUID REFERENCES public.web_members(id) ON DELETE SET NULL,
    guest_count INTEGER NOT NULL DEFAULT 1 CHECK (guest_count >= 1 AND guest_count <= 50),
    source TEXT NOT NULL DEFAULT 'WHMS' CHECK (source IN ('WHMS', 'MEMBERS_APP', 'WEBSITE')),
    status TEXT NOT NULL DEFAULT 'CONFIRMED' CHECK (
        status IN ('PENDING_APPROVAL', 'CONFIRMED', 'CHECKED_IN', 'COMPLETED', 'CANCELLED', 'NO_SHOW')
    ),
    notes TEXT,
    created_by UUID REFERENCES auth.users(id) ON DELETE SET NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_by UUID REFERENCES auth.users(id) ON DELETE SET NULL,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 3. Detail table: public.web_booking_guests (multi-guest per booking)
CREATE TABLE IF NOT EXISTS public.web_booking_guests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_id UUID NOT NULL REFERENCES public.web_bookings(id) ON DELETE CASCADE,
    guest_order SMALLINT NOT NULL DEFAULT 1,
    guest_name TEXT NOT NULL,
    guest_phone_wa TEXT,
    guest_gender TEXT CHECK (guest_gender IS NULL OR guest_gender IN ('L', 'P')),
    member_id UUID REFERENCES public.web_members(id) ON DELETE SET NULL,
    service_type TEXT NOT NULL CHECK (service_type IN ('RF', 'BM')),
    therapist_kodekaryawan TEXT REFERENCES public.ot_hrd_karyawan_info(kodekaryawan) ON DELETE SET NULL,
    therapist_idkaryawan TEXT,
    therapist_name TEXT,
    guest_notes TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 4. Indexes
CREATE INDEX IF NOT EXISTS idx_web_bookings_outlet_date_time
    ON public.web_bookings (kode_outlet, booking_date, booking_time ASC);

CREATE INDEX IF NOT EXISTS idx_web_bookings_desktop_alerts
    ON public.web_bookings (kode_outlet, booking_date, created_at DESC)
    WHERE status IN ('PENDING_APPROVAL', 'CONFIRMED');

CREATE INDEX IF NOT EXISTS idx_web_bookings_contact_phone
    ON public.web_bookings (contact_phone_wa);

CREATE INDEX IF NOT EXISTS idx_web_booking_guests_booking_id
    ON public.web_booking_guests (booking_id, guest_order ASC);

CREATE INDEX IF NOT EXISTS idx_web_booking_guests_therapist
    ON public.web_booking_guests (therapist_kodekaryawan)
    WHERE therapist_kodekaryawan IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_ot_hrd_karyawan_outlet_dept_active
    ON public.ot_hrd_karyawan_info (kode_outlet, departemen, active);

-- 5. Strict table RLS & grants (all client access goes through SECURITY DEFINER RPCs)
ALTER TABLE public.web_bookings ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.web_booking_guests ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.web_bookings, public.web_booking_guests FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.web_bookings, public.web_booking_guests TO service_role;

-- 6. RPC: Search web_members by WhatsApp number
CREATE OR REPLACE FUNCTION public.search_pos_booking_member_by_wa(p_phone_wa TEXT)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_user_role INTEGER;
    v_norm TEXT;
    v_member RECORD;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role INTO v_user_role
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 19, 20) THEN
        RAISE EXCEPTION 'Akses ditolak. Role Anda tidak berwenang mengakses pencarian member Booking.' USING ERRCODE = '42501';
    END IF;

    v_norm := public.normalize_id_phone_wa(p_phone_wa);
    IF v_norm IS NULL OR length(v_norm) < 6 THEN
        RETURN jsonb_build_object(
            'found', false,
            'normalized_phone', v_norm,
            'member', NULL
        );
    END IF;

    SELECT
        m.id,
        m.member_code,
        m.full_name,
        m.phone_wa,
        m.phone_otentication,
        m.email,
        m.gender,
        m.wellness_notes,
        m.send_bill_wa,
        m.send_bill_email
    INTO v_member
    FROM public.web_members m
    WHERE m.active = true
      AND public.normalize_id_phone_wa(m.phone_wa) = v_norm
    ORDER BY m.phone_otentication DESC, m.created_at ASC
    LIMIT 1;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'found', false,
            'normalized_phone', v_norm,
            'member', NULL
        );
    END IF;

    RETURN jsonb_build_object(
        'found', true,
        'normalized_phone', v_norm,
        'member', jsonb_build_object(
            'id', v_member.id,
            'member_code', v_member.member_code,
            'full_name', v_member.full_name,
            'phone_wa', v_member.phone_wa,
            'phone_otentication', COALESCE(v_member.phone_otentication, false),
            'email', v_member.email,
            'gender', v_member.gender,
            'wellness_notes', COALESCE(v_member.wellness_notes, '{}'::jsonb),
            'send_bill_wa', COALESCE(v_member.send_bill_wa, true),
            'send_bill_email', COALESCE(v_member.send_bill_email, true)
        )
    );
END;
$$;

REVOKE ALL ON FUNCTION public.search_pos_booking_member_by_wa(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_pos_booking_member_by_wa(TEXT) TO authenticated, service_role;

-- 7. RPC: Fast therapist search by idkaryawan or namakaryawan (no attendance check)
CREATE OR REPLACE FUNCTION public.search_pos_booking_therapists(
    p_kode_outlet TEXT,
    p_service_type TEXT,
    p_query TEXT DEFAULT ''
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
    v_target_outlet TEXT;
    v_service TEXT := UPPER(TRIM(COALESCE(p_service_type, '')));
    v_dept TEXT;
    v_q TEXT := TRIM(COALESCE(p_query, ''));
    v_results JSONB := '[]'::jsonb;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 19, 20) THEN
        RAISE EXCEPTION 'Akses ditolak. Role Anda tidak berwenang mengakses data terapis Booking.' USING ERRCODE = '42501';
    END IF;

    IF v_user_role IN (6, 11, 14, 15, 19) THEN
        IF v_user_outlet IS NULL THEN
            RAISE EXCEPTION 'Kode outlet wajib terdaftar pada profil pengguna Anda.' USING ERRCODE = '22023';
        END IF;
        v_target_outlet := v_user_outlet;
    ELSE
        v_target_outlet := COALESCE(NULLIF(TRIM(p_kode_outlet), ''), '101');
    END IF;

    IF v_service = 'RF' THEN
        v_dept := 'TR';
    ELSIF v_service = 'BM' THEN
        v_dept := 'TB';
    ELSE
        RAISE EXCEPTION 'Jenis layanan wajib RF atau BM.' USING ERRCODE = '22023';
    END IF;

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb)
    INTO v_results
    FROM (
        SELECT jsonb_build_object(
            'kodekaryawan', k.kodekaryawan,
            'idkaryawan', k.idkaryawan,
            'namakaryawan', k.namakaryawan,
            'departemen', k.departemen,
            'foto_url', k.foto_url,
            'primary_kodekaryawan', k.primary_kodekaryawan
        ) AS row_obj
        FROM public.ot_hrd_karyawan_info k
        WHERE k.kode_outlet = v_target_outlet
          AND k.active = 'Y'
          AND k.departemen = v_dept
          AND (
              v_q = ''
              OR k.idkaryawan ILIKE '%' || v_q || '%'
              OR k.namakaryawan ILIKE '%' || v_q || '%'
          )
        ORDER BY k.idkaryawan ASC NULLS LAST, k.namakaryawan ASC
        LIMIT 30
    ) sub;

    RETURN v_results;
END;
$$;

REVOKE ALL ON FUNCTION public.search_pos_booking_therapists(TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.search_pos_booking_therapists(TEXT, TEXT, TEXT) TO authenticated, service_role;

-- 8. RPC: List POS bookings for selected outlet & date (default today WIB)
CREATE OR REPLACE FUNCTION public.get_pos_bookings(
    p_kode_outlet TEXT DEFAULT NULL,
    p_booking_date DATE DEFAULT NULL,
    p_status TEXT DEFAULT NULL,
    p_search TEXT DEFAULT NULL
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
    v_status_filter TEXT := NULLIF(UPPER(TRIM(COALESCE(p_status, ''))), '');
    v_search TEXT := NULLIF(TRIM(COALESCE(p_search, '')), '');

    v_bookings JSONB := '[]'::jsonb;
    v_total_bookings INTEGER := 0;
    v_total_guests INTEGER := 0;
    v_rf_guests INTEGER := 0;
    v_bm_guests INTEGER := 0;
    v_unassigned_guests INTEGER := 0;
    v_confirmed_count INTEGER := 0;
    v_checked_in_count INTEGER := 0;
    v_pending_count INTEGER := 0;
    v_cancelled_count INTEGER := 0;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 19, 20) THEN
        RAISE EXCEPTION 'Akses ditolak. Role Anda tidak berwenang membuka menu Booking.' USING ERRCODE = '42501';
    END IF;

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

    v_target_date := COALESCE(p_booking_date, v_today_wib);

    SELECT mo.name_outlet
    INTO v_name_outlet
    FROM public.master_outlet mo
    WHERE mo.kode_outlet = v_target_outlet;

    WITH filtered_bookings AS (
        SELECT
            b.*,
            cm.member_code AS contact_member_code,
            cm.phone_otentication AS contact_member_verified,
            cm.wellness_notes AS contact_wellness_notes,
            COALESCE(NULLIF(TRIM(up.full_name), ''), up.email) AS created_by_name
        FROM public.web_bookings b
        LEFT JOIN public.web_members cm ON cm.id = b.contact_member_id
        LEFT JOIN public.users_profile up ON up.uid = b.created_by
        WHERE b.kode_outlet = v_target_outlet
          AND b.booking_date = v_target_date
          AND (
              v_status_filter IS NULL
              OR v_status_filter = 'ALL'
              OR b.status = v_status_filter
          )
          AND (
              v_search IS NULL
              OR b.booking_number ILIKE '%' || v_search || '%'
              OR b.contact_name ILIKE '%' || v_search || '%'
              OR COALESCE(b.contact_phone_wa, '') ILIKE '%' || v_search || '%'
              OR EXISTS (
                  SELECT 1
                  FROM public.web_booking_guests bg_s
                  WHERE bg_s.booking_id = b.id
                    AND (
                        bg_s.guest_name ILIKE '%' || v_search || '%'
                        OR COALESCE(bg_s.guest_phone_wa, '') ILIKE '%' || v_search || '%'
                        OR COALESCE(bg_s.therapist_name, '') ILIKE '%' || v_search || '%'
                        OR COALESCE(bg_s.therapist_idkaryawan, '') ILIKE '%' || v_search || '%'
                    )
              )
          )
    ),
    guests_agg AS (
        SELECT
            g.booking_id,
            jsonb_agg(
                jsonb_build_object(
                    'id', g.id,
                    'booking_id', g.booking_id,
                    'guest_order', g.guest_order,
                    'guest_name', g.guest_name,
                    'guest_phone_wa', g.guest_phone_wa,
                    'guest_gender', g.guest_gender,
                    'member_id', g.member_id,
                    'member_code', gm.member_code,
                    'member_verified', COALESCE(gm.phone_otentication, false),
                    'wellness_notes', COALESCE(gm.wellness_notes, '{}'::jsonb),
                    'service_type', g.service_type,
                    'therapist_kodekaryawan', g.therapist_kodekaryawan,
                    'therapist_idkaryawan', g.therapist_idkaryawan,
                    'therapist_name', g.therapist_name,
                    'guest_notes', g.guest_notes
                )
                ORDER BY g.guest_order ASC, g.created_at ASC
            ) AS guests_json,
            COUNT(*)::int AS cnt_guests,
            COUNT(*) FILTER (WHERE g.service_type = 'RF')::int AS cnt_rf,
            COUNT(*) FILTER (WHERE g.service_type = 'BM')::int AS cnt_bm,
            COUNT(*) FILTER (WHERE g.therapist_kodekaryawan IS NULL)::int AS cnt_unassigned
        FROM public.web_booking_guests g
        JOIN filtered_bookings fb ON fb.id = g.booking_id
        LEFT JOIN public.web_members gm ON gm.id = g.member_id
        GROUP BY g.booking_id
    )
    SELECT
        COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'id', fb.id,
                    'booking_number', fb.booking_number,
                    'kode_outlet', fb.kode_outlet,
                    'booking_date', fb.booking_date::text,
                    'booking_time', to_char(fb.booking_time, 'HH24:MI'),
                    'contact_name', fb.contact_name,
                    'contact_phone_wa', fb.contact_phone_wa,
                    'contact_member_id', fb.contact_member_id,
                    'contact_member_code', fb.contact_member_code,
                    'contact_member_verified', COALESCE(fb.contact_member_verified, false),
                    'contact_wellness_notes', COALESCE(fb.contact_wellness_notes, '{}'::jsonb),
                    'guest_count', COALESCE(ga.cnt_guests, fb.guest_count),
                    'source', fb.source,
                    'status', fb.status,
                    'notes', fb.notes,
                    'created_by', fb.created_by,
                    'created_by_name', fb.created_by_name,
                    'created_at', fb.created_at,
                    'updated_at', fb.updated_at,
                    'guests', COALESCE(ga.guests_json, '[]'::jsonb)
                )
                ORDER BY fb.booking_time ASC, fb.created_at ASC
            ),
            '[]'::jsonb
        ),
        COUNT(*)::int,
        COALESCE(SUM(COALESCE(ga.cnt_guests, fb.guest_count)), 0)::int,
        COALESCE(SUM(COALESCE(ga.cnt_rf, 0)), 0)::int,
        COALESCE(SUM(COALESCE(ga.cnt_bm, 0)), 0)::int,
        COALESCE(SUM(COALESCE(ga.cnt_unassigned, 0)) FILTER (WHERE fb.status NOT IN ('CANCELLED', 'NO_SHOW', 'COMPLETED')), 0)::int,
        COUNT(*) FILTER (WHERE fb.status = 'CONFIRMED')::int,
        COUNT(*) FILTER (WHERE fb.status = 'CHECKED_IN')::int,
        COUNT(*) FILTER (WHERE fb.status = 'PENDING_APPROVAL')::int,
        COUNT(*) FILTER (WHERE fb.status IN ('CANCELLED', 'NO_SHOW'))::int
    INTO
        v_bookings,
        v_total_bookings,
        v_total_guests,
        v_rf_guests,
        v_bm_guests,
        v_unassigned_guests,
        v_confirmed_count,
        v_checked_in_count,
        v_pending_count,
        v_cancelled_count
    FROM filtered_bookings fb
    LEFT JOIN guests_agg ga ON ga.booking_id = fb.id;

    RETURN jsonb_build_object(
        'kode_outlet', v_target_outlet,
        'name_outlet', COALESCE(v_name_outlet, v_target_outlet),
        'booking_date', v_target_date::text,
        'today_wib', v_today_wib::text,
        'is_outlet_locked', v_is_locked,
        'can_manage_booking', (v_user_role = 19),
        'summary', jsonb_build_object(
            'total_bookings', COALESCE(v_total_bookings, 0),
            'total_guests', COALESCE(v_total_guests, 0),
            'rf_guests', COALESCE(v_rf_guests, 0),
            'bm_guests', COALESCE(v_bm_guests, 0),
            'unassigned_guests', COALESCE(v_unassigned_guests, 0),
            'confirmed_count', COALESCE(v_confirmed_count, 0),
            'checked_in_count', COALESCE(v_checked_in_count, 0),
            'pending_count', COALESCE(v_pending_count, 0),
            'cancelled_count', COALESCE(v_cancelled_count, 0)
        ),
        'bookings', v_bookings
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_pos_bookings(TEXT, DATE, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_pos_bookings(TEXT, DATE, TEXT, TEXT) TO authenticated, service_role;

-- 9. RPC: Create multi-guest booking (STRICTLY Role 19 ONLY)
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
    v_prefix TEXT;
    v_next_seq INTEGER;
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

    -- Auto-resolve contact_member_id from phone if omitted
    IF v_contact_member_id IS NULL AND v_contact_phone IS NOT NULL THEN
        SELECT m.id INTO v_contact_member_id
        FROM public.web_members m
        WHERE m.active = true
          AND public.normalize_id_phone_wa(m.phone_wa) = v_contact_phone
        ORDER BY m.phone_otentication DESC, m.created_at ASC
        LIMIT 1;
    END IF;

    -- Concurrency-safe sequential booking_number: BK.<KODE_OUTLET>.<YYMMDD>.<0001>
    PERFORM pg_advisory_xact_lock(hashtext('web_booking_' || v_user_outlet || '_' || to_char(p_booking_date, 'YYYYMMDD')));
    v_prefix := 'BK.' || v_user_outlet || '.' || to_char(p_booking_date, 'YYMMDD') || '.';

    SELECT COALESCE(MAX(NULLIF(substring(booking_number from length(v_prefix) + 1), '')::INTEGER), 0) + 1
    INTO v_next_seq
    FROM public.web_bookings
    WHERE kode_outlet = v_user_outlet
      AND booking_date = p_booking_date
      AND booking_number LIKE v_prefix || '%';

    v_booking_number := v_prefix || lpad(v_next_seq::text, 4, '0');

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

-- 10. RPC: Update multi-guest booking (STRICTLY Role 19 ONLY)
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

-- 11. RPC: Assign or clear therapist on a single booking guest (STRICTLY Role 19 ONLY)
CREATE OR REPLACE FUNCTION public.assign_pos_booking_guest_therapist(
    p_guest_id UUID,
    p_therapist_kodekaryawan TEXT DEFAULT NULL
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
    v_guest RECORD;
    v_expected_dept TEXT;
    v_kode TEXT := NULLIF(TRIM(COALESCE(p_therapist_kodekaryawan, '')), '');
    v_idkaryawan TEXT := NULL;
    v_namakaryawan TEXT := NULL;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS DISTINCT FROM 19 THEN
        RAISE EXCEPTION 'Akses ditolak. Hanya Resepsionis Cabang (Role 19) yang dapat menugaskan terapis.' USING ERRCODE = '42501';
    END IF;

    SELECT g.*, b.kode_outlet, b.status AS booking_status
    INTO v_guest
    FROM public.web_booking_guests g
    JOIN public.web_bookings b ON b.id = g.booking_id
    WHERE g.id = p_guest_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Data tamu booking tidak ditemukan.' USING ERRCODE = 'P0002';
    END IF;

    IF v_guest.kode_outlet <> v_user_outlet THEN
        RAISE EXCEPTION 'Akses ditolak. Booking ini milik outlet lain (%).', v_guest.kode_outlet USING ERRCODE = '42501';
    END IF;

    IF v_guest.booking_status IN ('COMPLETED', 'CANCELLED') THEN
        RAISE EXCEPTION 'Penugasan terapis tidak dapat diubah karena booking berstatus %.', v_guest.booking_status USING ERRCODE = '22023';
    END IF;

    v_expected_dept := CASE WHEN v_guest.service_type = 'RF' THEN 'TR' ELSE 'TB' END;

    IF v_kode IS NOT NULL THEN
        SELECT k.idkaryawan, k.namakaryawan
        INTO v_idkaryawan, v_namakaryawan
        FROM public.ot_hrd_karyawan_info k
        WHERE k.kodekaryawan = v_kode
          AND k.kode_outlet = v_user_outlet
          AND k.active = 'Y'
          AND k.departemen = v_expected_dept;

        IF NOT FOUND THEN
            RAISE EXCEPTION 'Terapis tidak ditemukan atau tidak sesuai departemen % pada outlet %.', v_expected_dept, v_user_outlet USING ERRCODE = '22023';
        END IF;
    END IF;

    UPDATE public.web_booking_guests
    SET
        therapist_kodekaryawan = v_kode,
        therapist_idkaryawan = v_idkaryawan,
        therapist_name = v_namakaryawan,
        updated_at = now()
    WHERE id = p_guest_id;

    UPDATE public.web_bookings
    SET
        updated_by = v_uid,
        updated_at = now()
    WHERE id = v_guest.booking_id;

    RETURN jsonb_build_object(
        'success', true,
        'guest_id', p_guest_id,
        'therapist_kodekaryawan', v_kode,
        'therapist_idkaryawan', v_idkaryawan,
        'therapist_name', v_namakaryawan
    );
END;
$$;

REVOKE ALL ON FUNCTION public.assign_pos_booking_guest_therapist(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.assign_pos_booking_guest_therapist(UUID, TEXT) TO authenticated, service_role;

-- 12. RPC: Update booking status (STRICTLY Role 19 ONLY)
CREATE OR REPLACE FUNCTION public.update_pos_booking_status(
    p_booking_id UUID,
    p_status TEXT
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
    v_booking RECORD;
    v_new_status TEXT := UPPER(TRIM(COALESCE(p_status, '')));
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS DISTINCT FROM 19 THEN
        RAISE EXCEPTION 'Akses ditolak. Hanya Resepsionis Cabang (Role 19) yang dapat mengubah status booking.' USING ERRCODE = '42501';
    END IF;

    IF v_new_status NOT IN ('CONFIRMED', 'CHECKED_IN', 'COMPLETED', 'CANCELLED', 'NO_SHOW') THEN
        RAISE EXCEPTION 'Status booking tidak valid: %.', v_new_status USING ERRCODE = '22023';
    END IF;

    SELECT * INTO v_booking
    FROM public.web_bookings
    WHERE id = p_booking_id;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Data booking tidak ditemukan.' USING ERRCODE = 'P0002';
    END IF;

    IF v_booking.kode_outlet <> v_user_outlet THEN
        RAISE EXCEPTION 'Akses ditolak. Booking ini milik outlet lain (%).', v_booking.kode_outlet USING ERRCODE = '42501';
    END IF;

    UPDATE public.web_bookings
    SET
        status = v_new_status,
        updated_by = v_uid,
        updated_at = now()
    WHERE id = p_booking_id;

    RETURN jsonb_build_object(
        'success', true,
        'id', p_booking_id,
        'status', v_new_status
    );
END;
$$;

REVOKE ALL ON FUNCTION public.update_pos_booking_status(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_pos_booking_status(UUID, TEXT) TO authenticated, service_role;

-- 13. RPC: Lightweight Desktop Notification Poll for ZenSystem FPosTransMain.pas
CREATE OR REPLACE FUNCTION public.get_desktop_booking_notifications(p_kode_outlet TEXT)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_outlet TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
    v_today_wib DATE := (now() AT TIME ZONE 'Asia/Jakarta')::date;
    v_rows JSONB := '[]'::jsonb;
BEGIN
    IF v_outlet IS NULL THEN
        RETURN '[]'::jsonb;
    END IF;

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb)
    INTO v_rows
    FROM (
        SELECT jsonb_build_object(
            'id', b.id,
            'booking_number', b.booking_number,
            'booking_date', b.booking_date::text,
            'booking_time', to_char(b.booking_time, 'HH24:MI'),
            'contact_name', b.contact_name,
            'guest_count', b.guest_count,
            'status', b.status,
            'source', b.source,
            'created_at', b.created_at,
            'updated_at', b.updated_at
        ) AS row_obj
        FROM public.web_bookings b
        WHERE b.kode_outlet = v_outlet
          AND b.booking_date = v_today_wib
          AND b.status IN ('PENDING_APPROVAL', 'CONFIRMED')
        ORDER BY b.created_at DESC
        LIMIT 50
    ) sub;

    RETURN v_rows;
END;
$$;

REVOKE ALL ON FUNCTION public.get_desktop_booking_notifications(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_desktop_booking_notifications(TEXT) TO anon, authenticated, service_role;
