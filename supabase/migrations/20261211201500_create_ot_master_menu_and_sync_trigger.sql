-- ============================================================================
-- Migration: 20261211201500_create_ot_master_menu_and_sync_trigger.sql
-- Purpose  : Create public.ot_master_menu synced automatically from POS
--            ot_pos_trans_detail (trans_type_id IN ('BA', 'BJ')) via trigger +
--            one-time backfill, with strict RBAC RLS and SECURITY DEFINER RPCs
--            for WHM App (POS > Master Menu, Roles [5, 6, 8, 10, 18]).
-- ============================================================================

-- 1. Table Definition
CREATE TABLE IF NOT EXISTS public.ot_master_menu (
    id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet     TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet) ON UPDATE CASCADE,
    menuid          TEXT NOT NULL UNIQUE,
    local_menu_id   TEXT NOT NULL,
    menuname        TEXT NOT NULL,
    trans_type_id   TEXT NOT NULL CHECK (trans_type_id IN ('BA', 'BJ')),
    type_jasa       TEXT NULL CHECK (type_jasa IS NULL OR type_jasa IN ('BM', 'RF')),
    harga           DOUBLE PRECISION NOT NULL DEFAULT 0,
    lama            INTEGER NULL,
    web_menu        UUID NULL REFERENCES public.web_services(id) ON DELETE SET NULL,
    active          BOOLEAN NOT NULL DEFAULT true,
    last_price_date DATE NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_by      UUID NULL,
    update_at       TIMESTAMPTZ NULL
);

CREATE INDEX IF NOT EXISTS idx_ot_master_menu_outlet
    ON public.ot_master_menu (kode_outlet, active, trans_type_id);

CREATE INDEX IF NOT EXISTS idx_ot_master_menu_web_menu
    ON public.ot_master_menu (web_menu)
    WHERE web_menu IS NOT NULL;

CREATE INDEX IF NOT EXISTS idx_ot_master_menu_type_jasa
    ON public.ot_master_menu (kode_outlet, type_jasa);

CREATE INDEX IF NOT EXISTS idx_ot_master_menu_local_id
    ON public.ot_master_menu (kode_outlet, local_menu_id);

-- 2. Trigger Function: Auto-sync ot_pos_trans_detail (BA / BJ) -> ot_master_menu
CREATE OR REPLACE FUNCTION public.fn_sync_ot_master_menu_from_pos_detail()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_outlet        TEXT;
    v_local_id      TEXT;
    v_name          TEXT;
    v_menuid        TEXT;
    v_type_jasa     TEXT;
    v_harga         DOUBLE PRECISION;
    v_lama          INTEGER;
    v_tx_date       DATE;
BEGIN
    IF NEW.trans_type_id NOT IN ('BA', 'BJ') THEN
        RETURN NEW;
    END IF;

    v_outlet   := NULLIF(TRIM(NEW.kode_outlet), '');
    v_local_id := NULLIF(TRIM(NEW.produk_jasa_id), '');
    v_name     := NULLIF(TRIM(NEW.produk_jasa_nama), '');

    IF v_outlet IS NULL OR v_local_id IS NULL OR v_name IS NULL THEN
        RETURN NEW;
    END IF;

    -- Smart prefix: do not double-prefix if local produk_jasa_id already starts with "<kode_outlet>."
    IF v_local_id LIKE v_outlet || '.%' THEN
        v_menuid := v_local_id;
    ELSE
        v_menuid := v_outlet || '.' || v_local_id;
    END IF;

    v_type_jasa := CASE
        WHEN UPPER(TRIM(COALESCE(NEW.jenis_jasa_id, ''))) IN ('BM', 'RF')
            THEN UPPER(TRIM(NEW.jenis_jasa_id))
        ELSE NULL
    END;

    v_harga := COALESCE(NEW.price, 0)::DOUBLE PRECISION;
    v_lama  := CASE WHEN COALESCE(NEW.lama, 0) > 0 THEN NEW.lama ELSE NULL END;
    v_tx_date := COALESCE(NEW.tanggal, (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Jakarta')::DATE);

    INSERT INTO public.ot_master_menu (
        kode_outlet,
        menuid,
        local_menu_id,
        menuname,
        trans_type_id,
        type_jasa,
        harga,
        lama,
        active,
        last_price_date
    )
    VALUES (
        v_outlet,
        v_menuid,
        v_local_id,
        v_name,
        NEW.trans_type_id,
        v_type_jasa,
        v_harga,
        v_lama,
        true,
        v_tx_date
    )
    ON CONFLICT (menuid) DO UPDATE SET
        menuname = CASE
            WHEN public.ot_master_menu.last_price_date IS NULL
              OR EXCLUDED.last_price_date >= public.ot_master_menu.last_price_date
            THEN EXCLUDED.menuname
            ELSE public.ot_master_menu.menuname
        END,
        trans_type_id = CASE
            WHEN public.ot_master_menu.last_price_date IS NULL
              OR EXCLUDED.last_price_date >= public.ot_master_menu.last_price_date
            THEN EXCLUDED.trans_type_id
            ELSE public.ot_master_menu.trans_type_id
        END,
        harga = CASE
            WHEN EXCLUDED.harga > 0
             AND (
                 public.ot_master_menu.last_price_date IS NULL
                 OR EXCLUDED.last_price_date >= public.ot_master_menu.last_price_date
             )
            THEN EXCLUDED.harga
            ELSE public.ot_master_menu.harga
        END,
        type_jasa = COALESCE(EXCLUDED.type_jasa, public.ot_master_menu.type_jasa),
        lama      = COALESCE(EXCLUDED.lama, public.ot_master_menu.lama),
        last_price_date = GREATEST(
            COALESCE(public.ot_master_menu.last_price_date, EXCLUDED.last_price_date),
            EXCLUDED.last_price_date
        )
    WHERE
        (
            (public.ot_master_menu.last_price_date IS NULL OR EXCLUDED.last_price_date >= public.ot_master_menu.last_price_date)
            AND (
                public.ot_master_menu.menuname IS DISTINCT FROM EXCLUDED.menuname
                OR public.ot_master_menu.trans_type_id IS DISTINCT FROM EXCLUDED.trans_type_id
                OR (EXCLUDED.harga > 0 AND public.ot_master_menu.harga IS DISTINCT FROM EXCLUDED.harga)
            )
        )
        OR (EXCLUDED.type_jasa IS NOT NULL AND public.ot_master_menu.type_jasa IS DISTINCT FROM EXCLUDED.type_jasa)
        OR (EXCLUDED.lama IS NOT NULL AND public.ot_master_menu.lama IS DISTINCT FROM EXCLUDED.lama)
        OR (public.ot_master_menu.last_price_date IS NULL OR EXCLUDED.last_price_date > public.ot_master_menu.last_price_date);

    RETURN NEW;
EXCEPTION
    WHEN OTHERS THEN
        -- Fail-safe: never block SyncAgent POS ingestion if master menu sync encounters an anomaly
        RAISE WARNING '[ot_master_menu_sync] %', SQLERRM;
        RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_sync_ot_master_menu_from_pos_detail ON public.ot_pos_trans_detail;
CREATE TRIGGER trg_sync_ot_master_menu_from_pos_detail
    AFTER INSERT OR UPDATE ON public.ot_pos_trans_detail
    FOR EACH ROW
    WHEN (NEW.trans_type_id IN ('BA', 'BJ'))
    EXECUTE FUNCTION public.fn_sync_ot_master_menu_from_pos_detail();

-- 3. One-Time Idempotent Historical Backfill from ot_pos_trans_detail
WITH normalized_pos AS (
    SELECT
        d.id,
        TRIM(d.kode_outlet) AS kode_outlet,
        TRIM(d.produk_jasa_id) AS local_menu_id,
        CASE
            WHEN TRIM(d.produk_jasa_id) LIKE TRIM(d.kode_outlet) || '.%'
                THEN TRIM(d.produk_jasa_id)
            ELSE TRIM(d.kode_outlet) || '.' || TRIM(d.produk_jasa_id)
        END AS menuid,
        TRIM(d.produk_jasa_nama) AS menuname,
        d.trans_type_id,
        CASE
            WHEN UPPER(TRIM(COALESCE(d.jenis_jasa_id, ''))) IN ('BM', 'RF')
                THEN UPPER(TRIM(d.jenis_jasa_id))
            ELSE NULL
        END AS type_jasa,
        COALESCE(d.price, 0)::DOUBLE PRECISION AS harga,
        CASE WHEN COALESCE(d.lama, 0) > 0 THEN d.lama ELSE NULL END AS lama,
        COALESCE(d.tanggal, (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Jakarta')::DATE) AS tx_date
    FROM public.ot_pos_trans_detail d
    INNER JOIN public.master_outlet mo
        ON mo.kode_outlet = TRIM(d.kode_outlet)
    WHERE d.trans_type_id IN ('BA', 'BJ')
      AND NULLIF(TRIM(d.kode_outlet), '') IS NOT NULL
      AND NULLIF(TRIM(d.produk_jasa_id), '') IS NOT NULL
      AND NULLIF(TRIM(d.produk_jasa_nama), '') IS NOT NULL
),
latest_row AS (
    SELECT DISTINCT ON (menuid)
        kode_outlet,
        menuid,
        local_menu_id,
        menuname,
        trans_type_id,
        harga,
        lama,
        tx_date AS last_price_date
    FROM normalized_pos
    ORDER BY menuid, tx_date DESC NULLS LAST, (harga > 0) DESC, id DESC
),
latest_type_jasa AS (
    SELECT DISTINCT ON (menuid)
        menuid,
        type_jasa
    FROM normalized_pos
    WHERE type_jasa IS NOT NULL
    ORDER BY menuid, tx_date DESC NULLS LAST, id DESC
)
INSERT INTO public.ot_master_menu (
    kode_outlet,
    menuid,
    local_menu_id,
    menuname,
    trans_type_id,
    type_jasa,
    harga,
    lama,
    active,
    last_price_date
)
SELECT
    lr.kode_outlet,
    lr.menuid,
    lr.local_menu_id,
    lr.menuname,
    lr.trans_type_id,
    ltj.type_jasa,
    lr.harga,
    lr.lama,
    true,
    lr.last_price_date
FROM latest_row lr
LEFT JOIN latest_type_jasa ltj
    ON ltj.menuid = lr.menuid
ON CONFLICT (menuid) DO NOTHING;

-- 4. Row Level Security (Strict Roles [5, 6, 8, 10, 18]; Direct Writes Blocked)
ALTER TABLE public.ot_master_menu ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.ot_master_menu FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.ot_master_menu TO service_role;
GRANT SELECT ON public.ot_master_menu TO authenticated;

DROP POLICY IF EXISTS "Allow authorized roles read ot_master_menu" ON public.ot_master_menu;
CREATE POLICY "Allow authorized roles read ot_master_menu"
    ON public.ot_master_menu
    FOR SELECT
    TO authenticated
    USING (
        EXISTS (
            SELECT 1
            FROM public.users_profile up
            WHERE up.uid = auth.uid()
              AND (
                  COALESCE(up.user_role, up.role_user) IN (5, 8, 18)
                  OR (
                      COALESCE(up.user_role, up.role_user) IN (6, 10)
                      AND up.kode_outlet = ot_master_menu.kode_outlet
                  )
              )
        )
    );

-- 5. RPC 1: Read Master Menus with Outlet Locking & Summary
CREATE OR REPLACE FUNCTION public.get_ot_master_menus(
    p_kode_outlet TEXT DEFAULT NULL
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
    v_is_outlet_locked  BOOLEAN := false;
    v_locked_outlet     TEXT := NULL;
    v_effective_outlet  TEXT := NULL;
    v_summary           JSONB;
    v_rows              JSONB;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    SELECT
        COALESCE(up.user_role, up.role_user),
        NULLIF(TRIM(up.kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile up
    WHERE up.uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 10, 18) THEN
        RAISE EXCEPTION 'Forbidden: role % is not authorized for POS Master Menu', COALESCE(v_user_role::TEXT, 'NULL')
            USING ERRCODE = '42501';
    END IF;

    IF v_user_role IN (6, 10) THEN
        IF v_user_outlet IS NULL THEN
            RAISE EXCEPTION 'Forbidden: outlet assignment missing for user' USING ERRCODE = '42501';
        END IF;
        v_is_outlet_locked := true;
        v_locked_outlet    := v_user_outlet;
        v_effective_outlet := v_user_outlet;
    ELSE
        v_effective_outlet := NULLIF(TRIM(p_kode_outlet), '');
        IF UPPER(COALESCE(v_effective_outlet, '')) = 'ALL' THEN
            v_effective_outlet := NULL;
        END IF;
    END IF;

    SELECT jsonb_build_object(
        'total',    COUNT(*),
        'active',   COUNT(*) FILTER (WHERE m.active = true),
        'inactive', COUNT(*) FILTER (WHERE m.active = false),
        'linked',   COUNT(*) FILTER (WHERE m.web_menu IS NOT NULL),
        'unlinked', COUNT(*) FILTER (WHERE m.web_menu IS NULL)
    )
    INTO v_summary
    FROM public.ot_master_menu m
    WHERE v_effective_outlet IS NULL OR m.kode_outlet = v_effective_outlet;

    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id',                   m.id,
                'kode_outlet',          m.kode_outlet,
                'name_outlet',          mo.name_outlet,
                'menuid',               m.menuid,
                'local_menu_id',        m.local_menu_id,
                'menuname',             m.menuname,
                'trans_type_id',        m.trans_type_id,
                'type_jasa',            m.type_jasa,
                'harga',                m.harga,
                'lama',                 m.lama,
                'web_menu',             m.web_menu,
                'web_service_code',     ws.service_code,
                'web_service_name',     ws.name,
                'web_service_category', ws.category,
                'web_service_duration', ws.duration_minutes,
                'web_service_active',   ws.active,
                'active',               m.active,
                'last_price_date',      m.last_price_date,
                'created_at',           m.created_at,
                'updated_by',           m.updated_by,
                'updated_by_name',      COALESCE(up_upd.full_name, up_upd.email),
                'update_at',            m.update_at
            )
            ORDER BY m.kode_outlet ASC, m.trans_type_id ASC, m.menuname ASC, m.menuid ASC
        ),
        '[]'::jsonb
    )
    INTO v_rows
    FROM public.ot_master_menu m
    LEFT JOIN public.master_outlet mo
        ON mo.kode_outlet = m.kode_outlet
    LEFT JOIN public.web_services ws
        ON ws.id = m.web_menu
    LEFT JOIN public.users_profile up_upd
        ON up_upd.uid = m.updated_by
    WHERE v_effective_outlet IS NULL OR m.kode_outlet = v_effective_outlet;

    RETURN jsonb_build_object(
        'is_outlet_locked', v_is_outlet_locked,
        'locked_outlet',    v_locked_outlet,
        'summary',          v_summary,
        'rows',             v_rows
    );
END;
$$;

-- 6. RPC 2: Restricted Update (ONLY web_menu & active, with Outlet & FK Enforcement)
CREATE OR REPLACE FUNCTION public.update_ot_master_menu(
    p_id        UUID,
    p_web_menu  UUID DEFAULT NULL,
    p_active    BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid           UUID := auth.uid();
    v_user_role     INTEGER;
    v_user_outlet   TEXT;
    v_target_outlet TEXT;
    v_result        JSONB;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    SELECT
        COALESCE(up.user_role, up.role_user),
        NULLIF(TRIM(up.kode_outlet), '')
    INTO v_user_role, v_user_outlet
    FROM public.users_profile up
    WHERE up.uid = v_uid;

    IF v_user_role IS NULL OR v_user_role NOT IN (5, 6, 8, 10, 18) THEN
        RAISE EXCEPTION 'Forbidden: role % is not authorized to update POS Master Menu', COALESCE(v_user_role::TEXT, 'NULL')
            USING ERRCODE = '42501';
    END IF;

    SELECT m.kode_outlet
    INTO v_target_outlet
    FROM public.ot_master_menu m
    WHERE m.id = p_id;

    IF v_target_outlet IS NULL THEN
        RAISE EXCEPTION 'Menu POS dengan ID % tidak ditemukan', p_id USING ERRCODE = 'P0002';
    END IF;

    IF v_user_role IN (6, 10) THEN
        IF v_user_outlet IS NULL OR v_target_outlet <> v_user_outlet THEN
            RAISE EXCEPTION 'Forbidden: Anda hanya dapat mengubah menu milik cabang Anda sendiri (%)' , COALESCE(v_user_outlet, '-')
                USING ERRCODE = '42501';
        END IF;
    END IF;

    IF p_web_menu IS NOT NULL THEN
        IF NOT EXISTS (SELECT 1 FROM public.web_services ws WHERE ws.id = p_web_menu) THEN
            RAISE EXCEPTION 'Tautan Web Service (%) tidak ditemukan pada web_services', p_web_menu
                USING ERRCODE = '23503';
        END IF;
    END IF;

    UPDATE public.ot_master_menu
    SET
        web_menu   = p_web_menu,
        active     = COALESCE(p_active, true),
        updated_by = v_uid,
        update_at  = now()
    WHERE id = p_id;

    SELECT jsonb_build_object(
        'id',                   m.id,
        'kode_outlet',          m.kode_outlet,
        'name_outlet',          mo.name_outlet,
        'menuid',               m.menuid,
        'local_menu_id',        m.local_menu_id,
        'menuname',             m.menuname,
        'trans_type_id',        m.trans_type_id,
        'type_jasa',            m.type_jasa,
        'harga',                m.harga,
        'lama',                 m.lama,
        'web_menu',             m.web_menu,
        'web_service_code',     ws.service_code,
        'web_service_name',     ws.name,
        'web_service_category', ws.category,
        'web_service_duration', ws.duration_minutes,
        'web_service_active',   ws.active,
        'active',               m.active,
        'last_price_date',      m.last_price_date,
        'created_at',           m.created_at,
        'updated_by',           m.updated_by,
        'updated_by_name',      COALESCE(up_upd.full_name, up_upd.email),
        'update_at',            m.update_at
    )
    INTO v_result
    FROM public.ot_master_menu m
    LEFT JOIN public.master_outlet mo
        ON mo.kode_outlet = m.kode_outlet
    LEFT JOIN public.web_services ws
        ON ws.id = m.web_menu
    LEFT JOIN public.users_profile up_upd
        ON up_upd.uid = m.updated_by
    WHERE m.id = p_id;

    RETURN v_result;
END;
$$;

REVOKE ALL ON FUNCTION public.get_ot_master_menus(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_ot_master_menus(TEXT) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.update_ot_master_menu(UUID, UUID, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_ot_master_menu(UUID, UUID, BOOLEAN) TO authenticated, service_role;
