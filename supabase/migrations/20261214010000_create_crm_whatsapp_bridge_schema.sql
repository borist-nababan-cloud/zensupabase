-- ==============================================================================
-- Migration: Create CRM WhatsApp Outlet Bridge Schema, Storage, RLS & RPCs
-- Date: 2026-12-14
-- Purpose:
--   Self-hosted multi-outlet WhatsApp bridge (`whatsmeow` Go service) integrated
--   into WHM App under CRM > WhatsApp Outlet with strict RBAC:
--     - Allowed Roles (strict): [5, 6, 8, 13, 14, 19]
--     - Role 19 (reception): Locked own outlet; Read, Reply, Scan QR, Disconnect, Booking
--     - Role 6  (outlet_admin): Locked own outlet; Read, Reply, Mark Read (No QR/Disconnect/Booking)
--     - Role 14 (auditor): Locked own outlet; Read-Only
--     - Role 5, 13: Multi-outlet selector; Read-Only
--     - Role 8 (SUPERUSER): Multi-outlet selector; Read-Only chat, CAN Disconnect any outlet
-- ==============================================================================

-- 1. Private Storage Bucket `crm-wa-media` (max 5 MB)
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES (
    'crm-wa-media',
    'crm-wa-media',
    false,
    5242880,
    ARRAY[
        'image/jpeg',
        'image/png',
        'image/webp',
        'image/gif',
        'application/pdf',
        'application/msword',
        'application/vnd.openxmlformats-officedocument.wordprocessingml.document',
        'application/vnd.ms-excel',
        'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
        'text/plain'
    ]
)
ON CONFLICT (id) DO UPDATE SET
    public = EXCLUDED.public,
    file_size_limit = EXCLUDED.file_size_limit,
    allowed_mime_types = EXCLUDED.allowed_mime_types;

-- Storage RLS policies for crm-wa-media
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
                  COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                  OR (
                      COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                      AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                      AND (storage.foldername(name))[1] = TRIM(up.kode_outlet)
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
              AND COALESCE(up.user_role, up.role_user) IN (6, 19)
              AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
              AND (storage.foldername(name))[1] = TRIM(up.kode_outlet)
        )
    );

-- 2. Tables (`crm_wa_*` namespace)
CREATE TABLE IF NOT EXISTS public.crm_wa_sessions (
    kode_outlet          TEXT PRIMARY KEY REFERENCES public.master_outlet(kode_outlet) ON DELETE CASCADE,
    status               TEXT NOT NULL DEFAULT 'DISCONNECTED'
                             CHECK (status IN ('DISCONNECTED','QR_REQUIRED','CONNECTING','CONNECTED','RECONNECTING','ERROR')),
    wa_jid               TEXT,
    wa_phone             TEXT,
    wa_push_name         TEXT,
    last_connected_at    TIMESTAMPTZ,
    last_disconnected_at TIMESTAMPTZ,
    last_heartbeat_at    TIMESTAMPTZ,
    last_error           TEXT,
    connected_by         UUID,
    connected_by_name    TEXT,
    disconnected_by      UUID,
    disconnected_by_name TEXT,
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.crm_wa_session_qr (
    kode_outlet TEXT PRIMARY KEY REFERENCES public.master_outlet(kode_outlet) ON DELETE CASCADE,
    qr_code     TEXT NOT NULL,
    expires_at  TIMESTAMPTZ,
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.crm_wa_chats (
    id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet           TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet) ON DELETE CASCADE,
    remote_jid            TEXT NOT NULL,
    remote_lid            TEXT,
    phone_number          TEXT,
    contact_name          TEXT,
    member_id             UUID REFERENCES public.web_members(id) ON DELETE SET NULL,
    member_code           TEXT,
    member_name           TEXT,
    last_message_preview  TEXT,
    last_message_type     TEXT NOT NULL DEFAULT 'text',
    last_message_from_me  BOOLEAN NOT NULL DEFAULT false,
    last_message_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    unread_count          INTEGER NOT NULL DEFAULT 0,
    is_archived           BOOLEAN NOT NULL DEFAULT false,
    created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_crm_wa_chats_outlet_jid UNIQUE (kode_outlet, remote_jid)
);

CREATE TABLE IF NOT EXISTS public.crm_wa_messages (
    id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    chat_id              UUID NOT NULL REFERENCES public.crm_wa_chats(id) ON DELETE CASCADE,
    kode_outlet          TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet) ON DELETE CASCADE,
    wa_message_id        TEXT NOT NULL,
    direction            TEXT NOT NULL CHECK (direction IN ('INBOUND','OUTBOUND')),
    from_me              BOOLEAN NOT NULL DEFAULT false,
    message_type         TEXT NOT NULL DEFAULT 'text'
                             CHECK (message_type IN ('text','image','document','audio','video','sticker','location','other')),
    body                 TEXT,
    media_path           TEXT,
    media_mime           TEXT,
    media_filename       TEXT,
    media_size           BIGINT,
    quoted_wa_message_id TEXT,
    quoted_preview       TEXT,
    status               TEXT NOT NULL DEFAULT 'RECEIVED'
                             CHECK (status IN ('PENDING','SENT','DELIVERED','READ','FAILED','RECEIVED')),
    sent_by_source       TEXT NOT NULL DEFAULT 'CUSTOMER'
                             CHECK (sent_by_source IN ('CUSTOMER','WHM','PHONE','SYSTEM')),
    sent_by_user_id      UUID,
    sent_by_name         TEXT,
    sent_by_role         INTEGER,
    message_timestamp    TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_crm_wa_messages_outlet_msg UNIQUE (kode_outlet, wa_message_id)
);

CREATE TABLE IF NOT EXISTS public.crm_wa_audit_logs (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet) ON DELETE CASCADE,
    action      TEXT NOT NULL CHECK (action IN ('REQUEST_QR','CONNECTED','DISCONNECTED','LOGGED_OUT','SEND_FAILED')),
    actor_uid   UUID,
    actor_name  TEXT,
    actor_role  INTEGER,
    details     JSONB NOT NULL DEFAULT '{}'::JSONB,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Indexes
CREATE INDEX IF NOT EXISTS idx_crm_wa_chats_outlet_last_msg
    ON public.crm_wa_chats (kode_outlet, last_message_at DESC);

CREATE INDEX IF NOT EXISTS idx_crm_wa_chats_outlet_lid
    ON public.crm_wa_chats (kode_outlet, remote_lid)
    WHERE remote_lid IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_crm_wa_chats_outlet_phone
    ON public.crm_wa_chats (kode_outlet, phone_number)
    WHERE phone_number IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_crm_wa_messages_chat_ts
    ON public.crm_wa_messages (chat_id, message_timestamp DESC);

CREATE INDEX IF NOT EXISTS idx_crm_wa_messages_outlet_ts
    ON public.crm_wa_messages (kode_outlet, message_timestamp DESC);

CREATE INDEX IF NOT EXISTS idx_crm_wa_audit_logs_outlet_ts
    ON public.crm_wa_audit_logs (kode_outlet, created_at DESC);

-- 3. Triggers (`updated_at` & automatic `web_members` lookup)
CREATE OR REPLACE FUNCTION public.fn_crm_wa_touch_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_wa_sessions_updated_at ON public.crm_wa_sessions;
CREATE TRIGGER trg_crm_wa_sessions_updated_at
    BEFORE UPDATE ON public.crm_wa_sessions
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_crm_wa_touch_updated_at();

DROP TRIGGER IF EXISTS trg_crm_wa_session_qr_updated_at ON public.crm_wa_session_qr;
CREATE TRIGGER trg_crm_wa_session_qr_updated_at
    BEFORE UPDATE ON public.crm_wa_session_qr
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_crm_wa_touch_updated_at();

DROP TRIGGER IF EXISTS trg_crm_wa_chats_updated_at ON public.crm_wa_chats;
CREATE TRIGGER trg_crm_wa_chats_updated_at
    BEFORE UPDATE ON public.crm_wa_chats
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_crm_wa_touch_updated_at();

CREATE OR REPLACE FUNCTION public.fn_crm_wa_chats_link_member()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_norm_phone TEXT;
    v_member_id  UUID;
    v_member_code TEXT;
    v_member_name TEXT;
BEGIN
    IF NULLIF(TRIM(COALESCE(NEW.phone_number, '')), '') IS NOT NULL THEN
        v_norm_phone := public.normalize_valid_pos_whatsapp(NEW.phone_number);
        IF v_norm_phone IS NOT NULL THEN
            NEW.phone_number := v_norm_phone;
        ELSE
            NEW.phone_number := TRIM(NEW.phone_number);
        END IF;
    ELSE
        NEW.phone_number := NULL;
    END IF;

    IF NEW.member_id IS NULL AND NEW.phone_number IS NOT NULL THEN
        SELECT m.id, m.member_code, m.full_name
        INTO v_member_id, v_member_code, v_member_name
        FROM public.web_members m
        WHERE m.active = true
          AND public.normalize_valid_pos_whatsapp(m.phone_wa) = NEW.phone_number
        ORDER BY COALESCE(m.phone_otentication, false) DESC, m.created_at ASC
        LIMIT 1;

        IF FOUND THEN
            NEW.member_id   := v_member_id;
            NEW.member_code := v_member_code;
            NEW.member_name := v_member_name;
        END IF;
    END IF;

    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_crm_wa_chats_link_member ON public.crm_wa_chats;
CREATE TRIGGER trg_crm_wa_chats_link_member
    BEFORE INSERT OR UPDATE ON public.crm_wa_chats
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_crm_wa_chats_link_member();

-- 4. Security Grants & Row Level Security
ALTER TABLE public.crm_wa_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_wa_session_qr ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_wa_chats ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_wa_messages ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.crm_wa_audit_logs ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON TABLE public.crm_wa_sessions FROM PUBLIC, anon;
REVOKE ALL ON TABLE public.crm_wa_session_qr FROM PUBLIC, anon;
REVOKE ALL ON TABLE public.crm_wa_chats FROM PUBLIC, anon;
REVOKE ALL ON TABLE public.crm_wa_messages FROM PUBLIC, anon;
REVOKE ALL ON TABLE public.crm_wa_audit_logs FROM PUBLIC, anon;

GRANT SELECT ON TABLE public.crm_wa_sessions TO authenticated;
GRANT SELECT ON TABLE public.crm_wa_session_qr TO authenticated;
GRANT SELECT ON TABLE public.crm_wa_chats TO authenticated;
GRANT SELECT ON TABLE public.crm_wa_messages TO authenticated;
GRANT SELECT ON TABLE public.crm_wa_audit_logs TO authenticated;

GRANT ALL ON TABLE public.crm_wa_sessions TO service_role;
GRANT ALL ON TABLE public.crm_wa_session_qr TO service_role;
GRANT ALL ON TABLE public.crm_wa_chats TO service_role;
GRANT ALL ON TABLE public.crm_wa_messages TO service_role;
GRANT ALL ON TABLE public.crm_wa_audit_logs TO service_role;

-- RLS SELECT policies for sessions, chats, messages, audit logs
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
                  COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                  OR (
                      COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                      AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                      AND TRIM(up.kode_outlet) = public.crm_wa_sessions.kode_outlet
                  )
              )
        )
    );

-- STRICT QR isolation: ONLY Role 19 (reception) for their own outlet
DROP POLICY IF EXISTS "CRM WA session QR strict Role 19 own outlet" ON public.crm_wa_session_qr;
CREATE POLICY "CRM WA session QR strict Role 19 own outlet"
    ON public.crm_wa_session_qr
    FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND COALESCE(up.is_active, true) = true
              AND COALESCE(up.user_role, up.role_user) = 19
              AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
              AND TRIM(up.kode_outlet) = public.crm_wa_session_qr.kode_outlet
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
                  COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                  OR (
                      COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                      AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                      AND TRIM(up.kode_outlet) = public.crm_wa_chats.kode_outlet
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
                  COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                  OR (
                      COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                      AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                      AND TRIM(up.kode_outlet) = public.crm_wa_messages.kode_outlet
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
                  COALESCE(up.user_role, up.role_user) IN (5, 8, 13)
                  OR (
                      COALESCE(up.user_role, up.role_user) IN (6, 14, 19)
                      AND NULLIF(TRIM(up.kode_outlet), '') IS NOT NULL
                      AND TRIM(up.kode_outlet) = public.crm_wa_audit_logs.kode_outlet
                  )
              )
        )
    );

-- Add tables to supabase_realtime publication safely
DO $$
DECLARE
    v_tbl TEXT;
BEGIN
    FOREACH v_tbl IN ARRAY ARRAY['crm_wa_sessions', 'crm_wa_session_qr', 'crm_wa_chats', 'crm_wa_messages']
    LOOP
        IF NOT EXISTS (
            SELECT 1
            FROM pg_publication_tables
            WHERE pubname = 'supabase_realtime'
              AND schemaname = 'public'
              AND tablename = v_tbl
        ) THEN
            EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', v_tbl);
        END IF;
    END LOOP;
END $$;

-- 5. SECURITY DEFINER RPCs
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
        (v_is_multi_outlet AND COALESCE(o.active, false) = true)
        OR (NOT v_is_multi_outlet AND o.kode_outlet = v_locked_outlet)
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
        v_effective_outlet := NULLIF(TRIM(p_kode_outlet), '');
        IF v_effective_outlet IS NULL THEN
            RAISE EXCEPTION 'Kode outlet wajib dipilih' USING ERRCODE = '22023';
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

    IF v_user_role IS NULL OR v_user_role NOT IN (6, 19) THEN
        RAISE EXCEPTION 'Forbidden: hanya Role 6 atau 19 yang dapat menandai pesan telah dibaca'
            USING ERRCODE = '42501';
    END IF;

    SELECT kode_outlet
    INTO v_chat_outlet
    FROM public.crm_wa_chats
    WHERE id = p_chat_id;

    IF v_chat_outlet IS NULL THEN
        RETURN false;
    END IF;

    IF v_user_outlet IS NULL OR v_chat_outlet <> v_user_outlet THEN
        RAISE EXCEPTION 'Forbidden: akses lintas outlet ditolak' USING ERRCODE = '42501';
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
REVOKE ALL ON FUNCTION public.get_crm_wa_chats(TEXT, TEXT, TEXT, INTEGER, INTEGER) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_crm_wa_chat_read(UUID) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.get_crm_wa_overview() TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_crm_wa_chats(TEXT, TEXT, TEXT, INTEGER, INTEGER) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.mark_crm_wa_chat_read(UUID) TO authenticated, service_role;
