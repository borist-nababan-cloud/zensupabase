-- ==============================================================================
-- Migration: Extend public.web_members for Zen Members App (Fase 0 & Fase 1)
-- Description: Adds wellness_notes, gender, preferred_outlet, app telemetry,
--              loyalty_points/tier_level, auto-generated member_code for Digital
--              Member Card QR, and RPC get_my_member_ratings() for Activity tab.
-- ==============================================================================

-- 1. Extend public.web_members with additive columns
ALTER TABLE public.web_members
    ADD COLUMN IF NOT EXISTS gender TEXT,
    ADD COLUMN IF NOT EXISTS preferred_outlet TEXT REFERENCES public.master_outlet(kode_outlet) ON DELETE SET NULL,
    ADD COLUMN IF NOT EXISTS wellness_notes JSONB NOT NULL DEFAULT '{"allergies": "", "medical_conditions": "", "pressure_level": "medium", "preferred_therapist_gender": "any"}'::jsonb,
    ADD COLUMN IF NOT EXISTS fcm_token TEXT,
    ADD COLUMN IF NOT EXISTS app_platform TEXT,
    ADD COLUMN IF NOT EXISTS app_installed_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS last_active_at TIMESTAMPTZ,
    ADD COLUMN IF NOT EXISTS loyalty_points INTEGER NOT NULL DEFAULT 0,
    ADD COLUMN IF NOT EXISTS tier_level TEXT NOT NULL DEFAULT 'SILVER',
    ADD COLUMN IF NOT EXISTS member_code TEXT;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'chk_web_members_gender'
    ) THEN
        ALTER TABLE public.web_members
            ADD CONSTRAINT chk_web_members_gender CHECK (gender IS NULL OR gender IN ('male', 'female'));
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'chk_web_members_tier_level'
    ) THEN
        ALTER TABLE public.web_members
            ADD CONSTRAINT chk_web_members_tier_level CHECK (tier_level IN ('SILVER', 'GOLD', 'PLATINUM'));
    END IF;
END $$;

-- 2. Auto-generate unique member_code (e.g. ZM-A1B2C3D4) for Digital Member Card QR
CREATE OR REPLACE FUNCTION public.fn_web_members_ensure_member_code()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.member_code IS NULL OR btrim(NEW.member_code) = '' THEN
        NEW.member_code := 'ZM-' || upper(substr(replace(COALESCE(NEW.id, gen_random_uuid())::text, '-', ''), 1, 8));
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_web_members_ensure_member_code ON public.web_members;
CREATE TRIGGER trg_web_members_ensure_member_code
    BEFORE INSERT OR UPDATE ON public.web_members
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_web_members_ensure_member_code();

-- Backfill existing web_members without member_code
UPDATE public.web_members
SET member_code = 'ZM-' || upper(substr(replace(id::text, '-', ''), 1, 8))
WHERE member_code IS NULL OR btrim(member_code) = '';

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'uq_web_members_member_code'
    ) THEN
        ALTER TABLE public.web_members
            ADD CONSTRAINT uq_web_members_member_code UNIQUE (member_code);
    END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_web_members_member_code ON public.web_members(member_code);
CREATE INDEX IF NOT EXISTS idx_web_members_app_installed_at ON public.web_members(app_installed_at);

-- 3. Secure RPC to fetch the authenticated member's own guest rating history
CREATE OR REPLACE FUNCTION public.get_my_member_ratings(p_limit INT DEFAULT 20)
RETURNS TABLE (
    uid UUID,
    ratingcode TEXT,
    kode_outlet TEXT,
    name_outlet TEXT,
    rate_outlet SMALLINT,
    rate_therapist SMALLINT,
    rate_room SMALLINT,
    avg_rate NUMERIC,
    quick_tags TEXT[],
    notes TEXT,
    created_at TIMESTAMPTZ
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_uid UUID;
BEGIN
    v_uid := auth.uid();
    IF v_uid IS NULL THEN
        RAISE EXCEPTION 'Unauthorized: authentication required' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY
    SELECT
        r.uid,
        r.ratingcode,
        r.kode_outlet,
        COALESCE(o.name_outlet, r.kode_outlet) AS name_outlet,
        r.rate_outlet,
        r.rate_therapist,
        r.rate_room,
        r.avg_rate,
        r.quick_tags,
        r.notes,
        r.created_at
    FROM public.web_guest_rating_submissions r
    LEFT JOIN public.master_outlet o ON o.kode_outlet = r.kode_outlet
    WHERE r.user_uid = v_uid
    ORDER BY r.created_at DESC
    LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100);
END;
$$;

REVOKE ALL ON FUNCTION public.get_my_member_ratings(INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_member_ratings(INT) TO authenticated, service_role;
