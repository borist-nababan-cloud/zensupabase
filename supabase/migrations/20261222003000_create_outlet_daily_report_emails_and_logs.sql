-- ==============================================================================
-- Migration: Create Outlet Daily Report Email Recipients Table, Seed 10 Outlets,
--            Extend automation_email_logs, and Create Recipient Lookup RPC
-- Date: 2026-12-22
-- Description:
--   1. Creates public.automation_outlet_email_recipients (isolated from
--      public.master_email so outlet staff never receive testimonial alerts).
--   2. Enforces strict RLS via public.is_outlet_report_email_admin():
--      ONLY Role 8 (SUPERUSER) and Role 13 (Supervisor/Direksi) for authenticated
--      users, plus full access for service_role (n8n). anon is completely blocked.
--   3. Extends public.automation_email_logs report_type CHECK constraint to
--      include 'outlet_daily'.
--   4. Seeds 76 rows idempotently (66 active='Y' recipients extracted from local
--      MySQL ben_mail_master across 10 outlets with active=false, PLUS
--      borist.nababan@gmail.com across all 10 active outlets with active=true).
--   5. Creates service_role-only RPC public.get_outlet_daily_email_recipients.
-- ==============================================================================

SET ROLE postgres;

-- 1. Helper function for strict RLS (Role 8 & Role 13 ONLY)
CREATE OR REPLACE FUNCTION public.is_outlet_report_email_admin()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM public.users_profile up
        WHERE up.uid = auth.uid()
          AND COALESCE(up.user_role, up.role_user) IN (8, 13)
    );
$$;

REVOKE ALL ON FUNCTION public.is_outlet_report_email_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_outlet_report_email_admin() TO authenticated, service_role;

-- 2. Table: public.automation_outlet_email_recipients
CREATE TABLE IF NOT EXISTS public.automation_outlet_email_recipients (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet TEXT NOT NULL REFERENCES public.master_outlet(kode_outlet) ON DELETE CASCADE,
    nama_kontak TEXT NOT NULL,
    email TEXT NOT NULL,
    recipient_type TEXT NOT NULL DEFAULT 'TO' CHECK (recipient_type IN ('TO', 'CC', 'BCC')),
    role_label TEXT,
    daily_outlet_report BOOLEAN NOT NULL DEFAULT true,
    active BOOLEAN NOT NULL DEFAULT false,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by UUID,
    updated_by UUID,
    CONSTRAINT uq_automation_outlet_email_recipient UNIQUE (kode_outlet, email)
);

CREATE INDEX IF NOT EXISTS idx_aoer_outlet_active
    ON public.automation_outlet_email_recipients (kode_outlet, active)
    WHERE active = true AND daily_outlet_report = true;

CREATE INDEX IF NOT EXISTS idx_aoer_email
    ON public.automation_outlet_email_recipients (email);

-- Normalization & updated_at trigger
CREATE OR REPLACE FUNCTION public.fn_aoer_before_write()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.kode_outlet := TRIM(COALESCE(NEW.kode_outlet, ''));
    NEW.nama_kontak := TRIM(COALESCE(NEW.nama_kontak, ''));
    NEW.email := LOWER(TRIM(COALESCE(NEW.email, '')));
    NEW.recipient_type := UPPER(TRIM(COALESCE(NEW.recipient_type, 'TO')));
    IF NEW.role_label IS NOT NULL THEN
        NEW.role_label := NULLIF(TRIM(NEW.role_label), '');
    END IF;
    NEW.updated_at := now();
    IF TG_OP = 'INSERT' AND auth.uid() IS NOT NULL AND NEW.created_by IS NULL THEN
        NEW.created_by := auth.uid();
    END IF;
    IF auth.uid() IS NOT NULL THEN
        NEW.updated_by := auth.uid();
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_aoer_before_write ON public.automation_outlet_email_recipients;
CREATE TRIGGER trg_aoer_before_write
    BEFORE INSERT OR UPDATE ON public.automation_outlet_email_recipients
    FOR EACH ROW
    EXECUTE FUNCTION public.fn_aoer_before_write();

-- Strict RLS & privileges
ALTER TABLE public.automation_outlet_email_recipients ENABLE ROW LEVEL SECURITY;

REVOKE ALL ON public.automation_outlet_email_recipients FROM PUBLIC, anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.automation_outlet_email_recipients TO authenticated, service_role;

DROP POLICY IF EXISTS "Service role full access on automation_outlet_email_recipients"
    ON public.automation_outlet_email_recipients;
CREATE POLICY "Service role full access on automation_outlet_email_recipients"
    ON public.automation_outlet_email_recipients
    FOR ALL
    TO service_role
    USING (true)
    WITH CHECK (true);

DROP POLICY IF EXISTS "Role 8 and 13 manage automation_outlet_email_recipients"
    ON public.automation_outlet_email_recipients;
CREATE POLICY "Role 8 and 13 manage automation_outlet_email_recipients"
    ON public.automation_outlet_email_recipients
    FOR ALL
    TO authenticated
    USING (public.is_outlet_report_email_admin())
    WITH CHECK (public.is_outlet_report_email_admin());

-- 3. Extend public.automation_email_logs CHECK constraint to allow 'outlet_daily'
DO $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conrelid = 'public.automation_email_logs'::regclass
          AND conname = 'automation_email_logs_report_type_check'
    ) THEN
        ALTER TABLE public.automation_email_logs
            DROP CONSTRAINT automation_email_logs_report_type_check;
    END IF;

    ALTER TABLE public.automation_email_logs
        ADD CONSTRAINT automation_email_logs_report_type_check
        CHECK (report_type IN ('monthly', 'daily', 'outlet_daily'));
END;
$$;

-- 4. Idempotent Seed: 76 rows (10 active borist.nababan@gmail.com + 66 inactive outlet recipients)
INSERT INTO public.automation_outlet_email_recipients (
    kode_outlet, nama_kontak, email, recipient_type, role_label, daily_outlet_report, active
)
VALUES
    -- 101: ZEN SUKAJADI (bc_zen) - 1 row
    ('101', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),

    -- 103: ZEN SURYA SUMANTRI (bc_zen_ss) - 7 rows
    ('103', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('103', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('103', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('103', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('103', 'Rcpt Pasteur', 'reservation.zenpasteur@gmail.com', 'TO', 'Reception', true, false),
    ('103', 'Adm pasteur', 'zensur.adm2024@gmail.com', 'TO', 'Admin Outlet', true, false),
    ('103', 'OM Sukajadi New', 'zenskjd.oprt@gmail.com', 'TO', 'OM', true, false),

    -- 105: ZEN GUNAWARMAN (bc_guna) - 7 rows
    ('105', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('105', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('105', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('105', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('105', 'Rcpt Guna', 'reservation.zensenopati@gmail.com', 'TO', 'Reception', true, false),
    ('105', 'Adm Guna', 'zengu.adm2025@gmail.com', 'TO', 'Admin Outlet', true, false),
    ('105', 'OM GUNA NEW', 'zengunawarman.oprt@gmail.com', 'TO', 'OM', true, false),

    -- 106: ZEN PAKUBUWONO (bc_paku) - 7 rows
    ('106', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('106', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('106', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('106', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('106', 'Rcpt Paku', 'reservation.zenpakubuwono@gmail.com', 'TO', 'Reception', true, false),
    ('106', 'Adm Paku', 'zenpaku.adm2025@gmail.com', 'TO', 'Admin Outlet', true, false),
    ('106', 'OM ZENPAK', 'zenpakubuwono.oprt@gmail.com', 'TO', 'OM', true, false),

    -- 107: ZEN PALU (bc_palu) - 8 rows
    ('107', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('107', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('107', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('107', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('107', 'Rcpt Palu', 'reservation.zenpalu@gmail.com', 'TO', 'Reception', true, false),
    ('107', 'Adm Palu', 'zenadm.palu@gmail.com', 'TO', 'Admin Outlet', true, false),
    ('107', 'OM Palu', 'zenpalu.oprt@gmail.com', 'TO', 'OM', true, false),
    ('107', 'Mrs. Wulan 2', 'wu14n@yahoo.com', 'TO', 'Owner / Partner', true, false),

    -- 110: ZEN BALI (bc_zbal) - 7 rows
    ('110', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('110', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('110', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('110', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('110', 'BALI RCPT', 'reservation.zenbali@gmail.com', 'TO', 'Reception', true, false),
    ('110', 'ADM BALI', 'zenspabali.adm@gmail.com', 'TO', 'Admin Outlet', true, false),
    ('110', 'OM BALI', 'zenbali.oprt@gmail.com', 'TO', 'OM', true, false),

    -- 112: ZEN DEPOK (bc_depok) - 9 rows
    ('112', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('112', 'OM DEPOK', 'zendepok.oprt@gmail.com', 'TO', 'OM', true, false),
    ('112', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('112', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('112', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('112', 'Rcpt Depok', 'reservation.zendepok@gmail.com', 'TO', 'Reception', true, false),
    ('112', 'Mr. Ferry', 'ferry.humato@gmail.com', 'TO', 'Owner / Partner', true, false),
    ('112', 'Mr. Sendhy', 'sendhym@gmail.com', 'TO', 'Owner / Partner', true, false),
    ('112', 'ADM DEPOK NEW', 'zendepok.adm2025@gmail.com', 'TO', 'Admin Outlet', true, false),

    -- 115: ZEN MAKASSAR (bc_maks) - 7 rows
    ('115', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('115', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('115', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('115', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('115', 'Rcpt Maks', 'reservation.zenmakassar@gmail.com', 'TO', 'Reception', true, false),
    ('115', 'OM Maks New', 'zenmksr.operational@gmail.com', 'TO', 'OM', true, false),
    ('115', 'Adm Maks New', 'zenmakassar.adm2025@gmail.com', 'TO', 'Admin Outlet', true, false),

    -- 116: ZEN MEKARWANGI (bc_mekar) - 11 rows
    ('116', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('116', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('116', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('116', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('116', 'ZenMaw Rcp', 'reservation.zenmekarwangi@gmail.com', 'TO', 'Reception', true, false),
    ('116', 'ZenMaW Adm', 'zenmekarwangi.adm2026@gmail.com', 'TO', 'Admin Outlet', true, false),
    ('116', 'ZenMaw SPV', 'zenmekarwangi.spv@gmail.com', 'TO', 'SPV', true, false),
    ('116', 'Mr Adi', 'adi2822@gmail.com', 'TO', 'Owner / Partner', true, false),
    ('116', 'Mr Dony', 'dhartanto2020@gmail.com', 'TO', 'Owner / Partner', true, false),
    ('116', 'Mr Faza', 'zhazhaliem1@gmail.com', 'TO', 'Owner / Partner', true, false),
    ('116', 'OM ZMAW', 'zenmaw.operational@gmail.com', 'TO', 'OM', true, false),

    -- 117: ZEN KOTA BARU PARAHYANGAN (bc_padalarang) - 12 rows
    ('117', 'BORIST', 'borist.nababan@gmail.com', 'TO', 'IT / Owner Test', true, true),
    ('117', 'Mr ADR', 'andrie.report@gmail.com', 'TO', 'Manajemen', true, false),
    ('117', 'Mr TSK', 'tsk.zen@gmail.com', 'TO', 'Manajemen', true, false),
    ('117', 'Mr Jacky', 'jacky.domain@gmail.com', 'TO', 'Manajemen', true, false),
    ('117', 'RCP ZKAB', 'reservation.zenkbp@gmail.com', 'TO', 'Reception', true, false),
    ('117', 'ADM ZKAB', 'zenkab.adm2024@gmail.com', 'TO', 'Admin Outlet', true, false),
    ('117', 'OM ZKAB', 'zenkbp.operational@gmail.com', 'TO', 'OM', true, false),
    ('117', 'IBU MEIJLIA', 'meijlia@icloud.com', 'TO', 'Owner / Partner', true, false),
    ('117', 'Mr. IVAN', 'ivanekaputra11@gmail.com', 'TO', 'Owner / Partner', true, false),
    ('117', 'Mr. ERIC', 'ericsetiawan1705@gmail.com', 'TO', 'Owner / Partner', true, false),
    ('117', 'Mr. JUN', 'junius.hartono@gmail.com', 'TO', 'Owner / Partner', true, false),
    ('117', 'Mr. MUL', 'mulyadisaputra88@gmail.com', 'TO', 'Owner / Partner', true, false)
ON CONFLICT (kode_outlet, email) DO NOTHING;

-- 5. RPC: get_outlet_daily_email_recipients (service_role ONLY for n8n)
DROP FUNCTION IF EXISTS public.get_outlet_daily_email_recipients(TEXT);

CREATE OR REPLACE FUNCTION public.get_outlet_daily_email_recipients(
    p_kode_outlet TEXT
)
RETURNS TABLE (
    email TEXT,
    nama_kontak TEXT,
    recipient_type TEXT,
    role_label TEXT,
    kode_outlet TEXT
)
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
    v_outlet TEXT := NULLIF(TRIM(COALESCE(p_kode_outlet, '')), '');
BEGIN
    IF v_outlet IS NULL THEN
        RAISE EXCEPTION 'p_kode_outlet is required.' USING ERRCODE = '22023';
    END IF;

    RETURN QUERY
    SELECT
        r.email,
        r.nama_kontak,
        r.recipient_type,
        r.role_label,
        r.kode_outlet
    FROM public.automation_outlet_email_recipients r
    WHERE r.kode_outlet = v_outlet
      AND r.active = true
      AND r.daily_outlet_report = true
    ORDER BY
        CASE r.recipient_type WHEN 'TO' THEN 1 WHEN 'CC' THEN 2 ELSE 3 END ASC,
        r.nama_kontak ASC,
        r.email ASC;
END;
$$;

REVOKE ALL ON FUNCTION public.get_outlet_daily_email_recipients(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.get_outlet_daily_email_recipients(TEXT) TO service_role;
