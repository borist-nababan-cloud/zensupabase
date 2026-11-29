-- ==============================================================================
-- MIGRATION: 20261128225000_create_hrd_presensi_and_jadwal_tables.sql
-- Description:
--   Create HRD attendance reference, shift master, schedule, leave, and permit
--   tables synced from outlet MySQL databases for Therapist Flow & HRD modules:
--     1. public.hrd_presensi_tag    <- ben_presensi_tag
--     2. public.hrd_master_shift    <- ben_shift
--     3. public.hrd_jadwal_tetap    <- ben_hrd_jadwal_tetap
--     4. public.hrd_jadwal_harian   <- ben_hrd_jadwal_local (deduplicated per day)
--     5. public.hrd_presensi_cuti   <- ben_presensi_cuti
--     6. public.hrd_presensi_ijin   <- ben_presensi_ijin
-- ==============================================================================

SET ROLE postgres;

-- Shared updated_at trigger function
CREATE OR REPLACE FUNCTION public.fn_hrd_presensi_set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at := now();
    RETURN NEW;
END;
$$;

-- ------------------------------------------------------------------------------
-- 1. public.hrd_presensi_tag <- ben_presensi_tag (per-outlet tag/penalty master)
-- ------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.hrd_presensi_tag (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet VARCHAR(3) NOT NULL,
    tagid VARCHAR(3) NOT NULL,
    namatag VARCHAR(255),
    harikerja INTEGER,
    um INTEGER,
    transport INTEGER,
    byhour VARCHAR(1) DEFAULT 'N',
    denda NUMERIC(15,2) DEFAULT 0,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by TEXT,
    synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_hrd_presensi_tag_outlet_tagid UNIQUE (kode_outlet, tagid),
    CONSTRAINT fk_hrd_presensi_tag_outlet FOREIGN KEY (kode_outlet)
        REFERENCES public.master_outlet (kode_outlet)
        ON DELETE RESTRICT
        ON UPDATE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_hrd_presensi_tag_outlet
    ON public.hrd_presensi_tag (kode_outlet);

-- ------------------------------------------------------------------------------
-- 2. public.hrd_master_shift <- ben_shift (per-outlet shift definitions)
-- ------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.hrd_master_shift (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet VARCHAR(3) NOT NULL,
    local_autonum INTEGER NOT NULL,
    namashift VARCHAR(255),
    jmasuk TIME,
    jkeluar TIME,
    jamkerja INTEGER,
    overnight VARCHAR(1) DEFAULT 'N',
    aktif VARCHAR(1) DEFAULT 'Y',
    notes VARCHAR(255),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by TEXT,
    synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_hrd_master_shift_outlet_autonum UNIQUE (kode_outlet, local_autonum),
    CONSTRAINT fk_hrd_master_shift_outlet FOREIGN KEY (kode_outlet)
        REFERENCES public.master_outlet (kode_outlet)
        ON DELETE RESTRICT
        ON UPDATE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_hrd_master_shift_outlet_aktif
    ON public.hrd_master_shift (kode_outlet, aktif);

-- ------------------------------------------------------------------------------
-- 3. public.hrd_jadwal_tetap <- ben_hrd_jadwal_tetap (weekly shift templates)
-- ------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.hrd_jadwal_tetap (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet VARCHAR(3) NOT NULL,
    local_autonum INTEGER NOT NULL,
    namajadwal VARCHAR(255),
    smonday INTEGER,
    stues INTEGER,
    swed INTEGER,
    sthur INTEGER,
    sfri INTEGER,
    ssat INTEGER,
    ssun INTEGER,
    tagedit VARCHAR(1) DEFAULT 'I',
    lastedituser VARCHAR(30),
    lasteditdate TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by TEXT,
    synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_hrd_jadwal_tetap_outlet_autonum UNIQUE (kode_outlet, local_autonum),
    CONSTRAINT fk_hrd_jadwal_tetap_outlet FOREIGN KEY (kode_outlet)
        REFERENCES public.master_outlet (kode_outlet)
        ON DELETE RESTRICT
        ON UPDATE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_hrd_jadwal_tetap_outlet
    ON public.hrd_jadwal_tetap (kode_outlet);

-- ------------------------------------------------------------------------------
-- 4. public.hrd_jadwal_harian <- ben_hrd_jadwal_local (deduped daily schedule)
-- ------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.hrd_jadwal_harian (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet VARCHAR(3) NOT NULL,
    local_autonum BIGINT NOT NULL,
    kodekaryawan VARCHAR(30) NOT NULL,
    kodeshift INTEGER,
    nama_shift VARCHAR(255),
    is_off BOOLEAN NOT NULL DEFAULT false,
    is_overnight BOOLEAN NOT NULL DEFAULT false,
    tglmasuk DATE NOT NULL,
    jmasuk TIME,
    tglkeluar DATE,
    jkeluar TIME,
    notes VARCHAR(255),
    tagedit VARCHAR(1) DEFAULT 'I',
    lastedituser VARCHAR(30),
    lasteditdate TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by TEXT,
    synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_hrd_jadwal_harian_outlet_karyawan_tgl UNIQUE (kode_outlet, kodekaryawan, tglmasuk),
    CONSTRAINT fk_hrd_jadwal_harian_outlet FOREIGN KEY (kode_outlet)
        REFERENCES public.master_outlet (kode_outlet)
        ON DELETE RESTRICT
        ON UPDATE CASCADE,
    CONSTRAINT fk_hrd_jadwal_harian_karyawan FOREIGN KEY (kodekaryawan)
        REFERENCES public.ot_hrd_karyawan_info (kodekaryawan)
        ON DELETE RESTRICT
        ON UPDATE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_hrd_jadwal_harian_outlet_tgl_off
    ON public.hrd_jadwal_harian (kode_outlet, tglmasuk, is_off);

CREATE INDEX IF NOT EXISTS idx_hrd_jadwal_harian_karyawan_tgl
    ON public.hrd_jadwal_harian (kodekaryawan, tglmasuk);

CREATE INDEX IF NOT EXISTS idx_hrd_jadwal_harian_outlet_lastedit
    ON public.hrd_jadwal_harian (kode_outlet, lasteditdate DESC);

-- ------------------------------------------------------------------------------
-- 5. public.hrd_presensi_cuti <- ben_presensi_cuti (leave records + soft-cancel)
-- ------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.hrd_presensi_cuti (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet VARCHAR(3) NOT NULL,
    local_autonum BIGINT NOT NULL,
    nomorcuti VARCHAR(50),
    tglpengajuan DATE,
    kodekaryawan VARCHAR(30) NOT NULL,
    idkaryawan VARCHAR(5),
    tanggal DATE,
    keterangan VARCHAR(255),
    tglstart DATE,
    tglend DATE,
    jumlah NUMERIC(10,2),
    saldo NUMERIC(10,2),
    sisa NUMERIC(10,2),
    tagpresensi VARCHAR(3),
    is_cancelled BOOLEAN NOT NULL DEFAULT false,
    lastedituser VARCHAR(30),
    lasteditdate TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by TEXT,
    synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_hrd_presensi_cuti_outlet_autonum UNIQUE (kode_outlet, local_autonum),
    CONSTRAINT fk_hrd_presensi_cuti_outlet FOREIGN KEY (kode_outlet)
        REFERENCES public.master_outlet (kode_outlet)
        ON DELETE RESTRICT
        ON UPDATE CASCADE,
    CONSTRAINT fk_hrd_presensi_cuti_karyawan FOREIGN KEY (kodekaryawan)
        REFERENCES public.ot_hrd_karyawan_info (kodekaryawan)
        ON DELETE RESTRICT
        ON UPDATE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_hrd_presensi_cuti_outlet_tgl_cancel
    ON public.hrd_presensi_cuti (kode_outlet, tanggal, is_cancelled);

CREATE INDEX IF NOT EXISTS idx_hrd_presensi_cuti_karyawan_tgl
    ON public.hrd_presensi_cuti (kodekaryawan, tanggal);

-- ------------------------------------------------------------------------------
-- 6. public.hrd_presensi_ijin <- ben_presensi_ijin (sick/permit/absence records)
-- ------------------------------------------------------------------------------
CREATE TABLE IF NOT EXISTS public.hrd_presensi_ijin (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    kode_outlet VARCHAR(3) NOT NULL,
    local_autonum BIGINT NOT NULL,
    nomorijin VARCHAR(50),
    tglpengajuan DATE,
    kodekaryawan VARCHAR(30) NOT NULL,
    idkaryawan VARCHAR(5),
    tanggal DATE,
    keterangan VARCHAR(255),
    tagpresensi VARCHAR(3),
    is_cancelled BOOLEAN NOT NULL DEFAULT false,
    lastedituser VARCHAR(30),
    lasteditdate TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    created_by TEXT,
    synced_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT uq_hrd_presensi_ijin_outlet_autonum UNIQUE (kode_outlet, local_autonum),
    CONSTRAINT fk_hrd_presensi_ijin_outlet FOREIGN KEY (kode_outlet)
        REFERENCES public.master_outlet (kode_outlet)
        ON DELETE RESTRICT
        ON UPDATE CASCADE,
    CONSTRAINT fk_hrd_presensi_ijin_karyawan FOREIGN KEY (kodekaryawan)
        REFERENCES public.ot_hrd_karyawan_info (kodekaryawan)
        ON DELETE RESTRICT
        ON UPDATE CASCADE
);

CREATE INDEX IF NOT EXISTS idx_hrd_presensi_ijin_outlet_tgl_cancel
    ON public.hrd_presensi_ijin (kode_outlet, tanggal, is_cancelled);

CREATE INDEX IF NOT EXISTS idx_hrd_presensi_ijin_karyawan_tgl
    ON public.hrd_presensi_ijin (kodekaryawan, tanggal);

-- ------------------------------------------------------------------------------
-- 7. Triggers, RLS, Policies, and Grants (applied uniformly across all 6 tables)
-- ------------------------------------------------------------------------------
DO $$
DECLARE
    v_tbl TEXT;
    v_tables TEXT[] := ARRAY[
        'hrd_presensi_tag',
        'hrd_master_shift',
        'hrd_jadwal_tetap',
        'hrd_jadwal_harian',
        'hrd_presensi_cuti',
        'hrd_presensi_ijin'
    ];
    v_trg TEXT;
    v_pol TEXT;
BEGIN
    FOREACH v_tbl IN ARRAY v_tables
    LOOP
        v_trg := 'trg_' || v_tbl || '_updated_at';
        EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I;', v_trg, v_tbl);
        EXECUTE format(
            'CREATE TRIGGER %I BEFORE UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.fn_hrd_presensi_set_updated_at();',
            v_trg, v_tbl
        );

        EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY;', v_tbl);
        EXECUTE format('GRANT ALL ON TABLE public.%I TO postgres, service_role;', v_tbl);
        EXECUTE format('GRANT SELECT, INSERT, UPDATE ON TABLE public.%I TO anon, authenticated;', v_tbl);

        v_pol := 'Allow service role all on ' || v_tbl;
        IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = v_tbl AND policyname = v_pol) THEN
            EXECUTE format('CREATE POLICY %I ON public.%I AS PERMISSIVE FOR ALL TO service_role USING (true) WITH CHECK (true);', v_pol, v_tbl);
        END IF;

        v_pol := 'Allow authenticated read ' || v_tbl;
        IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = v_tbl AND policyname = v_pol) THEN
            EXECUTE format('CREATE POLICY %I ON public.%I AS PERMISSIVE FOR SELECT TO authenticated USING (true);', v_pol, v_tbl);
        END IF;

        v_pol := 'Allow authenticated insert ' || v_tbl;
        IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = v_tbl AND policyname = v_pol) THEN
            EXECUTE format('CREATE POLICY %I ON public.%I AS PERMISSIVE FOR INSERT TO authenticated WITH CHECK (true);', v_pol, v_tbl);
        END IF;

        v_pol := 'Allow authenticated update ' || v_tbl;
        IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = v_tbl AND policyname = v_pol) THEN
            EXECUTE format('CREATE POLICY %I ON public.%I AS PERMISSIVE FOR UPDATE TO authenticated USING (true) WITH CHECK (true);', v_pol, v_tbl);
        END IF;

        v_pol := 'Allow anon read ' || v_tbl;
        IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = v_tbl AND policyname = v_pol) THEN
            EXECUTE format('CREATE POLICY %I ON public.%I AS PERMISSIVE FOR SELECT TO anon USING (true);', v_pol, v_tbl);
        END IF;

        v_pol := 'Allow anon insert ' || v_tbl;
        IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = v_tbl AND policyname = v_pol) THEN
            EXECUTE format('CREATE POLICY %I ON public.%I AS PERMISSIVE FOR INSERT TO anon WITH CHECK (true);', v_pol, v_tbl);
        END IF;

        v_pol := 'Allow anon update ' || v_tbl;
        IF NOT EXISTS (SELECT 1 FROM pg_policies WHERE schemaname = 'public' AND tablename = v_tbl AND policyname = v_pol) THEN
            EXECUTE format('CREATE POLICY %I ON public.%I AS PERMISSIVE FOR UPDATE TO anon USING (true) WITH CHECK (true);', v_pol, v_tbl);
        END IF;
    END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';
