-- ==============================================================================
-- Migration: WhatsApp Holding (111) Management & Inbound-First WA Verification
-- Date: 2026-12-24
-- Purpose:
--   1. Enable CRM > WhatsApp Holding (kode_outlet = '111') in WHMS with full
--      management rights (View, Reply, Media, Mark Read, Scan QR, Disconnect;
--      NO Create Booking) strictly for Role IDs [5, 8, 13, 18, 20].
--   2. Preserve 100% existing RBAC isolation for CRM > WhatsApp Outlet
--      (kode_outlet <> '111').
--   3. Add Inbound-First WhatsApp Verification schema & RPCs (web_*****):
--        - public.web_wa_verification_tokens (service_role only)
--        - public.create_wa_verification_token(p_phone_wa TEXT)
--        - public.complete_inbound_wa_verification(...) (service_role only)
--      Smart routing order:
--        1. EXISTING_OUTLET_CHAT (latest CONNECTED outlet chat <> '111')
--        2. HOLDING_111 (kode_outlet = '111' CONNECTED)
--        3. PREFERRED_OUTLET_FALLBACK (member.preferred_outlet <> '111' CONNECTED)
--        4. CONNECTED_OUTLET_FALLBACK (any active CONNECTED outlet <> '111')
--      Strict Sender Match (Option A) & auto-fill preferred_outlet when empty
--      (never sets '111' as preferred_outlet).
--   4. Add public.web_members to supabase_realtime for instant verification UI.
-- ==============================================================================

-- ------------------------------------------------------------------------------
-- A. Storage & RLS Policies for Holding '111' (Zero Regression on Branch Outlets)
-- ------------------------------------------------------------------------------

DROP POLICY IF EXISTS "CRM WA media read policy" ON storage.objects;
CREATE POLICY "CRM WA media read policy"
    ON storage.objects
    FOR SELECT
    TO authenticated
    USING (
        bucket_id = 'crm-wa-media'
        AND EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND (
                  (
                      COALESCE(up.user_role, up.role_user) IN (5, 8, 13, 18, 20)
                      AND (storage.foldername(name))[1] = '111'
                  )
                  OR (
                      (storage.foldername(name))[1] <> '111'
                      AND (
                          COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                          OR (
                              COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                              AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                              AND (storage.foldername(name))[1] = TRIM(up.kode_outlet)
                          )
                      )
                  )
              )
        )
    );

DROP POLICY IF EXISTS "CRM WA media insert policy" ON storage.objects;
CREATE POLICY "CRM WA media insert policy"
    ON storage.objects
    FOR INSERT
    TO authenticated
    WITH CHECK (
        bucket_id = 'crm-wa-media'
        AND EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND (
                  (
                      COALESCE(up.user_role, up.role_user) IN (5, 8, 13, 18, 20)
                      AND (storage.foldername(name))[1] = '111'
                  )
                  OR (
                      (storage.foldername(name))[1] <> '111'
                      AND COALESCE(up.user_role, up.role_user) IN (6, 19)
                      AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                      AND (storage.foldername(name))[1] = TRIM(up.kode_outlet)
                  )
              )
        )
    );

DROP POLICY IF EXISTS "CRM WA sessions select by role" ON public.crm_wa_sessions;
CREATE POLICY "CRM WA sessions select by role"
    ON public.crm_wa_sessions
    FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND (
                  (
                      public.crm_wa_sessions.kode_outlet = '111'
                      AND COALESCE(up.user_role, up.role_user) IN (5, 8, 13, 18, 20)
                  )
                  OR (
                      public.crm_wa_sessions.kode_outlet <> '111'
                      AND (
                          COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                          OR (
                              COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                              AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                              AND TRIM(up.kode_outlet) = public.crm_wa_sessions.kode_outlet
                          )
                      )
                  )
              )
        )
    );

DROP POLICY IF EXISTS "CRM WA session QR strict Role 19 own outlet" ON public.crm_wa_session_qr;
DROP POLICY IF EXISTS "CRM WA session QR strict policy" ON public.crm_wa_session_qr;
CREATE POLICY "CRM WA session QR strict policy"
    ON public.crm_wa_session_qr
    FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND (
                  (
                      public.crm_wa_session_qr.kode_outlet = '111'
                      AND COALESCE(up.user_role, up.role_user) IN (5, 8, 13, 18, 20)
                  )
                  OR (
                      public.crm_wa_session_qr.kode_outlet <> '111'
                      AND COALESCE(up.user_role, up.role_user) = 19
                      AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                      AND TRIM(up.kode_outlet) = public.crm_wa_session_qr.kode_outlet
                  )
              )
        )
    );

DROP POLICY IF EXISTS "CRM WA chats select by role" ON public.crm_wa_chats;
CREATE POLICY "CRM WA chats select by role"
    ON public.crm_wa_chats
    FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND (
                  (
                      public.crm_wa_chats.kode_outlet = '111'
                      AND COALESCE(up.user_role, up.role_user) IN (5, 8, 13, 18, 20)
                  )
                  OR (
                      public.crm_wa_chats.kode_outlet <> '111'
                      AND (
                          COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                          OR (
                              COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                              AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                              AND TRIM(up.kode_outlet) = public.crm_wa_chats.kode_outlet
                          )
                      )
                  )
              )
        )
    );

DROP POLICY IF EXISTS "CRM WA messages select by role" ON public.crm_wa_messages;
CREATE POLICY "CRM WA messages select by role"
    ON public.crm_wa_messages
    FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND (
                  (
                      public.crm_wa_messages.kode_outlet = '111'
                      AND COALESCE(up.user_role, up.role_user) IN (5, 8, 13, 18, 20)
                  )
                  OR (
                      public.crm_wa_messages.kode_outlet <> '111'
                      AND (
                          COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                          OR (
                              COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                              AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                              AND TRIM(up.kode_outlet) = public.crm_wa_messages.kode_outlet
                          )
                      )
                  )
              )
        )
    );

DROP POLICY IF EXISTS "CRM WA audit logs select by role" ON public.crm_wa_audit_logs;
CREATE POLICY "CRM WA audit logs select by role"
    ON public.crm_wa_audit_logs
    FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND (
                  (
                      public.crm_wa_audit_logs.kode_outlet = '111'
                      AND COALESCE(up.user_role, up.role_user) IN (5, 8, 13, 18, 20)
                  )
                  OR (
                      public.crm_wa_audit_logs.kode_outlet <> '111'
                      AND (
                          COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                          OR (
                              COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                              AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                              AND TRIM(up.kode_outlet) = public.crm_wa_audit_logs.kode_outlet
                          )
                      )
                  )
              )
        )
    );

-- ------------------------------------------------------------------------------
-- B. CRM WhatsApp RPCs (No DROP FUNCTION)
-- ------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.get_crm_wa_overview()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid              UUID := auth.uid();
    v_user_role        INTEGER;
    v_user_outlet      TEXT;
    v_is_multi_outlet  BOOLEAN := false;
    v_locked_outlet    TEXT := NULL;
    v_outlets          JSONB := '[]'::JSONB;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    SELECT
        COALESCE(up.user_role, up.role_user),
        NULLIF(TRIM(up.kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile up
    WHERE up.uid = v_uid
      AND COALESCE(up.is_active, true) = true;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 13, 14, 19) THEN
        RAISE EXCEPTION 'Forbidden: role % tidak diizinkan mengakses CRM WhatsApp Outlet',
            COALESCE(v_user_role::TEXT, 'NULL')
            USING ERRCODE = '42501';
    END IF;

    IF v_user_role IN (6, 14, 19) THEN
        IF v_user_outlet IS NULL THEN
            RAISE EXCEPTION 'Forbidden: kode_outlet tidak ditemukan pada profil pengguna ini'
                USING ERRCODE = '42501';
        END IF;
        v_is_multi_outlet := false;
        v_locked_outlet   := v_user_outlet;
    ELSE
        v_is_multi_outlet := true;
    END IF;

    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'kode_outlet', o.kode_outlet,
                'name_outlet', o.name_outlet,
                'city', o.city,
                'alamat', o.alamat,
                'no_telp', o.no_telp,
                'no_wa', o.no_wa,
                'location', o.location,
                'status', COALESCE(s.status, 'DISCONNECTED'),
                'wa_jid', s.wa_jid,
                'wa_phone', s.wa_phone,
                'wa_push_name', s.wa_push_name,
                'last_connected_at', s.last_connected_at,
                'last_disconnected_at', s.last_disconnected_at,
                'last_heartbeat_at', s.last_heartbeat_at,
                'last_error', s.last_error,
                'connected_by_name', s.connected_by_name,
                'disconnected_by_name', s.disconnected_by_name,
                'unread_total', COALESCE(agg.unread_total, 0),
                'chat_count', COALESCE(agg.chat_count, 0)
            )
            ORDER BY o.kode_outlet ASC
        ),
        '[]'::JSONB
    )
    INTO v_outlets
    FROM public.master_outlet o
    LEFT JOIN public.crm_wa_sessions s
        ON s.kode_outlet = o.kode_outlet
    LEFT JOIN (
        SELECT
            c.kode_outlet,
            COALESCE(SUM(c.unread_count), 0)::INTEGER AS unread_total,
            COUNT(*)::INTEGER AS chat_count
        FROM public.crm_wa_chats c
        WHERE c.is_archived = false
        GROUP BY c.kode_outlet
    ) agg ON agg.kode_outlet = o.kode_outlet
    WHERE (
        (v_is_multi_outlet AND COALESCE(o.active, false) = true AND o.kode_outlet <> '111')
        OR (NOT v_is_multi_outlet AND o.kode_outlet = v_locked_outlet AND o.kode_outlet <> '111')
    );

    RETURN jsonb_build_object(
        'user_role', v_user_role,
        'is_multi_outlet', v_is_multi_outlet,
        'locked_outlet', v_locked_outlet,
        'capabilities', jsonb_build_object(
            'can_reply', v_user_role IN (6, 19),
            'can_scan_qr', v_user_role = 19,
            'can_disconnect', v_user_role IN (8, 19),
            'can_create_booking', v_user_role = 19
        ),
        'outlets', v_outlets
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_crm_wa_holding_overview()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid       UUID := auth.uid();
    v_user_role INTEGER;
    v_outlets   JSONB := '[]'::JSONB;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    SELECT COALESCE(up.user_role, up.role_user)
    INTO v_user_role
    FROM public.users_profile up
    WHERE up.uid = v_uid
      AND COALESCE(up.is_active, true) = true;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 8, 13, 18, 20) THEN
        RAISE EXCEPTION 'Forbidden: role % tidak diizinkan mengakses CRM WhatsApp Holding',
            COALESCE(v_user_role::TEXT, 'NULL')
            USING ERRCODE = '42501';
    END IF;

    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'kode_outlet', o.kode_outlet,
                'name_outlet', o.name_outlet,
                'city', o.city,
                'alamat', o.alamat,
                'no_telp', o.no_telp,
                'no_wa', o.no_wa,
                'location', o.location,
                'status', COALESCE(s.status, 'DISCONNECTED'),
                'wa_jid', s.wa_jid,
                'wa_phone', s.wa_phone,
                'wa_push_name', s.wa_push_name,
                'last_connected_at', s.last_connected_at,
                'last_disconnected_at', s.last_disconnected_at,
                'last_heartbeat_at', s.last_heartbeat_at,
                'last_error', s.last_error,
                'connected_by_name', s.connected_by_name,
                'disconnected_by_name', s.disconnected_by_name,
                'unread_total', COALESCE(agg.unread_total, 0),
                'chat_count', COALESCE(agg.chat_count, 0)
            )
            ORDER BY o.kode_outlet ASC
        ),
        '[]'::JSONB
    )
    INTO v_outlets
    FROM public.master_outlet o
    LEFT JOIN public.crm_wa_sessions s
        ON s.kode_outlet = o.kode_outlet
    LEFT JOIN (
        SELECT
            c.kode_outlet,
            COALESCE(SUM(c.unread_count), 0)::INTEGER AS unread_total,
            COUNT(*)::INTEGER AS chat_count
        FROM public.crm_wa_chats c
        WHERE c.is_archived = false
        GROUP BY c.kode_outlet
    ) agg ON agg.kode_outlet = o.kode_outlet
    WHERE o.kode_outlet = '111';

    RETURN jsonb_build_object(
        'user_role', v_user_role,
        'is_multi_outlet', false,
        'locked_outlet', '111',
        'capabilities', jsonb_build_object(
            'can_reply', true,
            'can_scan_qr', true,
            'can_disconnect', true,
            'can_create_booking', false
        ),
        'outlets', v_outlets
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_crm_wa_chats(
    p_kode_outlet TEXT,
    p_search      TEXT DEFAULT NULL,
    p_filter      TEXT DEFAULT 'ALL',
    p_limit       INTEGER DEFAULT 100,
    p_offset      INTEGER DEFAULT 0
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid               UUID := auth.uid();
    v_user_role         INTEGER;
    v_user_outlet       TEXT;
    v_requested_outlet  TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
    v_effective_outlet  TEXT;
    v_search            TEXT;
    v_filter            TEXT;
    v_limit             INTEGER;
    v_offset            INTEGER;
    v_chats             JSONB := '[]'::JSONB;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    SELECT
        COALESCE(up.user_role, up.role_user),
        NULLIF(TRIM(up.kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile up
    WHERE up.uid = v_uid
      AND COALESCE(up.is_active, true) = true;

    IF v_requested_outlet = '111' THEN
        IF v_user_role IS NULL OR v_user_role NOT IN (5, 8, 13, 18, 20) THEN
            RAISE EXCEPTION 'Forbidden: role % tidak diizinkan mengakses chat WhatsApp Holding',
                COALESCE(v_user_role::TEXT, 'NULL')
                USING ERRCODE = '42501';
        END IF;
        v_effective_outlet := '111';
    ELSE
        IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 13, 14, 19) THEN
            RAISE EXCEPTION 'Forbidden: role % tidak diizinkan mengakses chat WhatsApp Outlet',
                COALESCE(v_user_role::TEXT, 'NULL')
                USING ERRCODE = '42501';
        END IF;

        IF v_user_role IN (6, 14, 19) THEN
            IF v_user_outlet IS NULL THEN
                RAISE EXCEPTION 'Forbidden: kode_outlet tidak ditemukan pada profil pengguna ini'
                    USING ERRCODE = '42501';
            END IF;
            v_effective_outlet := v_user_outlet;
        ELSE
            v_effective_outlet := v_requested_outlet;
            IF v_effective_outlet IS NULL THEN
                RAISE EXCEPTION 'Kode outlet wajib dipilih' USING ERRCODE = '22023';
            END IF;
        END IF;
    END IF;

    v_search := NULLIF(TRIM(p_search), '');
    v_filter := UPPER(COALESCE(NULLIF(TRIM(p_filter), ''), 'ALL'));
    IF v_filter NOT IN ('ALL', 'UNREAD', 'MEMBER') THEN
        v_filter := 'ALL';
    END IF;
    v_limit  := LEAST(GREATEST(COALESCE(p_limit, 100), 1), 300);
    v_offset := GREATEST(COALESCE(p_offset, 0), 0);

    SELECT COALESCE(
        jsonb_agg(row_json ORDER BY last_message_at DESC),
        '[]'::JSONB
    )
    INTO v_chats
    FROM (
        SELECT
            c.last_message_at,
            jsonb_build_object(
                'id', c.id,
                'kode_outlet', c.kode_outlet,
                'remote_jid', c.remote_jid,
                'remote_lid', c.remote_lid,
                'phone_number', c.phone_number,
                'contact_name', c.contact_name,
                'member_id', COALESCE(c.member_id, m.id),
                'member_code', COALESCE(m.member_code, c.member_code),
                'member_name', COALESCE(m.full_name, c.member_name),
                'member_email', m.email,
                'member_verified', COALESCE(m.phone_otentication, false),
                'member_tier_level', m.tier_level,
                'member_loyalty_points', m.loyalty_points,
                'member_wellness_notes', m.wellness_notes,
                'last_message_preview', c.last_message_preview,
                'last_message_type', c.last_message_type,
                'last_message_from_me', c.last_message_from_me,
                'last_message_at', c.last_message_at,
                'unread_count', c.unread_count,
                'is_archived', c.is_archived
            ) AS row_json
        FROM public.crm_wa_chats c
        LEFT JOIN public.web_members m
            ON m.id = c.member_id
        WHERE c.kode_outlet = v_effective_outlet
          AND c.is_archived = false
          AND (
              v_filter = 'ALL'
              OR (v_filter = 'UNREAD' AND c.unread_count > 0)
              OR (v_filter = 'MEMBER' AND c.member_id IS NOT NULL)
          )
          AND (
              v_search IS NULL
              OR COALESCE(c.contact_name, '') ILIKE '%' || v_search || '%'
              OR COALESCE(c.phone_number, '') ILIKE '%' || v_search || '%'
              OR COALESCE(c.member_code, '') ILIKE '%' || v_search || '%'
              OR COALESCE(m.member_code, '') ILIKE '%' || v_search || '%'
              OR COALESCE(c.member_name, '') ILIKE '%' || v_search || '%'
              OR COALESCE(m.full_name, '') ILIKE '%' || v_search || '%'
              OR COALESCE(c.last_message_preview, '') ILIKE '%' || v_search || '%'
          )
        ORDER BY c.last_message_at DESC
        LIMIT v_limit
        OFFSET v_offset
    ) sub;

    RETURN v_chats;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_crm_wa_chat_read(
    p_chat_id UUID
)
RETURNS BOOLEAN
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid         UUID := auth.uid();
    v_user_role   INTEGER;
    v_user_outlet TEXT;
    v_chat_outlet TEXT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    SELECT
        COALESCE(up.user_role, up.role_user),
        NULLIF(TRIM(up.kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile up
    WHERE up.uid = v_uid
      AND COALESCE(up.is_active, true) = true;

    SELECT kode_outlet
    INTO v_chat_outlet
    FROM public.crm_wa_chats
    WHERE id = p_chat_id;

    IF v_chat_outlet IS NULL THEN
        RETURN false;
    END IF;

    IF v_chat_outlet = '111' THEN
        IF v_user_role IS NULL OR v_user_role NOT IN (5, 8, 13, 18, 20) THEN
            RAISE EXCEPTION 'Forbidden: role % tidak diizinkan menandai pesan Holding telah dibaca',
                COALESCE(v_user_role::TEXT, 'NULL')
                USING ERRCODE = '42501';
        END IF;
    ELSE
        IF v_user_role IS NULL OR v_user_role NOT IN (6, 19) THEN
            RAISE EXCEPTION 'Forbidden: hanya Role 6 atau 19 yang dapat menandai pesan telah dibaca'
                USING ERRCODE = '42501';
        END IF;

        IF v_user_outlet IS NULL OR v_chat_outlet <> v_user_outlet THEN
            RAISE EXCEPTION 'Forbidden: akses lintas outlet ditolak' USING ERRCODE = '42501';
        END IF;
    END IF;

    UPDATE public.crm_wa_chats
    SET unread_count = 0,
        updated_at = now()
    WHERE id = p_chat_id
      AND unread_count > 0;

    RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION public.get_crm_wa_overview() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_crm_wa_holding_overview() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_crm_wa_chats(TEXT, TEXT, TEXT, INTEGER, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_crm_wa_chat_read(UUID) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.get_crm_wa_overview() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_crm_wa_holding_overview() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_crm_wa_chats(TEXT, TEXT, TEXT, INTEGER, INTEGER) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.mark_crm_wa_chat_read(UUID) TO authenticated, service_role;

-- ------------------------------------------------------------------------------
-- C. Inbound-First WhatsApp Verification Table, Indexes & Realtime
-- ------------------------------------------------------------------------------

CREATE INDEX IF NOT EXISTS idx_crm_wa_chats_phone_last_msg
    ON public.crm_wa_chats (phone_number, last_message_at DESC)
    WHERE phone_number IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.web_wa_verification_tokens (
    id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    auth_user_id         UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
    member_id            UUID NOT NULL REFERENCES public.web_members(id) ON DELETE CASCADE,
    phone_wa             TEXT NOT NULL,
    token_code           TEXT NOT NULL UNIQUE,
    target_kode_outlet   TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet),
    target_wa_phone      TEXT NOT NULL,
    routing_reason       TEXT NOT NULL
                             CHECK (routing_reason IN ('EXISTING_OUTLET_CHAT','HOLDING_111','PREFERRED_OUTLET_FALLBACK','CONNECTED_OUTLET_FALLBACK')),
    status               TEXT NOT NULL DEFAULT 'PENDING'
                             CHECK (status IN ('PENDING','VERIFIED','EXPIRED','CANCELLED')),
    sender_phone_wa      TEXT,
    received_kode_outlet TEXT,
    wa_message_id        TEXT,
    expires_at           TIMESTAMPTZ NOT NULL,
    verified_at          TIMESTAMPTZ,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_web_wa_verif_tokens_user_created
    ON public.web_wa_verification_tokens (auth_user_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_web_wa_verif_tokens_pending_code
    ON public.web_wa_verification_tokens (token_code)
    WHERE status = 'PENDING';

CREATE INDEX IF NOT EXISTS idx_web_wa_verif_tokens_phone_status
    ON public.web_wa_verification_tokens (phone_wa, status);

ALTER TABLE public.web_wa_verification_tokens ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.web_wa_verification_tokens FROM PUBLIC, anon, authenticated;
GRANT ALL ON TABLE public.web_wa_verification_tokens TO service_role;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_publication_tables
        WHERE pubname = 'supabase_realtime'
          AND schemaname = 'public'
          AND tablename = 'web_members'
    ) THEN
        ALTER PUBLICATION supabase_realtime ADD TABLE public.web_members;
    END IF;
END $$;

-- ------------------------------------------------------------------------------
-- D. Inbound-First WhatsApp Verification RPCs
-- ------------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.create_wa_verification_token(
    p_phone_wa TEXT
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid               UUID := auth.uid();
    v_norm_phone        TEXT;
    v_member_id         UUID;
    v_phone_verified    BOOLEAN;
    v_preferred_outlet  TEXT;
    v_is_available      BOOLEAN;
    v_recent_count      INTEGER;
    v_last_created_at   TIMESTAMPTZ;
    v_elapsed_sec       DOUBLE PRECISION;
    v_target_outlet     TEXT;
    v_target_name       TEXT;
    v_target_wa         TEXT;
    v_routing_reason    TEXT;
    v_wa_digits         TEXT;
    v_token_code        TEXT;
    v_tries             INTEGER := 0;
    v_expires_at        TIMESTAMPTZ := now() + INTERVAL '10 minutes';
    v_verify_message    TEXT;
    v_wa_link           TEXT;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    v_norm_phone := public.normalize_valid_pos_whatsapp(p_phone_wa);
    IF v_norm_phone IS NULL THEN
        RAISE EXCEPTION 'INVALID_PHONE: Format nomor WhatsApp tidak valid (contoh: 081234567890 atau +6581234567).'
            USING ERRCODE = '22023';
    END IF;

    SELECT
        m.id,
        COALESCE(m.phone_otentication, false),
        NULLIF(TRIM(m.preferred_outlet), '')
    INTO v_member_id, v_phone_verified, v_preferred_outlet
    FROM public.web_members m
    WHERE m.auth_user_id = v_uid;

    IF v_member_id IS NULL THEN
        RAISE EXCEPTION 'MEMBER_NOT_FOUND: Profil member tidak ditemukan.' USING ERRCODE = 'P0002';
    END IF;

    IF v_phone_verified THEN
        RAISE EXCEPTION 'ALREADY_VERIFIED: Nomor WhatsApp Anda sudah terverifikasi dan terkunci.'
            USING ERRCODE = '23505';
    END IF;

    v_is_available := public.check_member_phone_wa_available(v_member_id, v_norm_phone);
    IF NOT COALESCE(v_is_available, false) THEN
        RAISE EXCEPTION 'PHONE_IN_USE: Nomor WhatsApp ini sudah terdaftar pada akun member lain.'
            USING ERRCODE = '23505';
    END IF;

    -- Rate limiting: cooldown 20s and max 10 requests/hour per auth_user_id
    SELECT COUNT(*)::INTEGER, MAX(created_at)
    INTO v_recent_count, v_last_created_at
    FROM public.web_wa_verification_tokens
    WHERE auth_user_id = v_uid
      AND created_at >= now() - INTERVAL '1 hour';

    IF v_recent_count >= 10 THEN
        RAISE EXCEPTION 'RATE_LIMITED: Terlalu banyak permintaan verifikasi. Silakan coba lagi dalam 1 jam.'
            USING ERRCODE = 'P0001';
    END IF;

    IF v_last_created_at IS NOT NULL THEN
        v_elapsed_sec := EXTRACT(EPOCH FROM (now() - v_last_created_at));
        IF v_elapsed_sec < 20 THEN
            RAISE EXCEPTION 'COOLDOWN: Mohon tunggu % detik sebelum membuat kode verifikasi baru.',
                CEIL(20 - v_elapsed_sec)::INTEGER
                USING ERRCODE = 'P0001';
        END IF;
    END IF;

    -- Smart Routing 4-tier:
    -- 1. Latest CONNECTED outlet (non-111) that already chatted with this number
    SELECT c.kode_outlet, o.name_outlet, TRIM(s.wa_phone)
    INTO v_target_outlet, v_target_name, v_target_wa
    FROM public.crm_wa_chats c
    JOIN public.crm_wa_sessions s
        ON s.kode_outlet = c.kode_outlet
    JOIN public.master_outlet o
        ON o.kode_outlet = c.kode_outlet
    WHERE c.kode_outlet <> '111'
      AND c.phone_number = v_norm_phone
      AND s.status = 'CONNECTED'
      AND NULLIF(TRIM(s.wa_phone), '') IS NOT NULL
      AND COALESCE(o.active, false) = true
    ORDER BY c.last_message_at DESC
    LIMIT 1;

    IF v_target_outlet IS NOT NULL THEN
        v_routing_reason := 'EXISTING_OUTLET_CHAT';
    END IF;

    -- 2. Holding '111' if CONNECTED
    IF v_target_outlet IS NULL THEN
        SELECT s.kode_outlet, o.name_outlet, TRIM(s.wa_phone)
        INTO v_target_outlet, v_target_name, v_target_wa
        FROM public.crm_wa_sessions s
        JOIN public.master_outlet o
            ON o.kode_outlet = s.kode_outlet
        WHERE s.kode_outlet = '111'
          AND s.status = 'CONNECTED'
          AND NULLIF(TRIM(s.wa_phone), '') IS NOT NULL
        LIMIT 1;

        IF v_target_outlet IS NOT NULL THEN
            v_routing_reason := 'HOLDING_111';
        END IF;
    END IF;

    -- 3. Preferred outlet fallback (non-111) if CONNECTED
    IF v_target_outlet IS NULL AND v_preferred_outlet IS NOT NULL AND v_preferred_outlet <> '111' THEN
        SELECT s.kode_outlet, o.name_outlet, TRIM(s.wa_phone)
        INTO v_target_outlet, v_target_name, v_target_wa
        FROM public.crm_wa_sessions s
        JOIN public.master_outlet o
            ON o.kode_outlet = s.kode_outlet
        WHERE s.kode_outlet = v_preferred_outlet
          AND s.status = 'CONNECTED'
          AND NULLIF(TRIM(s.wa_phone), '') IS NOT NULL
          AND COALESCE(o.active, false) = true
        LIMIT 1;

        IF v_target_outlet IS NOT NULL THEN
            v_routing_reason := 'PREFERRED_OUTLET_FALLBACK';
        END IF;
    END IF;

    -- 4. Any active CONNECTED outlet fallback (non-111)
    IF v_target_outlet IS NULL THEN
        SELECT s.kode_outlet, o.name_outlet, TRIM(s.wa_phone)
        INTO v_target_outlet, v_target_name, v_target_wa
        FROM public.crm_wa_sessions s
        JOIN public.master_outlet o
            ON o.kode_outlet = s.kode_outlet
        WHERE s.kode_outlet <> '111'
          AND s.status = 'CONNECTED'
          AND NULLIF(TRIM(s.wa_phone), '') IS NOT NULL
          AND COALESCE(o.active, false) = true
        ORDER BY s.last_heartbeat_at DESC NULLS LAST, s.kode_outlet ASC
        LIMIT 1;

        IF v_target_outlet IS NOT NULL THEN
            v_routing_reason := 'CONNECTED_OUTLET_FALLBACK';
        END IF;
    END IF;

    IF v_target_outlet IS NULL OR v_target_wa IS NULL THEN
        RAISE EXCEPTION 'NO_CONNECTED_WA: Layanan verifikasi WhatsApp sedang sementara tidak tersedia. Silakan coba beberapa saat lagi.'
            USING ERRCODE = 'P0001';
    END IF;

    -- Cancel any previous PENDING tokens for this user
    UPDATE public.web_wa_verification_tokens
    SET status = 'CANCELLED'
    WHERE auth_user_id = v_uid
      AND status = 'PENDING';

    -- Generate unique ZEN-XXXXXX token using CSPRNG gen_random_uuid()
    LOOP
        v_tries := v_tries + 1;
        v_token_code := 'ZEN-' || LPAD(
            (ABS(('x' || SUBSTRING(REPLACE(gen_random_uuid()::TEXT, '-', ''), 1, 7))::BIT(28)::INTEGER) % 900000 + 100000)::TEXT,
            6,
            '0'
        );
        EXIT WHEN NOT EXISTS (
            SELECT 1 FROM public.web_wa_verification_tokens WHERE token_code = v_token_code
        ) OR v_tries >= 10;
    END LOOP;

    IF v_tries >= 10 AND EXISTS (
        SELECT 1 FROM public.web_wa_verification_tokens WHERE token_code = v_token_code
    ) THEN
        RAISE EXCEPTION 'TOKEN_GEN_FAILED: Gagal membuat kode verifikasi unik. Silakan coba lagi.'
            USING ERRCODE = 'P0001';
    END IF;

    INSERT INTO public.web_wa_verification_tokens (
        auth_user_id,
        member_id,
        phone_wa,
        token_code,
        target_kode_outlet,
        target_wa_phone,
        routing_reason,
        status,
        expires_at
    ) VALUES (
        v_uid,
        v_member_id,
        v_norm_phone,
        v_token_code,
        v_target_outlet,
        v_target_wa,
        v_routing_reason,
        'PENDING',
        v_expires_at
    );

    -- Build wa.me digits (Indonesian 08... -> 628...)
    v_wa_digits := REGEXP_REPLACE(v_target_wa, '[^0-9]', '', 'g');
    IF v_wa_digits LIKE '08%' THEN
        v_wa_digits := '62' || SUBSTRING(v_wa_digits FROM 2);
    END IF;

    v_verify_message := 'VERIFY ' || v_token_code;
    v_wa_link := 'https://wa.me/' || v_wa_digits || '?text=' || REPLACE(v_verify_message, ' ', '%20');

    RETURN jsonb_build_object(
        'token_code', v_token_code,
        'verify_message', v_verify_message,
        'phone_wa', v_norm_phone,
        'target_kode_outlet', v_target_outlet,
        'target_outlet_name', v_target_name,
        'target_wa_phone', v_target_wa,
        'wa_link', v_wa_link,
        'routing_reason', v_routing_reason,
        'expires_at', v_expires_at,
        'expires_in_seconds', 600
    );
END;
$$;

CREATE OR REPLACE FUNCTION public.complete_inbound_wa_verification(
    p_token_code           TEXT,
    p_sender_phone         TEXT,
    p_received_kode_outlet TEXT,
    p_wa_message_id        TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_token           TEXT := UPPER(TRIM(COALESCE(p_token_code, '')));
    v_sender          TEXT := public.normalize_valid_pos_whatsapp(p_sender_phone);
    v_received_outlet TEXT := NULLIF(TRIM(COALESCE(p_received_kode_outlet, '')), '');
    v_msg_id          TEXT := NULLIF(TRIM(COALESCE(p_wa_message_id, '')), '');
    v_row             public.web_wa_verification_tokens%ROWTYPE;
    v_expected_phone  TEXT;
    v_is_available    BOOLEAN;
    v_member_name     TEXT;
    v_prev_pref       TEXT;
    v_autofill_outlet TEXT := NULL;
    v_autofill_name   TEXT := NULL;
    v_reply_text      TEXT;
BEGIN
    IF v_token = '' THEN
        RETURN jsonb_build_object('handled', false, 'status', 'NOT_FOUND', 'reply_text', '');
    END IF;

    SELECT *
    INTO v_row
    FROM public.web_wa_verification_tokens
    WHERE token_code = v_token
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('handled', false, 'status', 'NOT_FOUND', 'reply_text', '');
    END IF;

    v_expected_phone := public.normalize_valid_pos_whatsapp(v_row.phone_wa);

    IF v_row.status = 'VERIFIED' THEN
        RETURN jsonb_build_object(
            'handled', true,
            'status', 'ALREADY_VERIFIED',
            'reply_text', CASE
                WHEN v_sender IS NOT NULL AND v_sender = v_expected_phone
                    THEN 'Halo, kode verifikasi ini sudah berhasil digunakan sebelumnya dan nomor WhatsApp Anda sudah terverifikasi di Zen Members App.'
                ELSE ''
            END
        );
    END IF;

    IF v_row.status = 'CANCELLED' THEN
        RETURN jsonb_build_object(
            'handled', true,
            'status', 'CANCELLED',
            'reply_text', 'Halo, kode verifikasi ini sudah digantikan oleh kode terbaru. Silakan kirim kode terbaru yang tampil di Zen Members App.'
        );
    END IF;

    IF v_row.status = 'EXPIRED' OR v_row.expires_at < now() THEN
        UPDATE public.web_wa_verification_tokens
        SET status = 'EXPIRED',
            received_kode_outlet = COALESCE(v_received_outlet, received_kode_outlet),
            wa_message_id = COALESCE(v_msg_id, wa_message_id)
        WHERE id = v_row.id;

        RETURN jsonb_build_object(
            'handled', true,
            'status', 'EXPIRED',
            'reply_text', 'Maaf, kode verifikasi Anda sudah kedaluwarsa (melewati 10 menit). Silakan kembali ke Zen Members App dan tekan "Verifikasi via WhatsApp" untuk membuat kode baru.'
        );
    END IF;

    IF v_sender IS NULL THEN
        RETURN jsonb_build_object(
            'handled', true,
            'status', 'SENDER_UNRESOLVED',
            'reply_text', 'Maaf, sistem kami belum dapat mengenali nomor WhatsApp pengirim secara otomatis. Silakan pastikan nomor WhatsApp Anda terlihat lalu coba lagi.'
        );
    END IF;

    -- Strict Match (Option A): sender phone MUST exactly match the number entered in the app
    IF v_sender <> v_expected_phone THEN
        UPDATE public.web_wa_verification_tokens
        SET sender_phone_wa = v_sender,
            received_kode_outlet = v_received_outlet,
            wa_message_id = v_msg_id
        WHERE id = v_row.id;

        RETURN jsonb_build_object(
            'handled', true,
            'status', 'PHONE_MISMATCH',
            'reply_text', format(
                'Maaf, verifikasi belum berhasil. Anda mengirim dari nomor %s, sedangkan nomor yang didaftarkan di Zen Members App adalah %s. Mohon perbaiki nomor di aplikasi (atau kirim ulang dari nomor yang sesuai) lalu ulangi verifikasi.',
                v_sender,
                v_expected_phone
            )
        );
    END IF;

    -- Race-safe uniqueness check
    v_is_available := public.check_member_phone_wa_available(v_row.member_id, v_sender);
    IF NOT COALESCE(v_is_available, false) THEN
        UPDATE public.web_wa_verification_tokens
        SET status = 'CANCELLED',
            sender_phone_wa = v_sender,
            received_kode_outlet = v_received_outlet,
            wa_message_id = v_msg_id
        WHERE id = v_row.id;

        RETURN jsonb_build_object(
            'handled', true,
            'status', 'PHONE_IN_USE',
            'reply_text', 'Maaf, nomor WhatsApp ini sudah terdaftar pada akun Zen Members lain. Silakan gunakan nomor WhatsApp berbeda.'
        );
    END IF;

    SELECT
        COALESCE(NULLIF(TRIM(m.full_name), ''), 'Member'),
        NULLIF(TRIM(m.preferred_outlet), '')
    INTO v_member_name, v_prev_pref
    FROM public.web_members m
    WHERE m.id = v_row.member_id
    FOR UPDATE;

    -- Auto-fill preferred_outlet ONLY when empty AND received at a branch outlet (<> '111')
    IF v_prev_pref IS NULL AND v_received_outlet IS NOT NULL AND v_received_outlet <> '111' THEN
        SELECT o.kode_outlet, o.name_outlet
        INTO v_autofill_outlet, v_autofill_name
        FROM public.master_outlet o
        WHERE o.kode_outlet = v_received_outlet
          AND COALESCE(o.active, false) = true
        LIMIT 1;
    END IF;

    -- Satisfy trg_web_members_lock_verified_phone even when called via sb_secret_...
    PERFORM set_config('request.jwt.claim.role', 'service_role', true);

    UPDATE public.web_members
    SET phone_wa = v_sender,
        phone_otentication = true,
        preferred_outlet = COALESCE(NULLIF(TRIM(preferred_outlet), ''), v_autofill_outlet),
        update_at = now()
    WHERE id = v_row.member_id;

    UPDATE public.web_wa_verification_tokens
    SET status = 'VERIFIED',
        verified_at = now(),
        sender_phone_wa = v_sender,
        received_kode_outlet = v_received_outlet,
        wa_message_id = v_msg_id
    WHERE id = v_row.id;

    UPDATE public.web_wa_verification_tokens
    SET status = 'CANCELLED'
    WHERE member_id = v_row.member_id
      AND id <> v_row.id
      AND status = 'PENDING';

    IF v_autofill_name IS NOT NULL THEN
        v_reply_text := format(
            'Halo %s, nomor WhatsApp Anda (%s) berhasil diverifikasi untuk Zen Members App. Cabang favorit Anda telah diatur ke %s. Silakan kembali ke aplikasi untuk menikmati fitur booking dan struk digital.',
            v_member_name,
            v_sender,
            v_autofill_name
        );
    ELSE
        v_reply_text := format(
            'Halo %s, nomor WhatsApp Anda (%s) berhasil diverifikasi untuk Zen Members App. Silakan kembali ke aplikasi untuk menikmati fitur booking dan struk digital.',
            v_member_name,
            v_sender
        );
    END IF;

    RETURN jsonb_build_object(
        'handled', true,
        'status', 'VERIFIED',
        'member_id', v_row.member_id,
        'phone_wa', v_sender,
        'preferred_outlet_autofilled', v_autofill_outlet,
        'reply_text', v_reply_text
    );
END;
$$;

REVOKE ALL ON FUNCTION public.create_wa_verification_token(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.create_wa_verification_token(TEXT) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.complete_inbound_wa_verification(TEXT, TEXT, TEXT, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.complete_inbound_wa_verification(TEXT, TEXT, TEXT, TEXT) TO service_role;
