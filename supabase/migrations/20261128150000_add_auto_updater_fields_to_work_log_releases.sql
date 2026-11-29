-- ==============================================================================
-- MIGRATION: 20261128150000_add_auto_updater_fields_to_work_log_releases.sql
-- Description:
--   1. Add SHA-256 package/binary checksums, optional canary target_outlets,
--      and is_mandatory flag to public.work_log_releases for ZenUpdater.
--   2. Enforce valid 64-char hex format constraints idempotently.
--   3. Keep existing RLS policies intact (public SELECT, Role 8 write ONLY).
-- ==============================================================================

ALTER TABLE public.work_log_releases
    ADD COLUMN IF NOT EXISTS sha256 TEXT,
    ADD COLUMN IF NOT EXISTS exe_sha256 TEXT,
    ADD COLUMN IF NOT EXISTS target_outlets TEXT[] DEFAULT NULL,
    ADD COLUMN IF NOT EXISTS is_mandatory BOOLEAN NOT NULL DEFAULT false;

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = 'chk_work_log_releases_sha256'
          AND conrelid = 'public.work_log_releases'::regclass
    ) THEN
        ALTER TABLE public.work_log_releases
            ADD CONSTRAINT chk_work_log_releases_sha256
            CHECK (sha256 IS NULL OR sha256 ~ '^[0-9a-fA-F]{64}$');
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM pg_constraint
        WHERE conname = 'chk_work_log_releases_exe_sha256'
          AND conrelid = 'public.work_log_releases'::regclass
    ) THEN
        ALTER TABLE public.work_log_releases
            ADD CONSTRAINT chk_work_log_releases_exe_sha256
            CHECK (exe_sha256 IS NULL OR exe_sha256 ~ '^[0-9a-fA-F]{64}$');
    END IF;
END $$;

COMMENT ON COLUMN public.work_log_releases.sha256 IS 'Checksum SHA-256 berkas rilis yang diunggah (.zip/.exe/.apk) untuk verifikasi integritas unduhan.';
COMMENT ON COLUMN public.work_log_releases.exe_sha256 IS 'Checksum SHA-256 berkas .exe utama di dalam paket (atau .exe langsung) sebagai sidik jari anti-loop.';
COMMENT ON COLUMN public.work_log_releases.target_outlets IS 'Daftar kode_outlet target Canary Rollout (NULL = berlaku untuk seluruh cabang).';
COMMENT ON COLUMN public.work_log_releases.is_mandatory IS 'Menandai rilis kritis; opsi tunda pada ZenUpdater dikurangi menjadi 15 menit.';

NOTIFY pgrst, 'reload schema';
