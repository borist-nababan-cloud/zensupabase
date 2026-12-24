# ==============================================================================
# Script: restore_prod_bookings_today_to_staging.ps1
# Description: Exports web_bookings, web_booking_guests, and
#              web_booking_notification_logs for a single booking_date from
#              Production Supabase and restores them safely into Staging
#              Supabase with contact masking (Option A) and FK sanitization.
#              Does NOT touch Production data or Staging historical dates,
#              users_profile, profiles, web_members, web_booking_requests, or
#              ot_pos_gc_compliment.
# ==============================================================================

param (
    [string]$BookingDate = (Get-Date).ToString("yyyy-MM-dd"),
    [string]$ReuseDumpDir = ""
)

Set-StrictMode -Off
$ErrorActionPreference = "Stop"

if ($BookingDate -notmatch '^\d{4}-\d{2}-\d{2}$') {
    Write-Error "Invalid -BookingDate format '$BookingDate'. Expected YYYY-MM-DD."
    exit 1
}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
$envPath = Join-Path $scriptDir ".env"

if (-not (Test-Path $envPath)) {
    Write-Error "Could not find .env file at $envPath"
    exit 1
}

Write-Host "Loading .env configuration..." -ForegroundColor Cyan
Get-Content $envPath | ForEach-Object {
    $line = $_.Trim()
    if ($line -and -not $line.StartsWith("#") -and $line.Contains("=")) {
        $parts = $line.Split("=", 2)
        $key = $parts[0].Trim()
        $val = $parts[1].Trim()
        [System.Environment]::SetEnvironmentVariable($key, $val, [System.EnvironmentVariableTarget]::Process)
    }
}

$prodUrl = [System.Environment]::GetEnvironmentVariable("SUPABASE_DB_URL_PROD")
$stagingUrl = [System.Environment]::GetEnvironmentVariable("SUPABASE_DB_URL_STAGING")
$env:PGCONNECT_TIMEOUT = "30"

if (-not $prodUrl -or -not $stagingUrl) {
    Write-Error "Both SUPABASE_DB_URL_PROD and SUPABASE_DB_URL_STAGING must be set in .env"
    exit 1
}

$psqlPath = "C:\Program Files\PostgreSQL\18\bin\psql.exe"
if (-not (Test-Path $psqlPath)) {
    $foundPsql = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($foundPsql) {
        $psqlPath = $foundPsql.Source
    } else {
        Write-Error "psql.exe not found! Please check PostgreSQL installation path."
        exit 1
    }
}

if ($ReuseDumpDir) {
    if (-not (Test-Path $ReuseDumpDir)) {
        Write-Error "ReuseDumpDir not found: $ReuseDumpDir"
        exit 1
    }
    $dumpFolder = $ReuseDumpDir
    Write-Host "Reusing existing dump folder: $dumpFolder" -ForegroundColor Yellow
} else {
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $dumpFolder = Join-Path $scriptDir "backups\bookings_today_$timestamp"
    New-Item -ItemType Directory -Path $dumpFolder -Force | Out-Null
}

$bookingsCsv = (Join-Path $dumpFolder "web_bookings.csv").Replace('\', '/')
$guestsCsv = (Join-Path $dumpFolder "web_booking_guests.csv").Replace('\', '/')
$logsCsv = (Join-Path $dumpFolder "web_booking_notification_logs.csv").Replace('\', '/')
$restoreSqlPath = Join-Path $dumpFolder "restore_bookings_today.sql"

if ($ReuseDumpDir) {
    foreach ($requiredCsv in @($bookingsCsv, $guestsCsv, $logsCsv)) {
        if (-not (Test-Path $requiredCsv)) {
            Write-Error "Required CSV missing in ReuseDumpDir: $requiredCsv"
            exit 1
        }
    }
    Write-Host "Skipping Production export (reusing existing CSV files)." -ForegroundColor Cyan
} else {
    Write-Host "Exporting Production booking data for date $BookingDate into $dumpFolder ..." -ForegroundColor Cyan

    $exportBookingsCmd = "\copy (SELECT id, booking_number, kode_outlet, booking_date, booking_time, contact_name, contact_phone_wa, contact_member_id, guest_count, source, status, notes, created_by, created_at, updated_by, updated_at FROM public.web_bookings WHERE booking_date = '$BookingDate' ORDER BY booking_time ASC, id ASC) TO '$bookingsCsv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8')"
    & $psqlPath $prodUrl -v ON_ERROR_STOP=1 -c $exportBookingsCmd
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to export web_bookings from Production."
        exit 1
    }

    $exportGuestsCmd = "\copy (SELECT g.id, g.booking_id, g.guest_order, g.guest_name, g.guest_phone_wa, g.guest_gender, g.member_id, g.service_type, g.therapist_kodekaryawan, g.therapist_idkaryawan, g.therapist_name, g.guest_notes, g.created_at, g.updated_at FROM public.web_booking_guests g JOIN public.web_bookings b ON b.id = g.booking_id WHERE b.booking_date = '$BookingDate' ORDER BY g.booking_id ASC, g.guest_order ASC) TO '$guestsCsv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8')"
    & $psqlPath $prodUrl -v ON_ERROR_STOP=1 -c $exportGuestsCmd
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to export web_booking_guests from Production."
        exit 1
    }

    $exportLogsCmd = "\copy (SELECT l.id, l.booking_id, l.request_id, l.kode_outlet, l.channel, l.recipient, l.status, l.provider, l.error_message, l.provider_response, l.triggered_by, l.is_resend, l.created_at, l.sent_at, l.notification_type FROM public.web_booking_notification_logs l JOIN public.web_bookings b ON b.id = l.booking_id WHERE b.booking_date = '$BookingDate' ORDER BY l.created_at ASC) TO '$logsCsv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8')"
    & $psqlPath $prodUrl -v ON_ERROR_STOP=1 -c $exportLogsCmd
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Failed to export web_booking_notification_logs from Production."
        exit 1
    }
}

Write-Host "Building Staging masked & FK-safe restore SQL..." -ForegroundColor Cyan

$sqlContent = @"
BEGIN;

CREATE TEMP TABLE tmp_web_bookings (LIKE public.web_bookings);
CREATE TEMP TABLE tmp_web_booking_guests (LIKE public.web_booking_guests);
CREATE TEMP TABLE tmp_web_booking_notification_logs (LIKE public.web_booking_notification_logs);

\copy tmp_web_bookings (id, booking_number, kode_outlet, booking_date, booking_time, contact_name, contact_phone_wa, contact_member_id, guest_count, source, status, notes, created_by, created_at, updated_by, updated_at) FROM '$bookingsCsv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8');
\copy tmp_web_booking_guests (id, booking_id, guest_order, guest_name, guest_phone_wa, guest_gender, member_id, service_type, therapist_kodekaryawan, therapist_idkaryawan, therapist_name, guest_notes, created_at, updated_at) FROM '$guestsCsv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8');
\copy tmp_web_booking_notification_logs (id, booking_id, request_id, kode_outlet, channel, recipient, status, provider, error_message, provider_response, triggered_by, is_resend, created_at, sent_at, notification_type) FROM '$logsCsv' WITH (FORMAT csv, HEADER true, ENCODING 'UTF8');

-- Masking kontak (Opsi A) agar 100% aman dari salah kirim di Staging
WITH numbered AS (
    SELECT id, ROW_NUMBER() OVER (ORDER BY booking_time ASC, id ASC) AS rn
    FROM tmp_web_bookings
    WHERE NULLIF(TRIM(COALESCE(contact_phone_wa, '')), '') IS NOT NULL
)
UPDATE tmp_web_bookings b
SET contact_phone_wa = '62800000' || lpad(n.rn::text, 5, '0')
FROM numbered n
WHERE b.id = n.id;

WITH numbered AS (
    SELECT id, ROW_NUMBER() OVER (ORDER BY booking_id ASC, guest_order ASC, id ASC) AS rn
    FROM tmp_web_booking_guests
    WHERE NULLIF(TRIM(COALESCE(guest_phone_wa, '')), '') IS NOT NULL
)
UPDATE tmp_web_booking_guests g
SET guest_phone_wa = '62800001' || lpad(n.rn::text, 5, '0')
FROM numbered n
WHERE g.id = n.id;

UPDATE tmp_web_booking_notification_logs
SET recipient = CASE
        WHEN UPPER(COALESCE(channel, '')) = 'WHATSAPP' THEN '6280000000000'
        WHEN UPPER(COALESCE(channel, '')) = 'EMAIL' THEN 'staging-masked@example.invalid'
        ELSE 'masked-staging'
    END,
    provider_response = NULL;

-- Laporan & sanitasi FK terhadap data Staging
DO `$`$
DECLARE
    v_missing_outlet INT;
    v_nulled_contact_member INT;
    v_nulled_guest_member INT;
    v_matched_therapist INT;
    v_nulled_therapist INT;
    v_nulled_request INT;
    v_nulled_created_by INT;
    v_nulled_updated_by INT;
    v_nulled_triggered_by INT;
BEGIN
    SELECT COUNT(*) INTO v_missing_outlet
    FROM tmp_web_bookings b
    WHERE b.kode_outlet NOT IN (SELECT kode_outlet FROM public.master_outlet);

    DELETE FROM tmp_web_bookings b
    WHERE b.kode_outlet NOT IN (SELECT kode_outlet FROM public.master_outlet);

    UPDATE tmp_web_bookings b
    SET contact_member_id = NULL
    WHERE b.contact_member_id IS NOT NULL
      AND b.contact_member_id NOT IN (SELECT id FROM public.web_members);
    GET DIAGNOSTICS v_nulled_contact_member = ROW_COUNT;

    UPDATE tmp_web_booking_guests g
    SET member_id = NULL
    WHERE g.member_id IS NOT NULL
      AND g.member_id NOT IN (SELECT id FROM public.web_members);
    GET DIAGNOSTICS v_nulled_guest_member = ROW_COUNT;

    SELECT COUNT(*) INTO v_matched_therapist
    FROM tmp_web_booking_guests g
    WHERE g.therapist_kodekaryawan IS NOT NULL
      AND g.therapist_kodekaryawan IN (SELECT kodekaryawan FROM public.ot_hrd_karyawan_info);

    UPDATE tmp_web_booking_guests g
    SET therapist_kodekaryawan = NULL
    WHERE g.therapist_kodekaryawan IS NOT NULL
      AND g.therapist_kodekaryawan NOT IN (SELECT kodekaryawan FROM public.ot_hrd_karyawan_info);
    GET DIAGNOSTICS v_nulled_therapist = ROW_COUNT;

    UPDATE tmp_web_booking_notification_logs l
    SET request_id = NULL
    WHERE l.request_id IS NOT NULL
      AND l.request_id NOT IN (SELECT id FROM public.web_booking_requests);
    GET DIAGNOSTICS v_nulled_request = ROW_COUNT;

    UPDATE tmp_web_bookings b
    SET created_by = NULL
    WHERE b.created_by IS NOT NULL
      AND b.created_by NOT IN (SELECT id FROM auth.users);
    GET DIAGNOSTICS v_nulled_created_by = ROW_COUNT;

    UPDATE tmp_web_bookings b
    SET updated_by = NULL
    WHERE b.updated_by IS NOT NULL
      AND b.updated_by NOT IN (SELECT id FROM auth.users);
    GET DIAGNOSTICS v_nulled_updated_by = ROW_COUNT;

    UPDATE tmp_web_booking_notification_logs l
    SET triggered_by = NULL
    WHERE l.triggered_by IS NOT NULL
      AND l.triggered_by NOT IN (SELECT id FROM auth.users);
    GET DIAGNOSTICS v_nulled_triggered_by = ROW_COUNT;

    RAISE NOTICE 'Sanitasi FK: missing_outlet=%, nulled_contact_member=%, nulled_guest_member=%, matched_therapist=%, nulled_therapist=%, nulled_request=%, nulled_created_by=%, nulled_updated_by=%, nulled_triggered_by=%',
        v_missing_outlet, v_nulled_contact_member, v_nulled_guest_member, v_matched_therapist, v_nulled_therapist, v_nulled_request, v_nulled_created_by, v_nulled_updated_by, v_nulled_triggered_by;
END `$`$;

-- Idempotent replace hanya untuk tanggal target (tidak menyentuh tanggal lain)
DELETE FROM public.web_bookings
WHERE booking_date = '$BookingDate'
   OR id IN (SELECT id FROM tmp_web_bookings)
   OR booking_number IN (SELECT booking_number FROM tmp_web_bookings);

INSERT INTO public.web_bookings (
    id, booking_number, kode_outlet, booking_date, booking_time,
    contact_name, contact_phone_wa, contact_member_id, guest_count,
    source, status, notes, created_by, created_at, updated_by, updated_at
)
SELECT
    id, booking_number, kode_outlet, booking_date, booking_time,
    contact_name, contact_phone_wa, contact_member_id, guest_count,
    source, status, notes, created_by, created_at, updated_by, updated_at
FROM tmp_web_bookings;

INSERT INTO public.web_booking_guests (
    id, booking_id, guest_order, guest_name, guest_phone_wa, guest_gender,
    member_id, service_type, therapist_kodekaryawan, therapist_idkaryawan,
    therapist_name, guest_notes, created_at, updated_at
)
SELECT
    g.id, g.booking_id, g.guest_order, g.guest_name, g.guest_phone_wa, g.guest_gender,
    g.member_id, g.service_type, g.therapist_kodekaryawan, g.therapist_idkaryawan,
    g.therapist_name, g.guest_notes, g.created_at, g.updated_at
FROM tmp_web_booking_guests g
WHERE g.booking_id IN (SELECT id FROM public.web_bookings);

INSERT INTO public.web_booking_notification_logs (
    id, booking_id, request_id, kode_outlet, channel, recipient, status,
    provider, error_message, provider_response, triggered_by, is_resend,
    created_at, sent_at, notification_type
)
SELECT
    l.id, l.booking_id, l.request_id, l.kode_outlet, l.channel, l.recipient, l.status,
    l.provider, l.error_message, l.provider_response, l.triggered_by, l.is_resend,
    l.created_at, l.sent_at, l.notification_type
FROM tmp_web_booking_notification_logs l
WHERE l.booking_id IN (SELECT id FROM public.web_bookings)
  AND l.kode_outlet IN (SELECT kode_outlet FROM public.master_outlet);

COMMIT;
"@

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($restoreSqlPath, $sqlContent, $utf8NoBom)

Write-Host "Restoring masked bookings into Staging..." -ForegroundColor Cyan
& $psqlPath $stagingUrl -v ON_ERROR_STOP=1 -f $restoreSqlPath
if ($LASTEXITCODE -ne 0) {
    Write-Error "Failed to restore booking data into Staging."
    exit 1
}

Write-Host "Restore completed successfully for booking_date = $BookingDate." -ForegroundColor Green
Write-Host "Dump folder: $dumpFolder" -ForegroundColor DarkGray
