-- ==============================================================================
-- Migration: Set Default New OAuth / Auth User Role to 17 (MEMBER)
-- Date: 2026-12-11
-- Description:
--   1. Ensures master role 17 ('MEMBER') exists in public.role_user.
--   2. Changes column defaults on public.users_profile and public.profiles to 17.
--   3. Updates public.handle_new_user() trigger function so new Google OAuth
--      registrations (guest-rating, website, membersapp) receive role 17 ('MEMBER')
--      instead of 12 ('operational_staff'), while NEVER overwriting existing roles
--      on conflict.
--   4. Hardens public.approve_user_access() to validate role existence and sync
--      public.profiles.role from public.role_user.role_name upon approval.
--   5. Backfills legacy unlinked public guest accounts (role 12 -> 17) that have
--      no employee linkage and exist in public.web_members.
-- ==============================================================================

-- 1. Ensure master role 17 ('MEMBER') exists
INSERT INTO public.role_user (id, role_name, created_at)
VALUES (17, 'MEMBER', now())
ON CONFLICT (id) DO NOTHING;

-- 2. Update column defaults to 17 (MEMBER)
ALTER TABLE public.users_profile ALTER COLUMN user_role SET DEFAULT 17;
ALTER TABLE public.users_profile ALTER COLUMN role_user SET DEFAULT 17;
ALTER TABLE public.profiles ALTER COLUMN role_user SET DEFAULT 17;

-- 3. Update handle_new_user() trigger function
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_full_name TEXT;
    v_avatar_url TEXT;
    v_email TEXT;
BEGIN
    v_email := NEW.email;

    -- Extract full name from Google OAuth metadata
    v_full_name := COALESCE(
        NULLIF(NEW.raw_user_meta_data->>'full_name', ''),
        NULLIF(NEW.raw_user_meta_data->>'name', ''),
        split_part(v_email, '@', 1)
    );

    -- Extract avatar URL from Google OAuth metadata
    v_avatar_url := COALESCE(
        NULLIF(NEW.raw_user_meta_data->>'avatar_url', ''),
        NULLIF(NEW.raw_user_meta_data->>'picture', ''),
        ''
    );

    -- 3a. Sync to public.profiles (default Role 17 MEMBER for new users)
    INSERT INTO public.profiles (
        id,
        email,
        full_name,
        avatar_url,
        role,
        role_user,
        approval_status,
        is_active,
        created_at,
        updated_at
    ) VALUES (
        NEW.id::text,
        v_email,
        v_full_name,
        v_avatar_url,
        'MEMBER',
        17,
        'UNLINKED',
        false,
        now(),
        now()
    )
    ON CONFLICT (id) DO UPDATE SET
        full_name = COALESCE(NULLIF(EXCLUDED.full_name, ''), profiles.full_name),
        avatar_url = COALESCE(NULLIF(EXCLUDED.avatar_url, ''), profiles.avatar_url),
        email = EXCLUDED.email,
        updated_at = now();

    -- 3b. Sync to public.users_profile (default Role 17 MEMBER for new users)
    INSERT INTO public.users_profile (
        uid,
        email,
        full_name,
        avatar_url,
        user_role,
        role_user,
        approval_status,
        is_active,
        created_at,
        updated_at
    ) VALUES (
        NEW.id,
        v_email,
        v_full_name,
        v_avatar_url,
        17,
        17,
        'UNLINKED',
        false,
        now(),
        now()
    )
    ON CONFLICT (uid) DO UPDATE SET
        full_name = COALESCE(NULLIF(EXCLUDED.full_name, ''), users_profile.full_name),
        avatar_url = COALESCE(NULLIF(EXCLUDED.avatar_url, ''), users_profile.avatar_url),
        email = EXCLUDED.email,
        updated_at = now();

    RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;

-- Ensure triggers on auth.users remain attached to public.handle_new_user()
DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
    AFTER INSERT ON auth.users
    FOR EACH ROW
    EXECUTE FUNCTION public.handle_new_user();

DROP TRIGGER IF EXISTS on_auth_user_updated ON auth.users;
CREATE TRIGGER on_auth_user_updated
    AFTER UPDATE OF raw_user_meta_data, email ON auth.users
    FOR EACH ROW
    EXECUTE FUNCTION public.handle_new_user();

-- 4. Harden public.approve_user_access() to also sync profiles.role
CREATE OR REPLACE FUNCTION public.approve_user_access(p_target_uid UUID, p_role_user INT DEFAULT 12)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
DECLARE
    v_caller RECORD;
    v_target RECORD;
    v_caller_role INT;
    v_assigned_role INT;
    v_role_name TEXT;
BEGIN
    SELECT uid, role_user, user_role, kode_outlet
    INTO v_caller
    FROM public.users_profile
    WHERE uid = auth.uid();

    v_caller_role := COALESCE(v_caller.user_role, v_caller.role_user);

    IF NOT FOUND OR v_caller_role NOT IN (2, 6, 8) THEN
        RETURN jsonb_build_object('success', false, 'message', 'Akses ditolak. Hanya Admin Gerai, Master HRD, atau Superuser yang dapat menyetujui user.');
    END IF;

    SELECT uid, kode_outlet, full_name, email
    INTO v_target
    FROM public.users_profile
    WHERE uid = p_target_uid;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'message', 'Pengguna target tidak ditemukan.');
    END IF;

    IF v_caller_role = 6 THEN
        IF v_target.kode_outlet IS NULL OR v_target.kode_outlet != v_caller.kode_outlet THEN
            RETURN jsonb_build_object('success', false, 'message', 'Anda hanya dapat menyetujui staf dari gerai Anda sendiri (' || v_caller.kode_outlet || ').');
        END IF;
        v_assigned_role := 12;
    ELSE
        -- Role 2 (MASTER_HRD) & Role 8 (SUPERUSER)
        v_assigned_role := COALESCE(p_role_user, 12);
        IF v_caller_role = 2 AND v_assigned_role = 8 THEN
            RETURN jsonb_build_object('success', false, 'message', 'Akses ditolak. Hanya SUPERUSER (Role 8) yang dapat menetapkan Role 8.');
        END IF;
    END IF;

    -- Validate target role exists in public.role_user
    SELECT role_name
    INTO v_role_name
    FROM public.role_user
    WHERE id = v_assigned_role;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'message', 'Role ID ' || v_assigned_role || ' tidak valid atau tidak terdaftar di database.');
    END IF;

    UPDATE public.users_profile
    SET
        approval_status = 'APPROVED',
        is_active = true,
        role_user = v_assigned_role,
        user_role = v_assigned_role,
        approved_by = auth.uid(),
        approved_at = now(),
        rejected_reason = NULL,
        updated_at = now()
    WHERE uid = p_target_uid;

    UPDATE public.profiles
    SET
        approval_status = 'APPROVED',
        is_active = true,
        role = v_role_name,
        role_user = v_assigned_role,
        approved_by = auth.uid(),
        approved_at = now(),
        rejected_reason = NULL,
        updated_at = now()
    WHERE id = p_target_uid::text;

    RETURN jsonb_build_object('success', true, 'message', 'Pengguna ' || COALESCE(v_target.full_name, v_target.email) || ' berhasil disetujui dengan Role ' || v_assigned_role || '.');
END;
$$;

REVOKE ALL ON FUNCTION public.approve_user_access(UUID, INT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_user_access(UUID, INT) TO authenticated;

-- 5. Safe backfill of existing misclassified unlinked public guest accounts (role 12 -> 17)
WITH target_members AS (
    SELECT up.uid
    FROM public.users_profile up
    WHERE COALESCE(up.user_role, up.role_user) = 12
      AND COALESCE(up.approval_status, 'UNLINKED') = 'UNLINKED'
      AND COALESCE(up.is_active, false) = false
      AND up.kodekaryawan IS NULL
      AND up.kode_outlet IS NULL
      AND up.approved_at IS NULL
      AND EXISTS (
          SELECT 1
          FROM public.web_members wm
          WHERE wm.auth_user_id = up.uid
      )
),
upd_users_profile AS (
    UPDATE public.users_profile up
    SET
        user_role = 17,
        role_user = 17,
        updated_at = now()
    FROM target_members tm
    WHERE up.uid = tm.uid
    RETURNING up.uid
)
UPDATE public.profiles p
SET
    role = 'MEMBER',
    role_user = 17,
    updated_at = now()
FROM upd_users_profile u
WHERE p.id = u.uid::text;

NOTIFY pgrst, 'reload schema';
