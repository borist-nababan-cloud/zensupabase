-- ============================================================================
-- Migration: 20261219150000_add_master_menu_commission_and_therapist_commission_rpc.sql
-- Purpose  :
--   1. Update master_komisi_rate defaults (TR/RF = 20%, TB/BM = 10%).
--   2. Add type_komisi & value_komisi to public.ot_master_menu and backfill
--      existing rows using fallback rules (RF=20%, BM=10%, BP/PR=0%).
--   3. Add historical commission snapshot columns (commission_type,
--      commission_value) to public.ot_pos_trans_detail.
--   4. Create immutable helper fn_resolve_menu_commission(...) enforcing:
--      - BP / PR / BG / GC -> always (0, 0)
--      - BJ -> missing key OR value <= 0 falls back (RF=0/20, BM=0/10, else 0/0)
--      - BA -> missing key falls back; explicit key with value <= 0 stays (0, 0)
--   5. Update trg_sync_ot_master_menu_from_pos_detail to persist commission
--      only when snapshot columns are provided (never overwriting SyncMasterMenu
--      values from older SyncAgent payloads).
--   6. Create RPC sync_outlet_master_menus(p_kode_outlet, p_items) for SyncAgent
--      without touching web_menu or active on existing rows.
--   7. Expose type_komisi & value_komisi (read-only) in get_ot_master_menus and
--      update_ot_master_menu.
--   8. Create RPC get_my_therapist_commissions(p_start_date, p_end_date) for
--      Internal App with strict outlet scoping and dual-competency support.
-- ============================================================================

-- 1. Update public.master_komisi_rate default fallback rates (RF/TR = 20%, BM/TB = 10%)
INSERT INTO public.master_komisi_rate (departemen, nama_departemen, rate_percent, is_active, updated_at)
VALUES
    ('TR', 'Terapis Reflexology (RF)', 20.00, true, now()),
    ('TB', 'Terapis Body Massage (BM)', 10.00, true, now())
ON CONFLICT (departemen) DO UPDATE SET
    nama_departemen = EXCLUDED.nama_departemen,
    rate_percent    = EXCLUDED.rate_percent,
    is_active       = EXCLUDED.is_active,
    updated_at      = now();

-- 2. Add commission columns to public.ot_master_menu
ALTER TABLE public.ot_master_menu
    ADD COLUMN IF NOT EXISTS type_komisi SMALLINT NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS value_komisi NUMERIC(12,2) NOT NULL DEFAULT 0;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'ot_master_menu_type_komisi_check'
          AND conrelid = 'public.ot_master_menu'::regclass
    ) THEN
        ALTER TABLE public.ot_master_menu
            ADD CONSTRAINT ot_master_menu_type_komisi_check
            CHECK (type_komisi IN (0, 1));
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'ot_master_menu_value_komisi_check'
          AND conrelid = 'public.ot_master_menu'::regclass
    ) THEN
        ALTER TABLE public.ot_master_menu
            ADD CONSTRAINT ot_master_menu_value_komisi_check
            CHECK (value_komisi >= 0);
    END IF;
END $$;

-- Idempotent backfill for existing ot_master_menu rows (only rows still at default 0/0)
UPDATE public.ot_master_menu
SET
    type_komisi  = 0,
    value_komisi = CASE
        WHEN trans_type_id = 'BP' OR UPPER(TRIM(COALESCE(type_jasa, ''))) IN ('PR', 'BP') THEN 0::NUMERIC(12,2)
        WHEN trans_type_id IN ('BA', 'BJ') AND UPPER(TRIM(COALESCE(type_jasa, ''))) = 'RF' THEN 20::NUMERIC(12,2)
        WHEN trans_type_id IN ('BA', 'BJ') AND UPPER(TRIM(COALESCE(type_jasa, ''))) = 'BM' THEN 10::NUMERIC(12,2)
        ELSE 0::NUMERIC(12,2)
    END
WHERE type_komisi = 0
  AND value_komisi = 0
  AND (
      (trans_type_id IN ('BA', 'BJ') AND UPPER(TRIM(COALESCE(type_jasa, ''))) IN ('RF', 'BM'))
      OR trans_type_id = 'BP'
      OR UPPER(TRIM(COALESCE(type_jasa, ''))) IN ('PR', 'BP')
  );

-- 3. Add historical commission snapshot columns to public.ot_pos_trans_detail
ALTER TABLE public.ot_pos_trans_detail
    ADD COLUMN IF NOT EXISTS commission_type SMALLINT NULL,
    ADD COLUMN IF NOT EXISTS commission_value NUMERIC(12,2) NULL;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'ot_pos_trans_detail_commission_type_check'
          AND conrelid = 'public.ot_pos_trans_detail'::regclass
    ) THEN
        ALTER TABLE public.ot_pos_trans_detail
            ADD CONSTRAINT ot_pos_trans_detail_commission_type_check
            CHECK (commission_type IS NULL OR commission_type IN (0, 1));
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'ot_pos_trans_detail_commission_value_check'
          AND conrelid = 'public.ot_pos_trans_detail'::regclass
    ) THEN
        ALTER TABLE public.ot_pos_trans_detail
            ADD CONSTRAINT ot_pos_trans_detail_commission_value_check
            CHECK (commission_value IS NULL OR commission_value >= 0);
    END IF;
END $$;

-- 4. Commission resolution helper (single source of truth in PostgreSQL)
CREATE OR REPLACE FUNCTION public.fn_resolve_menu_commission(
    p_trans_type_id TEXT,
    p_type_jasa TEXT,
    p_raw_type SMALLINT,
    p_raw_value NUMERIC,
    p_has_value_key BOOLEAN
)
RETURNS TABLE(type_komisi SMALLINT, value_komisi NUMERIC(12,2))
LANGUAGE plpgsql
IMMUTABLE
AS $function$
DECLARE
    v_tt     TEXT := UPPER(TRIM(COALESCE(p_trans_type_id, '')));
    v_tj     TEXT := UPPER(TRIM(COALESCE(p_type_jasa, '')));
    v_fb_val NUMERIC(12,2);
    v_type   SMALLINT := CASE WHEN p_raw_type = 1 THEN 1::SMALLINT ELSE 0::SMALLINT END;
BEGIN
    -- Products & Gift Certificates always have 0 commission
    IF v_tt IN ('BP', 'BG') OR v_tj IN ('PR', 'BP', 'GC', 'BG') THEN
        RETURN QUERY SELECT 0::SMALLINT, 0::NUMERIC(12,2);
        RETURN;
    END IF;

    -- Default fallback based on service type
    v_fb_val := CASE
        WHEN v_tj = 'RF' THEN 20::NUMERIC(12,2)
        WHEN v_tj = 'BM' THEN 10::NUMERIC(12,2)
        ELSE 0::NUMERIC(12,2)
    END;

    IF v_tt = 'BJ' THEN
        -- BJ: missing key OR value <= 0 falls back to RF=20% / BM=10%
        IF NOT COALESCE(p_has_value_key, false) OR p_raw_value IS NULL OR p_raw_value <= 0 THEN
            RETURN QUERY SELECT 0::SMALLINT, v_fb_val;
        ELSE
            RETURN QUERY SELECT v_type, ROUND(p_raw_value, 2)::NUMERIC(12,2);
        END IF;
        RETURN;
    END IF;

    IF v_tt = 'BA' THEN
        -- BA: missing key falls back; explicit key with value <= 0 stays 0 (no fallback)
        IF NOT COALESCE(p_has_value_key, false) OR p_raw_value IS NULL THEN
            RETURN QUERY SELECT 0::SMALLINT, v_fb_val;
        ELSIF p_raw_value <= 0 THEN
            RETURN QUERY SELECT 0::SMALLINT, 0::NUMERIC(12,2);
        ELSE
            RETURN QUERY SELECT v_type, ROUND(p_raw_value, 2)::NUMERIC(12,2);
        END IF;
        RETURN;
    END IF;

    RETURN QUERY SELECT 0::SMALLINT, 0::NUMERIC(12,2);
END;
$function$;

GRANT EXECUTE ON FUNCTION public.fn_resolve_menu_commission(TEXT, TEXT, SMALLINT, NUMERIC, BOOLEAN)
    TO anon, authenticated, service_role;

-- 5. Update trigger on public.ot_pos_trans_detail to handle optional commission snapshots safely
CREATE OR REPLACE FUNCTION public.fn_sync_ot_master_menu_from_pos_detail()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
    v_outlet       TEXT;
    v_local_id     TEXT;
    v_name         TEXT;
    v_menuid       TEXT;
    v_type_jasa    TEXT;
    v_harga        DOUBLE PRECISION;
    v_lama         INTEGER;
    v_tx_date      DATE;
    v_has_snapshot BOOLEAN;
    v_type_komisi  SMALLINT;
    v_value_komisi NUMERIC(12,2);
BEGIN
    IF NEW.trans_type_id NOT IN ('BA', 'BJ', 'BP') THEN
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
        WHEN UPPER(TRIM(COALESCE(NEW.jenis_jasa_id, ''))) IN ('BM', 'RF', 'PR')
            THEN UPPER(TRIM(NEW.jenis_jasa_id))
        ELSE NULL
    END;

    v_harga        := COALESCE(NEW.price, 0)::DOUBLE PRECISION;
    v_lama         := CASE WHEN COALESCE(NEW.lama, 0) > 0 THEN NEW.lama ELSE NULL END;
    v_tx_date      := COALESCE(NEW.tanggal, (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Jakarta')::DATE);
    v_has_snapshot := (NEW.commission_type IS NOT NULL AND NEW.commission_value IS NOT NULL);

    SELECT r.type_komisi, r.value_komisi
    INTO v_type_komisi, v_value_komisi
    FROM public.fn_resolve_menu_commission(
        NEW.trans_type_id,
        v_type_jasa,
        NEW.commission_type,
        NEW.commission_value,
        v_has_snapshot
    ) r;

    INSERT INTO public.ot_master_menu (
        kode_outlet,
        menuid,
        local_menu_id,
        menuname,
        trans_type_id,
        type_jasa,
        harga,
        lama,
        type_komisi,
        value_komisi,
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
        COALESCE(v_type_komisi, 0),
        COALESCE(v_value_komisi, 0),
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
        type_komisi = CASE
            WHEN v_has_snapshot
             AND (
                 public.ot_master_menu.last_price_date IS NULL
                 OR EXCLUDED.last_price_date >= public.ot_master_menu.last_price_date
             )
            THEN EXCLUDED.type_komisi
            ELSE public.ot_master_menu.type_komisi
        END,
        value_komisi = CASE
            WHEN v_has_snapshot
             AND (
                 public.ot_master_menu.last_price_date IS NULL
                 OR EXCLUDED.last_price_date >= public.ot_master_menu.last_price_date
             )
            THEN EXCLUDED.value_komisi
            ELSE public.ot_master_menu.value_komisi
        END,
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
                OR (v_has_snapshot AND (
                    public.ot_master_menu.type_komisi IS DISTINCT FROM EXCLUDED.type_komisi
                    OR public.ot_master_menu.value_komisi IS DISTINCT FROM EXCLUDED.value_komisi
                ))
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
$function$;

DROP TRIGGER IF EXISTS trg_sync_ot_master_menu_from_pos_detail ON public.ot_pos_trans_detail;
CREATE TRIGGER trg_sync_ot_master_menu_from_pos_detail
    AFTER INSERT OR UPDATE ON public.ot_pos_trans_detail
    FOR EACH ROW
    WHEN (NEW.trans_type_id IN ('BA', 'BJ', 'BP'))
    EXECUTE FUNCTION public.fn_sync_ot_master_menu_from_pos_detail();

-- 6. RPC for SyncAgent to sync main_menu safely (never overwrites web_menu or active)
CREATE OR REPLACE FUNCTION public.sync_outlet_master_menus(
    p_kode_outlet TEXT,
    p_items JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
    v_outlet       TEXT := NULLIF(TRIM(p_kode_outlet), '');
    v_item         JSONB;
    v_local_id     TEXT;
    v_menuid       TEXT;
    v_name         TEXT;
    v_trans_type   TEXT;
    v_type_jasa    TEXT;
    v_harga        DOUBLE PRECISION;
    v_lama         INTEGER;
    v_active       BOOLEAN;
    v_tx_date      DATE;
    v_raw_type     SMALLINT;
    v_raw_val      NUMERIC;
    v_has_key      BOOLEAN;
    v_type_komisi  SMALLINT;
    v_value_komisi NUMERIC(12,2);
    v_processed    INTEGER := 0;
    v_skipped      INTEGER := 0;
BEGIN
    IF v_outlet IS NULL THEN
        RAISE EXCEPTION 'Kode outlet wajib diisi' USING ERRCODE = '22023';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM public.master_outlet mo WHERE mo.kode_outlet = v_outlet) THEN
        RAISE EXCEPTION 'Outlet % tidak ditemukan pada master_outlet', v_outlet USING ERRCODE = '23503';
    END IF;

    IF p_items IS NULL OR jsonb_typeof(p_items) <> 'array' THEN
        RAISE EXCEPTION 'Parameter p_items harus berupa JSON array' USING ERRCODE = '22023';
    END IF;

    FOR v_item IN SELECT value FROM jsonb_array_elements(p_items)
    LOOP
        v_local_id   := NULLIF(TRIM(COALESCE(v_item->>'menu_id', '')), '');
        v_name       := NULLIF(TRIM(COALESCE(v_item->>'nama_menu', '')), '');
        v_trans_type := UPPER(TRIM(COALESCE(v_item->>'type_menu', '')));

        IF v_local_id IS NULL OR v_name IS NULL OR v_trans_type NOT IN ('BA', 'BJ', 'BP') THEN
            v_skipped := v_skipped + 1;
            CONTINUE;
        END IF;

        IF v_local_id LIKE v_outlet || '.%' THEN
            v_menuid := v_local_id;
        ELSE
            v_menuid := v_outlet || '.' || v_local_id;
        END IF;

        v_type_jasa := CASE
            WHEN UPPER(TRIM(COALESCE(v_item->>'jenis_jasa_id', ''))) IN ('BM', 'RF', 'PR')
                THEN UPPER(TRIM(v_item->>'jenis_jasa_id'))
            ELSE NULL
        END;

        v_harga := CASE
            WHEN jsonb_typeof(v_item->'harga') = 'number' THEN (v_item->>'harga')::DOUBLE PRECISION
            WHEN NULLIF(TRIM(COALESCE(v_item->>'harga', '')), '') ~ '^-?\d+(\.\d+)?$' THEN (v_item->>'harga')::DOUBLE PRECISION
            ELSE 0
        END;

        v_lama := CASE
            WHEN jsonb_typeof(v_item->'lama') = 'number' AND (v_item->>'lama')::NUMERIC > 0 THEN ROUND((v_item->>'lama')::NUMERIC)::INTEGER
            WHEN NULLIF(TRIM(COALESCE(v_item->>'lama', '')), '') ~ '^\d+$' AND (v_item->>'lama')::INTEGER > 0 THEN (v_item->>'lama')::INTEGER
            ELSE NULL
        END;

        v_active := CASE
            WHEN jsonb_typeof(v_item->'active') = 'boolean' THEN (v_item->>'active')::BOOLEAN
            WHEN UPPER(TRIM(COALESCE(v_item->>'active', 'Y'))) = 'N' THEN false
            ELSE true
        END;

        v_tx_date := CASE
            WHEN NULLIF(TRIM(COALESCE(v_item->>'last_price_date', '')), '') ~ '^\d{4}-\d{2}-\d{2}$'
                THEN (v_item->>'last_price_date')::DATE
            ELSE (CURRENT_TIMESTAMP AT TIME ZONE 'Asia/Jakarta')::DATE
        END;

        v_has_key := CASE
            WHEN jsonb_typeof(v_item->'has_commission_key') = 'boolean' THEN (v_item->>'has_commission_key')::BOOLEAN
            WHEN UPPER(TRIM(COALESCE(v_item->>'has_commission_key', ''))) IN ('TRUE', 'Y', '1') THEN true
            ELSE false
        END;

        v_raw_type := CASE
            WHEN jsonb_typeof(v_item->'type_komisi') = 'number' AND (v_item->>'type_komisi')::NUMERIC = 1 THEN 1::SMALLINT
            WHEN jsonb_typeof(v_item->'type_komisi') = 'number' THEN 0::SMALLINT
            WHEN NULLIF(TRIM(COALESCE(v_item->>'type_komisi', '')), '') = '1' THEN 1::SMALLINT
            WHEN NULLIF(TRIM(COALESCE(v_item->>'type_komisi', '')), '') = '0' THEN 0::SMALLINT
            ELSE NULL
        END;

        v_raw_val := CASE
            WHEN jsonb_typeof(v_item->'value_komisi') = 'number' THEN (v_item->>'value_komisi')::NUMERIC
            WHEN NULLIF(TRIM(COALESCE(v_item->>'value_komisi', '')), '') ~ '^-?\d+(\.\d+)?$' THEN (v_item->>'value_komisi')::NUMERIC
            ELSE NULL
        END;

        SELECT r.type_komisi, r.value_komisi
        INTO v_type_komisi, v_value_komisi
        FROM public.fn_resolve_menu_commission(
            v_trans_type,
            v_type_jasa,
            v_raw_type,
            v_raw_val,
            v_has_key
        ) r;

        INSERT INTO public.ot_master_menu (
            kode_outlet,
            menuid,
            local_menu_id,
            menuname,
            trans_type_id,
            type_jasa,
            harga,
            lama,
            type_komisi,
            value_komisi,
            active,
            last_price_date
        )
        VALUES (
            v_outlet,
            v_menuid,
            v_local_id,
            v_name,
            v_trans_type,
            v_type_jasa,
            GREATEST(COALESCE(v_harga, 0), 0),
            v_lama,
            COALESCE(v_type_komisi, 0),
            COALESCE(v_value_komisi, 0),
            v_active,
            v_tx_date
        )
        ON CONFLICT (menuid) DO UPDATE SET
            local_menu_id   = EXCLUDED.local_menu_id,
            menuname        = EXCLUDED.menuname,
            trans_type_id   = EXCLUDED.trans_type_id,
            type_jasa       = COALESCE(EXCLUDED.type_jasa, public.ot_master_menu.type_jasa),
            harga           = CASE WHEN EXCLUDED.harga > 0 THEN EXCLUDED.harga ELSE public.ot_master_menu.harga END,
            lama            = COALESCE(EXCLUDED.lama, public.ot_master_menu.lama),
            type_komisi     = EXCLUDED.type_komisi,
            value_komisi    = EXCLUDED.value_komisi,
            last_price_date = GREATEST(
                COALESCE(public.ot_master_menu.last_price_date, EXCLUDED.last_price_date),
                EXCLUDED.last_price_date
            );
            -- Intentionally preserves web_menu and active managed in WHMS

        v_processed := v_processed + 1;
    END LOOP;

    RETURN jsonb_build_object(
        'success',     true,
        'kode_outlet', v_outlet,
        'processed',   v_processed,
        'skipped',     v_skipped
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.sync_outlet_master_menus(TEXT, JSONB) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.sync_outlet_master_menus(TEXT, JSONB) TO anon, authenticated, service_role;

-- 7. Update WHMS POS > Master Menu RPCs to include type_komisi & value_komisi (read-only)
CREATE OR REPLACE FUNCTION public.get_ot_master_menus(p_kode_outlet TEXT DEFAULT NULL)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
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
    WHERE m.trans_type_id IN ('BA', 'BJ')
      AND (v_effective_outlet IS NULL OR m.kode_outlet = v_effective_outlet);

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
                'type_komisi',          m.type_komisi,
                'value_komisi',         m.value_komisi,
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
    WHERE m.trans_type_id IN ('BA', 'BJ')
      AND (v_effective_outlet IS NULL OR m.kode_outlet = v_effective_outlet);

    RETURN jsonb_build_object(
        'is_outlet_locked', v_is_outlet_locked,
        'locked_outlet',    v_locked_outlet,
        'summary',          v_summary,
        'rows',             v_rows
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.update_ot_master_menu(
    p_id UUID,
    p_web_menu UUID DEFAULT NULL,
    p_active BOOLEAN DEFAULT true
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
    v_uid               UUID := auth.uid();
    v_user_role         INTEGER;
    v_user_outlet       TEXT;
    v_target_outlet     TEXT;
    v_target_trans_type TEXT;
    v_result            JSONB;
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

    SELECT m.kode_outlet, m.trans_type_id
    INTO v_target_outlet, v_target_trans_type
    FROM public.ot_master_menu m
    WHERE m.id = p_id;

    IF v_target_outlet IS NULL THEN
        RAISE EXCEPTION 'Menu POS dengan ID % tidak ditemukan', p_id USING ERRCODE = 'P0002';
    END IF;

    IF v_target_trans_type NOT IN ('BA', 'BJ') THEN
        RAISE EXCEPTION 'Forbidden: menu bertipe % tidak dikelola melalui POS Master Menu', COALESCE(v_target_trans_type, '-')
            USING ERRCODE = '42501';
    END IF;

    IF v_user_role IN (6, 10) THEN
        IF v_user_outlet IS NULL OR v_target_outlet <> v_user_outlet THEN
            RAISE EXCEPTION 'Forbidden: Anda hanya dapat mengubah menu milik cabang Anda sendiri (%)', COALESCE(v_user_outlet, '-')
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
        'type_komisi',          m.type_komisi,
        'value_komisi',         m.value_komisi,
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
$function$;

REVOKE ALL ON FUNCTION public.get_ot_master_menus(TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_ot_master_menus(TEXT) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.update_ot_master_menu(UUID, UUID, BOOLEAN) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.update_ot_master_menu(UUID, UUID, BOOLEAN) TO authenticated, service_role;

-- 8. RPC for Internal App CommissionPage (strict outlet scoping + dual competency + per-menu rate)
CREATE OR REPLACE FUNCTION public.get_my_therapist_commissions(
    p_start_date DATE,
    p_end_date DATE
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
    v_uid          UUID := auth.uid();
    v_user_role    INTEGER;
    v_approval     TEXT;
    v_is_active    BOOLEAN;
    v_kodekaryawan TEXT;
    v_primary_code TEXT;
    v_header       JSONB;
    v_linked_codes JSONB := '[]'::jsonb;
    v_is_therapist BOOLEAN := false;
    v_summary      JSONB;
    v_records      JSONB := '[]'::jsonb;
BEGIN
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: login required' USING ERRCODE = '42501';
    END IF;

    IF p_start_date IS NULL OR p_end_date IS NULL THEN
        RAISE EXCEPTION 'Rentang tanggal wajib diisi' USING ERRCODE = '22023';
    END IF;

    IF p_end_date < p_start_date THEN
        RAISE EXCEPTION 'Tanggal akhir tidak boleh lebih awal dari tanggal awal' USING ERRCODE = '22023';
    END IF;

    IF (p_end_date - p_start_date) > 6 THEN
        RAISE EXCEPTION 'Rentang tanggal maksimal 7 hari' USING ERRCODE = '22023';
    END IF;

    SELECT
        COALESCE(up.user_role, up.role_user),
        up.approval_status,
        COALESCE(up.is_active, false),
        NULLIF(TRIM(up.kodekaryawan), '')
    INTO v_user_role, v_approval, v_is_active, v_kodekaryawan
    FROM public.users_profile up
    WHERE up.uid = v_uid;

    IF v_user_role = 8 THEN
        RAISE EXCEPTION 'Forbidden: Superuser tidak memiliki akses slip komisi pribadi' USING ERRCODE = '42501';
    END IF;

    IF v_approval <> 'APPROVED' OR NOT v_is_active OR v_kodekaryawan IS NULL THEN
        RAISE EXCEPTION 'Forbidden: akun belum terverifikasi atau belum terhubung dengan kode karyawan' USING ERRCODE = '42501';
    END IF;

    -- Header employee profile
    SELECT
        COALESCE(NULLIF(TRIM(k.primary_kodekaryawan), ''), k.kodekaryawan),
        jsonb_build_object(
            'kodekaryawan', k.kodekaryawan,
            'idkaryawan',   COALESCE(NULLIF(TRIM(k.idkaryawan), ''), '-'),
            'namakaryawan', k.namakaryawan,
            'kode_outlet',  k.kode_outlet,
            'name_outlet',  mo.name_outlet,
            'departemen',   UPPER(TRIM(COALESCE(k.departemen, '')))
        )
    INTO v_primary_code, v_header
    FROM public.ot_hrd_karyawan_info k
    LEFT JOIN public.master_outlet mo
        ON mo.kode_outlet = k.kode_outlet
    WHERE k.kodekaryawan = v_kodekaryawan
    LIMIT 1;

    IF v_primary_code IS NULL THEN
        v_primary_code := v_kodekaryawan;
        v_header := jsonb_build_object(
            'kodekaryawan', v_kodekaryawan,
            'idkaryawan',   '-',
            'namakaryawan', 'Staff Member',
            'kode_outlet',  NULL,
            'name_outlet',  NULL,
            'departemen',   ''
        );
    END IF;

    -- Collect primary + dual-competency alias employee records
    SELECT
        COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'kodekaryawan', k.kodekaryawan,
                    'idkaryawan',   NULLIF(TRIM(k.idkaryawan), ''),
                    'kode_outlet',  k.kode_outlet,
                    'departemen',   UPPER(TRIM(COALESCE(k.departemen, '')))
                )
                ORDER BY CASE WHEN k.kodekaryawan = v_kodekaryawan THEN 0 ELSE 1 END, k.kodekaryawan
            ),
            '[]'::jsonb
        ),
        COALESCE(BOOL_OR(UPPER(TRIM(COALESCE(k.departemen, ''))) IN ('TR', 'TB')), false)
    INTO v_linked_codes, v_is_therapist
    FROM public.ot_hrd_karyawan_info k
    WHERE k.kodekaryawan = v_primary_code
       OR k.primary_kodekaryawan = v_primary_code;

    IF NOT v_is_therapist THEN
        RETURN jsonb_build_object(
            'is_therapist', false,
            'header',       v_header,
            'linked_codes', v_linked_codes,
            'summary',      jsonb_build_object(
                'total_treatments',      0,
                'total_subtotal',        0,
                'total_estimasi_komisi', 0
            ),
            'records',      '[]'::jsonb
        );
    END IF;

    WITH linked_emps AS (
        SELECT
            k.kodekaryawan,
            NULLIF(TRIM(k.idkaryawan), '') AS idkaryawan,
            k.kode_outlet,
            UPPER(TRIM(COALESCE(k.departemen, ''))) AS departemen
        FROM public.ot_hrd_karyawan_info k
        WHERE k.kodekaryawan = v_primary_code
           OR k.primary_kodekaryawan = v_primary_code
    ),
    matched_details AS (
        SELECT DISTINCT ON (d.id)
            d.id,
            d.trans_id,
            d.tanggal,
            d.kode_outlet,
            d.trans_type_id,
            d.jenis_jasa_id,
            d.produk_jasa_id,
            d.produk_jasa_nama,
            COALESCE(d.subtotal, 0)::NUMERIC(14,2) AS subtotal,
            d.commission_type,
            d.commission_value,
            m.id AS master_menu_id,
            m.type_jasa AS master_type_jasa,
            m.type_komisi AS master_type_komisi,
            m.value_komisi AS master_value_komisi,
            le.departemen AS emp_dept
        FROM public.ot_pos_trans_detail d
        INNER JOIN linked_emps le
            ON (
                (d.kode_karyawan IS NOT NULL AND d.kode_karyawan = le.kodekaryawan)
                OR (
                    le.idkaryawan IS NOT NULL
                    AND d.kode_outlet = le.kode_outlet
                    AND d.therapist_id = le.idkaryawan
                )
            )
        LEFT JOIN public.ot_master_menu m
            ON m.kode_outlet = d.kode_outlet
           AND m.local_menu_id = TRIM(d.produk_jasa_id)
        WHERE d.trans_type_id IN ('BA', 'BJ')
          AND NULLIF(TRIM(COALESCE(d.id_payment, '')), '') IS NOT NULL
          AND d.tanggal BETWEEN p_start_date AND p_end_date
        ORDER BY d.id,
                 CASE WHEN d.kode_karyawan = le.kodekaryawan THEN 0 ELSE 1 END,
                 CASE WHEN le.departemen IN ('TR', 'TB') THEN 0 ELSE 1 END
    ),
    resolved AS (
        SELECT
            md.id,
            md.trans_id,
            md.tanggal,
            md.kode_outlet,
            md.trans_type_id,
            COALESCE(
                NULLIF(UPPER(TRIM(COALESCE(md.jenis_jasa_id, ''))), ''),
                NULLIF(UPPER(TRIM(COALESCE(md.master_type_jasa, ''))), ''),
                CASE
                    WHEN md.emp_dept = 'TR' THEN 'RF'
                    WHEN md.emp_dept = 'TB' THEN 'BM'
                    ELSE NULL
                END
            ) AS effective_type_jasa,
            md.produk_jasa_id,
            md.produk_jasa_nama,
            md.subtotal,
            CASE
                -- Priority 1: transaction snapshot (BJ ignores <= 0 to fallback)
                WHEN md.commission_type IS NOT NULL
                 AND md.commission_value IS NOT NULL
                 AND NOT (md.trans_type_id = 'BJ' AND md.commission_value <= 0)
                    THEN 'snapshot'
                -- Priority 2: ot_master_menu (BJ ignores <= 0 to fallback)
                WHEN md.master_menu_id IS NOT NULL
                 AND NOT (md.trans_type_id = 'BJ' AND md.master_value_komisi <= 0)
                    THEN 'master_menu'
                -- Priority 3: fallback by service type (RF=20%, BM=10%)
                ELSE 'fallback'
            END AS commission_source,
            CASE
                WHEN md.commission_type IS NOT NULL
                 AND md.commission_value IS NOT NULL
                 AND NOT (md.trans_type_id = 'BJ' AND md.commission_value <= 0)
                    THEN CASE WHEN md.commission_type = 1 THEN 1::SMALLINT ELSE 0::SMALLINT END
                WHEN md.master_menu_id IS NOT NULL
                 AND NOT (md.trans_type_id = 'BJ' AND md.master_value_komisi <= 0)
                    THEN CASE WHEN md.master_type_komisi = 1 THEN 1::SMALLINT ELSE 0::SMALLINT END
                ELSE 0::SMALLINT
            END AS eff_type_komisi,
            CASE
                WHEN md.commission_type IS NOT NULL
                 AND md.commission_value IS NOT NULL
                 AND NOT (md.trans_type_id = 'BJ' AND md.commission_value <= 0)
                    THEN CASE
                        WHEN md.commission_value <= 0 THEN 0::NUMERIC(12,2)
                        ELSE md.commission_value::NUMERIC(12,2)
                    END
                WHEN md.master_menu_id IS NOT NULL
                 AND NOT (md.trans_type_id = 'BJ' AND md.master_value_komisi <= 0)
                    THEN CASE
                        WHEN md.master_value_komisi <= 0 THEN 0::NUMERIC(12,2)
                        ELSE md.master_value_komisi::NUMERIC(12,2)
                    END
                ELSE CASE
                    WHEN COALESCE(
                        NULLIF(UPPER(TRIM(COALESCE(md.jenis_jasa_id, ''))), ''),
                        NULLIF(UPPER(TRIM(COALESCE(md.master_type_jasa, ''))), ''),
                        CASE
                            WHEN md.emp_dept = 'TR' THEN 'RF'
                            WHEN md.emp_dept = 'TB' THEN 'BM'
                            ELSE NULL
                        END
                    ) = 'RF' THEN 20::NUMERIC(12,2)
                    WHEN COALESCE(
                        NULLIF(UPPER(TRIM(COALESCE(md.jenis_jasa_id, ''))), ''),
                        NULLIF(UPPER(TRIM(COALESCE(md.master_type_jasa, ''))), ''),
                        CASE
                            WHEN md.emp_dept = 'TR' THEN 'RF'
                            WHEN md.emp_dept = 'TB' THEN 'BM'
                            ELSE NULL
                        END
                    ) = 'BM' THEN 10::NUMERIC(12,2)
                    ELSE 0::NUMERIC(12,2)
                END
            END AS eff_value_komisi
        FROM matched_details md
    ),
    calculated AS (
        SELECT
            r.*,
            CASE
                WHEN r.eff_value_komisi <= 0 THEN 0::NUMERIC(14,0)
                WHEN r.eff_type_komisi = 0 THEN ROUND(r.subtotal * r.eff_value_komisi / 100.0, 0)
                WHEN r.eff_type_komisi = 1 THEN ROUND(r.eff_value_komisi, 0)
                ELSE 0::NUMERIC(14,0)
            END AS komisi_amount
        FROM resolved r
    )
    SELECT
        jsonb_build_object(
            'total_treatments',      COUNT(*),
            'total_subtotal',        COALESCE(SUM(c.subtotal), 0),
            'total_estimasi_komisi', COALESCE(SUM(c.komisi_amount), 0)
        ),
        COALESCE(
            jsonb_agg(
                jsonb_build_object(
                    'id',                c.id,
                    'trans_id',          c.trans_id,
                    'tanggal',           c.tanggal,
                    'kode_outlet',       c.kode_outlet,
                    'trans_type_id',     c.trans_type_id,
                    'type_jasa',         c.effective_type_jasa,
                    'produk_jasa_id',    c.produk_jasa_id,
                    'produk_jasa_nama',  c.produk_jasa_nama,
                    'subtotal',          c.subtotal,
                    'type_komisi',       c.eff_type_komisi,
                    'value_komisi',      c.eff_value_komisi,
                    'commission_source', c.commission_source,
                    'komisi_amount',     c.komisi_amount
                )
                ORDER BY c.tanggal DESC, c.id DESC
            ),
            '[]'::jsonb
        )
    INTO v_summary, v_records
    FROM calculated c;

    RETURN jsonb_build_object(
        'is_therapist', true,
        'header',       v_header,
        'linked_codes', v_linked_codes,
        'summary',      v_summary,
        'records',      v_records
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.get_my_therapist_commissions(DATE, DATE) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_therapist_commissions(DATE, DATE) TO authenticated, service_role;
