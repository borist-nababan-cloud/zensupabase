-- ============================================================================
-- Migration: RPC public.update_own_full_name
-- Date: 2026-12-18
-- Description:
--   Allows an authenticated WHM user to safely update ONLY their own
--   full_name in public.users_profile (and sync public.profiles.full_name)
--   without exposing direct UPDATE privileges on user_role or kode_outlet.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.update_own_full_name(p_full_name TEXT)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_uid UUID := auth.uid();
  v_name TEXT := regexp_replace(TRIM(COALESCE(p_full_name, '')), '\s+', ' ', 'g');
  v_now TIMESTAMPTZ := NOW();
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'Autentikasi diperlukan untuk memperbarui profil.'
      USING ERRCODE = '42501';
  END IF;

  IF char_length(v_name) < 2 THEN
    RAISE EXCEPTION 'Nama lengkap wajib diisi minimal 2 karakter.'
      USING ERRCODE = '22023';
  END IF;

  IF char_length(v_name) > 100 THEN
    RAISE EXCEPTION 'Nama lengkap maksimal 100 karakter.'
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.users_profile
  SET
    full_name = v_name,
    updated_at = v_now
  WHERE uid = v_uid;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Profil pengguna tidak ditemukan.'
      USING ERRCODE = 'P0002';
  END IF;

  UPDATE public.profiles
  SET
    full_name = v_name,
    updated_at = v_now
  WHERE id = v_uid::text;

  RETURN jsonb_build_object(
    'success', true,
    'uid', v_uid,
    'full_name', v_name,
    'updated_at', v_now
  );
END;
$$;

REVOKE ALL ON FUNCTION public.update_own_full_name(TEXT) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.update_own_full_name(TEXT) FROM anon;
GRANT EXECUTE ON FUNCTION public.update_own_full_name(TEXT) TO authenticated, service_role;
