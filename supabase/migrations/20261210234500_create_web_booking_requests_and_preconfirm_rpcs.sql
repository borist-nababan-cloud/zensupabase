-- ==============================================================================
-- Migration: Create web_booking_requests & Pre-Confirmation Booking RPCs
-- Date: 2026-12-10
-- Description:
--   1. Creates `public.web_booking_requests` for member pre-confirmation booking
--      requests (isolated from operational `web_bookings` until Role 19 approves).
--   2. Adds trigger `trg_booking_request_mark_in_discussion` on `web_chat_messages`
--      so replies from `OUTLET_STAFF` auto-transition `PENDING_CONFIRMATION` ->
--      `IN_DISCUSSION`.
--   3. Creates 7 SECURITY DEFINER RPCs:
--      - `create_member_booking_request` (enforces verified WA `phone_otentication = true`)
--      - `get_my_booking_overview` (requests + confirmed bookings, no therapist_name leak)
--      - `cancel_member_booking_request`
--      - `get_pos_booking_requests`
--      - `get_booking_request_by_chat_room`
--      - `approve_and_post_booking_request` (strict Role 19 ONLY, atomic post to web_bookings)
--      - `reject_booking_request` (strict Role 19 ONLY)
-- ==============================================================================

SET ROLE postgres;

-- 1. Pre-confirmation request table
CREATE TABLE IF NOT EXISTS public.web_booking_requests (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    request_number TEXT NOT NULL UNIQUE,
    kode_outlet TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet),
    member_id UUID NOT NULL REFERENCES public.web_members(id) ON DELETE CASCADE,
    auth_user_id UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    contact_name TEXT NOT NULL,
    contact_phone_wa TEXT NOT NULL,
    requested_date DATE NOT NULL,
    requested_time TIME NOT NULL,
    guest_count INTEGER NOT NULL DEFAULT 1 CHECK (guest_count >= 1 AND guest_count <= 20),
    guests_payload JSONB NOT NULL DEFAULT '[]'::jsonb,
    wellness_snapshot JSONB NOT NULL DEFAULT '{}'::jsonb,
    notes TEXT,
    chat_room_id UUID REFERENCES public.web_chat_rooms(id) ON DELETE SET NULL,
    status TEXT NOT NULL DEFAULT 'PENDING_CONFIRMATION' CHECK (
        status IN (
            'PENDING_CONFIRMATION',
            'IN_DISCUSSION',
            'APPROVED',
            'REJECTED',
            'CANCELLED_BY_MEMBER'
        )
    ),
    posted_booking_id UUID REFERENCES public.web_bookings(id) ON DELETE SET NULL,
    posted_booking_number TEXT,
    reviewed_by UUID REFERENCES auth.users(id) ON DELETE SET NULL,
    reviewed_at TIMESTAMPTZ,
    rejection_reason TEXT,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 2. Performance indexes
CREATE INDEX IF NOT EXISTS idx_web_booking_requests_outlet_status
    ON public.web_booking_requests (kode_outlet, status, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_web_booking_requests_auth_user
    ON public.web_booking_requests (auth_user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_web_booking_requests_chat_room
    ON public.web_booking_requests (chat_room_id)
    WHERE chat_room_id IS NOT NULL;

-- 3. Enable Supabase Realtime
DO $$
BEGIN
    BEGIN
        ALTER PUBLICATION supabase_realtime ADD TABLE public.web_booking_requests;
    EXCEPTION WHEN duplicate_object THEN NULL;
    END;
END $$;

-- 4. Strict RLS & Grants (No direct client writes; realtime-safe SELECT)
ALTER TABLE public.web_booking_requests ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.web_booking_requests FROM PUBLIC, anon, authenticated;
GRANT SELECT ON TABLE public.web_booking_requests TO authenticated;
GRANT ALL ON TABLE public.web_booking_requests TO service_role;

DROP POLICY IF EXISTS "Members can view own booking requests" ON public.web_booking_requests;
CREATE POLICY "Members can view own booking requests"
    ON public.web_booking_requests FOR SELECT
    TO authenticated
    USING (auth_user_id = auth.uid());

DROP POLICY IF EXISTS "WHMS authorized staff can view booking requests" ON public.web_booking_requests;
CREATE POLICY "WHMS authorized staff can view booking requests"
    ON public.web_booking_requests FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile p
            WHERE p.uid = auth.uid()
              AND p.user_role IN (5, 6, 8, 11, 13, 14, 15, 16, 18, 19, 20)
              AND (
                  p.user_role IN (5, 8, 13, 16, 18, 20)
                  OR p.kode_outlet = web_booking_requests.kode_outlet
              )
        )
    );

-- 5. Trigger: Auto-transition PENDING_CONFIRMATION -> IN_DISCUSSION when OUTLET_STAFF replies
CREATE OR REPLACE FUNCTION public.fn_booking_request_mark_in_discussion()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
    IF NEW.sender_type = 'OUTLET_STAFF' AND NEW.room_id IS NOT NULL THEN
        UPDATE public.web_booking_requests
        SET status = 'IN_DISCUSSION',
            updated_at = now()
        WHERE chat_room_id = NEW.room_id
          AND status = 'PENDING_CONFIRMATION';
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_booking_request_mark_in_discussion ON public.web_chat_messages;
CREATE TRIGGER trg_booking_request_mark_in_discussion
    AFTER INSERT ON public.web_chat_messages
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_booking_request_mark_in_discussion();

-- 6. RPC 1: Member submits a pre-confirmation booking request (enforces verified WA)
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

    SELECT COALESCE(MAX(NULLIF(substring(request_number from length(v_prefix) + 1), '')::INTEGER), 0) + 1
    INTO v_next_seq
    FROM public.web_booking_requests
    WHERE kode_outlet = v_kode_outlet
      AND requested_date = p_requested_date
      AND request_number LIKE v_prefix || '%';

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

-- 7. RPC 2: Member views own pre-confirmation requests & confirmed bookings (no therapist_name)
CREATE OR REPLACE FUNCTION public.get_my_booking_overview(p_limit INT DEFAULT 20)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_member_id UUID;
    v_limit INT := LEAST(GREATEST(COALESCE(p_limit, 20), 1), 50);
    v_active_request_count INTEGER := 0;
    v_requests JSONB := '[]'::jsonb;
    v_bookings JSONB := '[]'::jsonb;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
    END IF;

    SELECT id
    INTO v_member_id
    FROM public.web_members
    WHERE auth_user_id = v_uid
    LIMIT 1;

    SELECT COUNT(*)::int
    INTO v_active_request_count
    FROM public.web_booking_requests
    WHERE auth_user_id = v_uid
      AND status IN ('PENDING_CONFIRMATION', 'IN_DISCUSSION');

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb)
    INTO v_requests
    FROM (
        SELECT jsonb_build_object(
            'id', r.id,
            'request_number', r.request_number,
            'kode_outlet', r.kode_outlet,
            'name_outlet', COALESCE(o.name_outlet, r.kode_outlet),
            'city', o.city,
            'alamat', o.alamat,
            'outlet_wa', o.no_wa,
            'requested_date', r.requested_date::text,
            'requested_time', to_char(r.requested_time, 'HH24:MI'),
            'guest_count', r.guest_count,
            'guests_payload', COALESCE(r.guests_payload, '[]'::jsonb),
            'notes', r.notes,
            'chat_room_id', r.chat_room_id,
            'chat_status', cr.status,
            'unread_by_member', COALESCE(cr.unread_by_member, false),
            'last_message', cr.last_message,
            'last_message_at', cr.last_message_at,
            'status', r.status,
            'posted_booking_id', r.posted_booking_id,
            'posted_booking_number', r.posted_booking_number,
            'rejection_reason', r.rejection_reason,
            'reviewed_at', r.reviewed_at,
            'created_at', r.created_at,
            'updated_at', r.updated_at
        ) AS row_obj
        FROM public.web_booking_requests r
        LEFT JOIN public.master_outlet o ON o.kode_outlet = r.kode_outlet
        LEFT JOIN public.web_chat_rooms cr ON cr.id = r.chat_room_id
        WHERE r.auth_user_id = v_uid
        ORDER BY
            CASE WHEN r.status IN ('PENDING_CONFIRMATION', 'IN_DISCUSSION') THEN 0 ELSE 1 END,
            r.created_at DESC
        LIMIT v_limit
    ) req_sub;

    WITH owned_bookings AS (
        SELECT DISTINCT b.id
        FROM public.web_bookings b
        WHERE (v_member_id IS NOT NULL AND b.contact_member_id = v_member_id)
           OR b.id IN (
               SELECT r.posted_booking_id
               FROM public.web_booking_requests r
               WHERE r.auth_user_id = v_uid
                 AND r.posted_booking_id IS NOT NULL
           )
    ),
    guests_agg AS (
        SELECT
            g.booking_id,
            jsonb_agg(
                jsonb_build_object(
                    'id', g.id,
                    'guest_order', g.guest_order,
                    'guest_name', g.guest_name,
                    'guest_gender', g.guest_gender,
                    'service_type', g.service_type,
                    'therapist_assigned', (g.therapist_kodekaryawan IS NOT NULL),
                    'guest_notes', g.guest_notes
                )
                ORDER BY g.guest_order ASC, g.created_at ASC
            ) AS guests_json
        FROM public.web_booking_guests g
        JOIN owned_bookings ob ON ob.id = g.booking_id
        GROUP BY g.booking_id
    )
    SELECT COALESCE(jsonb_agg(b_obj), '[]'::jsonb)
    INTO v_bookings
    FROM (
        SELECT jsonb_build_object(
            'id', b.id,
            'booking_number', b.booking_number,
            'kode_outlet', b.kode_outlet,
            'name_outlet', COALESCE(o.name_outlet, b.kode_outlet),
            'city', o.city,
            'alamat', o.alamat,
            'outlet_wa', o.no_wa,
            'booking_date', b.booking_date::text,
            'booking_time', to_char(b.booking_time, 'HH24:MI'),
            'contact_name', b.contact_name,
            'guest_count', b.guest_count,
            'status', b.status,
            'source', b.source,
            'notes', b.notes,
            'created_at', b.created_at,
            'guests', COALESCE(ga.guests_json, '[]'::jsonb)
        ) AS b_obj
        FROM public.web_bookings b
        JOIN owned_bookings ob ON ob.id = b.id
        LEFT JOIN public.master_outlet o ON o.kode_outlet = b.kode_outlet
        LEFT JOIN guests_agg ga ON ga.booking_id = b.id
        ORDER BY b.booking_date DESC, b.booking_time DESC, b.created_at DESC
        LIMIT v_limit
    ) bk_sub;

    RETURN jsonb_build_object(
        'active_request_count', COALESCE(v_active_request_count, 0),
        'requests', v_requests,
        'bookings', v_bookings
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_booking_overview(INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_booking_overview(INT) TO authenticated, service_role;

-- 8. RPC 3: Member cancels own pre-confirmation request
CREATE OR REPLACE FUNCTION public.cancel_member_booking_request(
    p_request_id UUID,
    p_reason TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid UUID := auth.uid();
    v_req RECORD;
    v_reason TEXT := NULLIF(TRIM(COALESCE(p_reason, '')), '');
    v_msg TEXT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Authentication required.' USING ERRCODE = '42501';
    END IF;

    SELECT *
    INTO v_req
    FROM public.web_booking_requests
    WHERE id = p_request_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Booking request not found.' USING ERRCODE = 'P0002';
    END IF;

    IF v_req.auth_user_id <> v_uid THEN
        RAISE EXCEPTION 'Unauthorized to cancel this booking request.' USING ERRCODE = '42501';
    END IF;

    IF v_req.status NOT IN ('PENDING_CONFIRMATION', 'IN_DISCUSSION') THEN
        RAISE EXCEPTION 'Only pending or in-discussion requests can be cancelled directly.' USING ERRCODE = '22023';
    END IF;

    UPDATE public.web_booking_requests
    SET status = 'CANCELLED_BY_MEMBER',
        rejection_reason = COALESCE(v_reason, 'Cancelled by member'),
        updated_at = now()
    WHERE id = p_request_id;

    IF v_req.chat_room_id IS NOT NULL THEN
        v_msg := format(
            'Permintaan booking %s dibatalkan oleh member.%s',
            v_req.request_number,
            CASE WHEN v_reason IS NOT NULL THEN ' Alasan: ' || v_reason ELSE '' END
        );

        INSERT INTO public.web_chat_messages (
            room_id,
            sender_type,
            sender_name,
            sender_id,
            message_text,
            metadata
        ) VALUES (
            v_req.chat_room_id,
            'MEMBER',
            v_req.contact_name,
            v_uid,
            v_msg,
            jsonb_build_object(
                'type', 'BOOKING_REQUEST_CANCELLED',
                'request_id', v_req.id,
                'request_number', v_req.request_number
            )
        );

        UPDATE public.web_chat_rooms
        SET status = 'RESOLVED',
            unread_by_outlet = false,
            unread_by_member = false,
            updated_at = now()
        WHERE id = v_req.chat_room_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'id', p_request_id,
        'status', 'CANCELLED_BY_MEMBER'
    );
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_member_booking_request(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_member_booking_request(UUID, TEXT) TO authenticated, service_role;

-- 9. RPC 4: WHMS list pre-confirmation booking requests for outlet
CREATE OR REPLACE FUNCTION public.get_pos_booking_requests(
    p_kode_outlet TEXT DEFAULT NULL,
    p_status TEXT DEFAULT 'ACTIVE',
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
    v_status_filter TEXT := UPPER(TRIM(COALESCE(p_status, 'ACTIVE')));
    v_search TEXT := NULLIF(TRIM(COALESCE(p_search, '')), '');

    v_requests JSONB := '[]'::jsonb;
    v_pending_count INTEGER := 0;
    v_discussion_count INTEGER := 0;
    v_approved_count INTEGER := 0;
    v_rejected_count INTEGER := 0;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 18, 19, 20) THEN
        RAISE EXCEPTION 'Akses ditolak. Role Anda tidak berwenang melihat permintaan booking online.' USING ERRCODE = '42501';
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

    SELECT mo.name_outlet
    INTO v_name_outlet
    FROM public.master_outlet mo
    WHERE mo.kode_outlet = v_target_outlet;

    SELECT
        COUNT(*) FILTER (WHERE r.status = 'PENDING_CONFIRMATION')::int,
        COUNT(*) FILTER (WHERE r.status = 'IN_DISCUSSION')::int,
        COUNT(*) FILTER (WHERE r.status = 'APPROVED')::int,
        COUNT(*) FILTER (WHERE r.status IN ('REJECTED', 'CANCELLED_BY_MEMBER'))::int
    INTO
        v_pending_count,
        v_discussion_count,
        v_approved_count,
        v_rejected_count
    FROM public.web_booking_requests r
    WHERE r.kode_outlet = v_target_outlet;

    SELECT COALESCE(jsonb_agg(row_obj), '[]'::jsonb)
    INTO v_requests
    FROM (
        SELECT jsonb_build_object(
            'id', r.id,
            'request_number', r.request_number,
            'kode_outlet', r.kode_outlet,
            'name_outlet', COALESCE(v_name_outlet, r.kode_outlet),
            'member_id', r.member_id,
            'member_code', m.member_code,
            'member_verified', COALESCE(m.phone_otentication, false),
            'contact_name', r.contact_name,
            'contact_phone_wa', r.contact_phone_wa,
            'requested_date', r.requested_date::text,
            'requested_time', to_char(r.requested_time, 'HH24:MI'),
            'guest_count', r.guest_count,
            'guests_payload', COALESCE(r.guests_payload, '[]'::jsonb),
            'wellness_snapshot', COALESCE(r.wellness_snapshot, '{}'::jsonb),
            'notes', r.notes,
            'chat_room_id', r.chat_room_id,
            'chat_status', cr.status,
            'chat_unread_by_outlet', COALESCE(cr.unread_by_outlet, false),
            'chat_last_message', cr.last_message,
            'chat_last_message_at', cr.last_message_at,
            'status', r.status,
            'posted_booking_id', r.posted_booking_id,
            'posted_booking_number', r.posted_booking_number,
            'reviewed_by', r.reviewed_by,
            'reviewed_by_name', COALESCE(NULLIF(TRIM(up.full_name), ''), up.email),
            'reviewed_at', r.reviewed_at,
            'rejection_reason', r.rejection_reason,
            'created_at', r.created_at,
            'updated_at', r.updated_at
        ) AS row_obj
        FROM public.web_booking_requests r
        LEFT JOIN public.web_members m ON m.id = r.member_id
        LEFT JOIN public.web_chat_rooms cr ON cr.id = r.chat_room_id
        LEFT JOIN public.users_profile up ON up.uid = r.reviewed_by
        WHERE r.kode_outlet = v_target_outlet
          AND (
              v_status_filter = 'ALL'
              OR (v_status_filter = 'ACTIVE' AND r.status IN ('PENDING_CONFIRMATION', 'IN_DISCUSSION'))
              OR r.status = v_status_filter
          )
          AND (
              v_search IS NULL
              OR r.request_number ILIKE '%' || v_search || '%'
              OR r.contact_name ILIKE '%' || v_search || '%'
              OR COALESCE(r.contact_phone_wa, '') ILIKE '%' || v_search || '%'
              OR COALESCE(m.member_code, '') ILIKE '%' || v_search || '%'
              OR COALESCE(r.posted_booking_number, '') ILIKE '%' || v_search || '%'
          )
        ORDER BY
            CASE
                WHEN r.status = 'PENDING_CONFIRMATION' THEN 0
                WHEN r.status = 'IN_DISCUSSION' THEN 1
                ELSE 2
            END,
            r.created_at DESC
        LIMIT 100
    ) sub;

    RETURN jsonb_build_object(
        'kode_outlet', v_target_outlet,
        'name_outlet', COALESCE(v_name_outlet, v_target_outlet),
        'is_outlet_locked', v_is_locked,
        'can_manage_request', (v_user_role = 19),
        'summary', jsonb_build_object(
            'active_count', COALESCE(v_pending_count, 0) + COALESCE(v_discussion_count, 0),
            'pending_count', COALESCE(v_pending_count, 0),
            'discussion_count', COALESCE(v_discussion_count, 0),
            'approved_count', COALESCE(v_approved_count, 0),
            'rejected_count', COALESCE(v_rejected_count, 0)
        ),
        'requests', v_requests
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_pos_booking_requests(TEXT, TEXT, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_pos_booking_requests(TEXT, TEXT, TEXT) TO authenticated, service_role;

-- 10. RPC 5: Lookup linked pre-confirmation booking request from a CRM chat room
CREATE OR REPLACE FUNCTION public.get_booking_request_by_chat_room(p_room_id UUID)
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
    v_req JSONB := NULL;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 11, 13, 14, 15, 16, 18, 19, 20) THEN
        RAISE EXCEPTION 'Akses ditolak.' USING ERRCODE = '42501';
    END IF;

    v_is_locked := v_user_role IN (6, 11, 14, 15, 19);

    IF p_room_id IS NOT NULL THEN
        SELECT jsonb_build_object(
            'id', r.id,
            'request_number', r.request_number,
            'kode_outlet', r.kode_outlet,
            'name_outlet', COALESCE(mo.name_outlet, r.kode_outlet),
            'member_id', r.member_id,
            'member_code', m.member_code,
            'member_verified', COALESCE(m.phone_otentication, false),
            'contact_name', r.contact_name,
            'contact_phone_wa', r.contact_phone_wa,
            'requested_date', r.requested_date::text,
            'requested_time', to_char(r.requested_time, 'HH24:MI'),
            'guest_count', r.guest_count,
            'guests_payload', COALESCE(r.guests_payload, '[]'::jsonb),
            'wellness_snapshot', COALESCE(r.wellness_snapshot, '{}'::jsonb),
            'notes', r.notes,
            'chat_room_id', r.chat_room_id,
            'chat_status', cr.status,
            'chat_unread_by_outlet', COALESCE(cr.unread_by_outlet, false),
            'chat_last_message', cr.last_message,
            'chat_last_message_at', cr.last_message_at,
            'status', r.status,
            'posted_booking_id', r.posted_booking_id,
            'posted_booking_number', r.posted_booking_number,
            'reviewed_by', r.reviewed_by,
            'reviewed_by_name', COALESCE(NULLIF(TRIM(up.full_name), ''), up.email),
            'reviewed_at', r.reviewed_at,
            'rejection_reason', r.rejection_reason,
            'created_at', r.created_at,
            'updated_at', r.updated_at
        )
        INTO v_req
        FROM public.web_booking_requests r
        LEFT JOIN public.master_outlet mo ON mo.kode_outlet = r.kode_outlet
        LEFT JOIN public.web_members m ON m.id = r.member_id
        LEFT JOIN public.web_chat_rooms cr ON cr.id = r.chat_room_id
        LEFT JOIN public.users_profile up ON up.uid = r.reviewed_by
        WHERE r.chat_room_id = p_room_id
          AND (NOT v_is_locked OR r.kode_outlet = v_user_outlet)
        ORDER BY r.created_at DESC
        LIMIT 1;
    END IF;

    RETURN jsonb_build_object(
        'can_manage_request', (v_user_role = 19),
        'request', v_req
    );
END;
$$;

REVOKE ALL ON FUNCTION public.get_booking_request_by_chat_room(UUID) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_booking_request_by_chat_room(UUID) TO authenticated, service_role;

-- 11. RPC 6: Approve & atomically post pre-confirmation request to web_bookings (STRICT Role 19 ONLY)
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

-- 12. RPC 7: Reject pre-confirmation booking request (STRICT Role 19 ONLY)
CREATE OR REPLACE FUNCTION public.reject_booking_request(
    p_request_id UUID,
    p_reason TEXT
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
    v_reason TEXT := NULLIF(TRIM(COALESCE(p_reason, '')), '');
    v_reject_msg TEXT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Autentikasi diperlukan.' USING ERRCODE = '42501';
    END IF;

    SELECT user_role, NULLIF(TRIM(kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile
    WHERE uid = v_uid;

    IF v_user_role IS DISTINCT FROM 19 THEN
        RAISE EXCEPTION 'Akses ditolak. Hanya Resepsionis Cabang (Role 19) yang dapat menolak permintaan booking.' USING ERRCODE = '42501';
    END IF;

    IF v_reason IS NULL OR length(v_reason) < 5 THEN
        RAISE EXCEPTION 'Alasan penolakan minimal 5 karakter wajib diisi.' USING ERRCODE = '22023';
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

    IF v_req.status NOT IN ('PENDING_CONFIRMATION', 'IN_DISCUSSION') THEN
        RAISE EXCEPTION 'Permintaan ini sudah berstatus % dan tidak dapat ditolak lagi.', v_req.status USING ERRCODE = '22023';
    END IF;

    UPDATE public.web_booking_requests
    SET status = 'REJECTED',
        rejection_reason = v_reason,
        reviewed_by = v_uid,
        reviewed_at = now(),
        updated_at = now()
    WHERE id = p_request_id;

    IF v_req.chat_room_id IS NOT NULL THEN
        v_reject_msg := format(
            'Mohon maaf, permintaan booking %s belum dapat dipenuhi. Alasan: %s. Anda dapat mengajukan permintaan dengan jadwal alternatif.',
            v_req.request_number,
            v_reason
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
            v_reject_msg,
            jsonb_build_object(
                'type', 'BOOKING_REJECTED',
                'request_id', v_req.id,
                'request_number', v_req.request_number,
                'reason', v_reason
            )
        );

        UPDATE public.web_chat_rooms
        SET unread_by_member = true,
            unread_by_outlet = false,
            status = 'RESOLVED',
            updated_at = now()
        WHERE id = v_req.chat_room_id;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'request_id', p_request_id,
        'status', 'REJECTED'
    );
END;
$$;

REVOKE ALL ON FUNCTION public.reject_booking_request(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.reject_booking_request(UUID, TEXT) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
