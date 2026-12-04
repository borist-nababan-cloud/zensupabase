-- ==============================================================================
-- MIGRATION: 20261204155500_alter_hrd_report_tr_nilai_guest_numeric.sql
-- Description:
--   Change public.hrd_report_tr.nilai_guest from INTEGER to NUMERIC(5,2)
--   to store scaled 0-10 average guest rating (tr_rate * 2) accurately.
-- ==============================================================================

SET ROLE postgres;

UPDATE public.hrd_report_tr
SET nilai_guest = 0
WHERE nilai_guest IS NULL;

ALTER TABLE public.hrd_report_tr
    ALTER COLUMN nilai_guest TYPE NUMERIC(5,2)
    USING COALESCE(nilai_guest, 0)::NUMERIC(5,2);

ALTER TABLE public.hrd_report_tr
    ALTER COLUMN nilai_guest SET DEFAULT 0,
    ALTER COLUMN nilai_guest SET NOT NULL;

NOTIFY pgrst, 'reload schema';
