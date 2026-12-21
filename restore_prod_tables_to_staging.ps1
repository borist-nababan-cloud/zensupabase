# ==============================================================================
# Script: restore_prod_tables_to_staging.ps1
# Description: Selectively dumps POS transaction, HRD attendance/payroll,
#              web_services (+ web_outlet_services), and
#              web_guest_rating_submissions tables from Production Supabase
#              and restores them safely into Staging Supabase without touching
#              auth users, profiles, web_members, web_bookings, or
#              ot_pos_gc_compliment rows.
# ==============================================================================

param (
    [bool]$IncludeWebServices = $true,
    [bool]$IncludeGuestRatings = $true,
    [bool]$IncludeHrdSchedule = $true,
    [switch]$OnlyHrdSchedule,
    [switch]$OnlyHrdPrefix,
    [string]$ReuseDumpDir = ""
)

Set-StrictMode -Off
$ErrorActionPreference = "Stop"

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
$pgDumpPath = "C:\Program Files\PostgreSQL\18\bin\pg_dump.exe"

if (-not (Test-Path $psqlPath)) {
    $foundPsql = Get-Command psql.exe -ErrorAction SilentlyContinue
    if ($foundPsql) { $psqlPath = $foundPsql.Source } else {
        Write-Error "psql.exe not found! Please check PostgreSQL installation path."
        exit 1
    }
}

if (-not (Test-Path $pgDumpPath)) {
    $foundPgDump = Get-Command pg_dump.exe -ErrorAction SilentlyContinue
    if ($foundPgDump) { $pgDumpPath = $foundPgDump.Source } else {
        Write-Error "pg_dump.exe not found! Please check PostgreSQL installation path."
        exit 1
    }
}

Write-Host "Using psql: $psqlPath" -ForegroundColor DarkGray
Write-Host "Using pg_dump: $pgDumpPath" -ForegroundColor DarkGray

if ($ReuseDumpDir) {
    if (-not (Test-Path $ReuseDumpDir)) {
        Write-Error "ReuseDumpDir not found: $ReuseDumpDir"
        exit 1
    }
    $dumpFolder = $ReuseDumpDir
    Write-Host "Reusing existing dump folder: $dumpFolder" -ForegroundColor Yellow
} else {
    $timestamp = Get-Date -Format "yyyyMMdd_HHmmss"
    $dumpFolder = Join-Path $scriptDir "backups\selective_$timestamp"
    if (-not (Test-Path $dumpFolder)) {
        New-Item -ItemType Directory -Path $dumpFolder -Force | Out-Null
    }
}

function Invoke-PgDumpTable {
    param (
        [string]$TableName,
        [string]$OutFile,
        [switch]$InsertsOnConflictDoNothing
    )
    $maxAttempts = 3
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        Write-Host "  -> Dumping public.$TableName (attempt $attempt/$maxAttempts)..." -NoNewline
        if ($InsertsOnConflictDoNothing) {
            & $pgDumpPath $prodUrl --data-only --schema=public --inserts --on-conflict-do-nothing -t "public.$TableName" -f $OutFile
        } else {
            & $pgDumpPath $prodUrl --data-only --schema=public -t "public.$TableName" -f $OutFile
        }
        if ($LASTEXITCODE -eq 0 -and (Test-Path $OutFile)) {
            $sizeKb = [math]::Round((Get-Item $OutFile).Length / 1KB, 1)
            Write-Host " OK ($sizeKb KB)" -ForegroundColor Green
            return
        }
        Write-Host " FAILED (exit $LASTEXITCODE)" -ForegroundColor Red
        if ($attempt -lt $maxAttempts) {
            Start-Sleep -Seconds 5
        }
    }
    Write-Error "Failed to dump table public.$TableName from Production after $maxAttempts attempts!"
    exit 1
}

function Invoke-PsqlFile {
    param (
        [string]$DbUrl,
        [string]$SqlFile,
        [string]$Label
    )
    $maxAttempts = 3
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        Write-Host "  -> $Label..." -NoNewline
        & $psqlPath $DbUrl -v ON_ERROR_STOP=1 -f $SqlFile --quiet
        $code = $LASTEXITCODE
        if ($code -eq 0) {
            Write-Host " OK" -ForegroundColor Green
            return
        }
        if ($code -eq 2 -and $attempt -lt $maxAttempts) {
            Write-Host " CONNECTION_ERR (exit 2), retrying in 5s..." -ForegroundColor Yellow
            Start-Sleep -Seconds 5
            continue
        }
        Write-Error "psql failed during: $Label ($SqlFile) with exit code $code"
        exit 1
    }
}

# ==============================================================================
# PHASE 1: Dump Production Data (or verify reused dump files)
# ==============================================================================
$posHrdTables = @(
    "ot_pos_trans_payment",
    "ot_pos_trans_payment_details",
    "ot_pos_trans_master",
    "ot_pos_trans_detail",
    "ot_hrd_absen_harian",
    "ot_hrd_karyawan_payroll_details",
    "ot_hrd_presensi_rekap"
)

$hrdScheduleTables = @(
    "hrd_presensi_tag",
    "hrd_master_shift",
    "hrd_jadwal_tetap",
    "hrd_jadwal_harian",
    "hrd_presensi_cuti",
    "hrd_presensi_ijin"
)

# All 17 public.hrd_* tables in exact topological order (parents before children)
$hrdPrefixTables = @(
    # Level 1
    "hrd_presensi_tag",
    "hrd_master_shift",
    "hrd_jadwal_tetap",
    "hrd_jadwal_harian",
    "hrd_presensi_cuti",
    "hrd_presensi_ijin",
    "hrd_report_tr_category",
    "hrd_report_tr",
    "hrd_master_faults",
    "hrd_kpi_master_faults",
    "hrd_report_kpi",
    # Level 2
    "hrd_report_tr_variable",
    "hrd_kpi_variable",
    "hrd_tr_faults",
    "hrd_kpi_faults",
    # Level 3
    "hrd_report_tr_detail",
    "hrd_report_kpi_detail"
)

if ($ReuseDumpDir) {
    Write-Host "`n========================================================" -ForegroundColor Cyan
    Write-Host "[PHASE 1] Verifying reused dump files in $dumpFolder..." -ForegroundColor Cyan
    Write-Host "========================================================" -ForegroundColor Cyan
    $requiredTables = @("master_outlet", "ot_hrd_karyawan_info")
    if ($OnlyHrdPrefix) {
        $requiredTables += $hrdPrefixTables
    } else {
        if (-not $OnlyHrdSchedule) {
            $requiredTables += $posHrdTables
            if ($IncludeWebServices) { $requiredTables += @("web_services", "web_outlet_services") }
            if ($IncludeGuestRatings) { $requiredTables += @("ot_pos_guest_rating", "web_guest_rating_submissions") }
        }
        if ($IncludeHrdSchedule -or $OnlyHrdSchedule) {
            $requiredTables += $hrdScheduleTables
        }
    }
    foreach ($tbl in $requiredTables) {
        $f = Join-Path $dumpFolder "$tbl.sql"
        if (-not (Test-Path $f)) {
            Write-Error "Missing required dump file in ReuseDumpDir: $f"
            exit 1
        }
        $sizeKb = [math]::Round((Get-Item $f).Length / 1KB, 1)
        Write-Host "  -> Verified $tbl.sql ($sizeKb KB)" -ForegroundColor Green
    }
} else {
    Write-Host "`n========================================================" -ForegroundColor Cyan
    Write-Host "[PHASE 1] Dumping selected tables from Production Supabase..." -ForegroundColor Cyan
    Write-Host "========================================================" -ForegroundColor Cyan

    Invoke-PgDumpTable -TableName "master_outlet" -OutFile (Join-Path $dumpFolder "master_outlet.sql") -InsertsOnConflictDoNothing
    Invoke-PgDumpTable -TableName "ot_hrd_karyawan_info" -OutFile (Join-Path $dumpFolder "ot_hrd_karyawan_info.sql")

    if ($OnlyHrdPrefix) {
        foreach ($tbl in $hrdPrefixTables) {
            Invoke-PgDumpTable -TableName $tbl -OutFile (Join-Path $dumpFolder "$tbl.sql")
        }
    } else {
        if (-not $OnlyHrdSchedule) {
            foreach ($tbl in $posHrdTables) {
                Invoke-PgDumpTable -TableName $tbl -OutFile (Join-Path $dumpFolder "$tbl.sql")
            }

            if ($IncludeWebServices) {
                Invoke-PgDumpTable -TableName "web_services" -OutFile (Join-Path $dumpFolder "web_services.sql")
                Invoke-PgDumpTable -TableName "web_outlet_services" -OutFile (Join-Path $dumpFolder "web_outlet_services.sql")
            }

            if ($IncludeGuestRatings) {
                Invoke-PgDumpTable -TableName "ot_pos_guest_rating" -OutFile (Join-Path $dumpFolder "ot_pos_guest_rating.sql")
                Invoke-PgDumpTable -TableName "web_guest_rating_submissions" -OutFile (Join-Path $dumpFolder "web_guest_rating_submissions.sql")
            }
        }

        if ($IncludeHrdSchedule -or $OnlyHrdSchedule) {
            foreach ($tbl in $hrdScheduleTables) {
                Invoke-PgDumpTable -TableName $tbl -OutFile (Join-Path $dumpFolder "$tbl.sql")
            }
        }
    }
}

# ==============================================================================
# PHASE 2: Non-Destructive Parent Master Sync in Staging
# ==============================================================================
Write-Host "`n========================================================" -ForegroundColor Cyan
Write-Host "[PHASE 2] Ensuring parent reference rows in Staging..." -ForegroundColor Cyan
Write-Host "========================================================" -ForegroundColor Cyan

Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "master_outlet.sql") -Label "Upserting missing master_outlet rows"

# Sync missing ot_hrd_karyawan_info safely (handles self-FK primary_kodekaryawan + dual unique keys)
$karyawanDump = Get-Content (Join-Path $dumpFolder "ot_hrd_karyawan_info.sql") -Raw -Encoding UTF8
$karyawanTempDumpFile = Join-Path $dumpFolder "_tmp_sync_karyawan_load.sql"
$karyawanDump.Replace("COPY public.ot_hrd_karyawan_info (", "COPY public._tmp_sync_karyawan (") | Set-Content -Path $karyawanTempDumpFile -Encoding UTF8

$karyawanPrepFile = Join-Path $dumpFolder "_prep_karyawan.sql"
@'
DROP TABLE IF EXISTS public._tmp_sync_karyawan;
CREATE TABLE public._tmp_sync_karyawan (LIKE public.ot_hrd_karyawan_info INCLUDING DEFAULTS);
'@ | Set-Content -Path $karyawanPrepFile -Encoding UTF8

$karyawanMergeFile = Join-Path $dumpFolder "_merge_karyawan.sql"
@'
BEGIN;
DO $$
DECLARE
    cols_insert text;
    cols_select text;
BEGIN
    SELECT
        string_agg(quote_ident(column_name), ', ' ORDER BY ordinal_position),
        string_agg(
            CASE WHEN column_name = 'primary_kodekaryawan' THEN 'NULL' ELSE quote_ident(column_name) END,
            ', ' ORDER BY ordinal_position
        )
    INTO cols_insert, cols_select
    FROM information_schema.columns
    WHERE table_schema = 'public'
      AND table_name = 'ot_hrd_karyawan_info'
      AND is_generated = 'NEVER';

    EXECUTE format(
        'INSERT INTO public.ot_hrd_karyawan_info (%s) SELECT %s FROM public._tmp_sync_karyawan t WHERE NOT EXISTS (SELECT 1 FROM public.ot_hrd_karyawan_info cur WHERE cur.kodekaryawan = t.kodekaryawan OR cur.id = t.id) ON CONFLICT DO NOTHING;',
        cols_insert, cols_select
    );

    -- Clear self-FK temporarily on all matching rows with primary_kodekaryawan set so fn_validate_karyawan_primary_link passes cleanly regardless of update order
    UPDATE public.ot_hrd_karyawan_info cur
    SET primary_kodekaryawan = NULL
    FROM public._tmp_sync_karyawan t
    WHERE cur.kodekaryawan = t.kodekaryawan
      AND cur.primary_kodekaryawan IS NOT NULL;

    -- Sync core HR attributes (outlet, dept, active, name, isadmin, foto_url, jadwaltetap, kodejadwal) before restoring primary_kodekaryawan
    UPDATE public.ot_hrd_karyawan_info cur
    SET kode_outlet = t.kode_outlet,
        departemen = t.departemen,
        active = t.active,
        namakaryawan = t.namakaryawan,
        isadmin = COALESCE(t.isadmin, cur.isadmin),
        foto_url = COALESCE(NULLIF(t.foto_url, ''), cur.foto_url),
        jadwaltetap = t.jadwaltetap,
        kodejadwal = t.kodejadwal
    FROM public._tmp_sync_karyawan t
    WHERE cur.kodekaryawan = t.kodekaryawan
      AND (
          cur.kode_outlet IS DISTINCT FROM t.kode_outlet
          OR cur.departemen IS DISTINCT FROM t.departemen
          OR cur.active IS DISTINCT FROM t.active
          OR cur.namakaryawan IS DISTINCT FROM t.namakaryawan
          OR cur.isadmin IS DISTINCT FROM COALESCE(t.isadmin, cur.isadmin)
          OR cur.foto_url IS DISTINCT FROM COALESCE(NULLIF(t.foto_url, ''), cur.foto_url)
          OR cur.jadwaltetap IS DISTINCT FROM t.jadwaltetap
          OR cur.kodejadwal IS DISTINCT FROM t.kodejadwal
      );

    UPDATE public.ot_hrd_karyawan_info cur
    SET primary_kodekaryawan = t.primary_kodekaryawan
    FROM public._tmp_sync_karyawan t
    WHERE cur.kodekaryawan = t.kodekaryawan
      AND cur.primary_kodekaryawan IS NULL
      AND t.primary_kodekaryawan IS NOT NULL
      AND EXISTS (SELECT 1 FROM public.ot_hrd_karyawan_info p WHERE p.kodekaryawan = t.primary_kodekaryawan);
END $$;
DROP TABLE IF EXISTS public._tmp_sync_karyawan;
COMMIT;
'@ | Set-Content -Path $karyawanMergeFile -Encoding UTF8

Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $karyawanPrepFile -Label "Creating temp table for ot_hrd_karyawan_info"
Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $karyawanTempDumpFile -Label "Loading Production karyawan into temp table"
Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $karyawanMergeFile -Label "Inserting missing ot_hrd_karyawan_info rows"

if ($IncludeGuestRatings -and -not $OnlyHrdSchedule -and -not $OnlyHrdPrefix) {
    $grDump = Get-Content (Join-Path $dumpFolder "ot_pos_guest_rating.sql") -Raw -Encoding UTF8
    $grTempDumpFile = Join-Path $dumpFolder "_tmp_sync_guest_rating_load.sql"
    $grDump.Replace("COPY public.ot_pos_guest_rating (", "COPY public._tmp_sync_guest_rating (") | Set-Content -Path $grTempDumpFile -Encoding UTF8

    $grPrepFile = Join-Path $dumpFolder "_prep_guest_rating.sql"
    @'
DROP TABLE IF EXISTS public._tmp_sync_guest_rating;
CREATE TABLE public._tmp_sync_guest_rating (LIKE public.ot_pos_guest_rating INCLUDING DEFAULTS);
'@ | Set-Content -Path $grPrepFile -Encoding UTF8

    $grMergeFile = Join-Path $dumpFolder "_merge_guest_rating.sql"
    @'
BEGIN;
INSERT INTO public.ot_pos_guest_rating
SELECT * FROM public._tmp_sync_guest_rating
ON CONFLICT DO NOTHING;
DROP TABLE IF EXISTS public._tmp_sync_guest_rating;
COMMIT;
'@ | Set-Content -Path $grMergeFile -Encoding UTF8

    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $grPrepFile -Label "Creating temp table for ot_pos_guest_rating"
    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $grTempDumpFile -Label "Loading Production ot_pos_guest_rating into temp table"
    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $grMergeFile -Label "Upserting missing ot_pos_guest_rating parent rows"
}

# ==============================================================================
# PHASE 3: Selective Truncate & Restore (NO CASCADE)
# ==============================================================================
Write-Host "`n========================================================" -ForegroundColor Cyan
Write-Host "[PHASE 3] Restoring target tables into Staging..." -ForegroundColor Cyan
Write-Host "========================================================" -ForegroundColor Cyan

if (-not $OnlyHrdSchedule -and -not $OnlyHrdPrefix) {
    @'
TRUNCATE TABLE
    public.pos_trans_point_member,
    public.ot_pos_trans_detail,
    public.ot_pos_trans_payment_details,
    public.ot_pos_trans_payment,
    public.ot_pos_trans_master,
    public.ot_hrd_absen_harian,
    public.ot_hrd_karyawan_payroll_details,
    public.ot_hrd_presensi_rekap;
'@ | Set-Content -Path $truncatePosHrdFile -Encoding UTF8

    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $truncatePosHrdFile -Label "Truncating 7 POS/HRD target tables (no CASCADE)"

    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "ot_pos_trans_payment.sql") -Label "Restoring ot_pos_trans_payment"
    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "ot_pos_trans_payment_details.sql") -Label "Restoring ot_pos_trans_payment_details"

    # Load ot_pos_trans_master via temp table so member_id values not present in Staging web_members are safely nulled
    $masterDump = Get-Content (Join-Path $dumpFolder "ot_pos_trans_master.sql") -Raw -Encoding UTF8
    $masterTempDumpFile = Join-Path $dumpFolder "_tmp_sync_pos_master_load.sql"
    $masterDump.Replace("COPY public.ot_pos_trans_master (", "COPY public._tmp_sync_pos_master (") | Set-Content -Path $masterTempDumpFile -Encoding UTF8

    $masterPrepFile = Join-Path $dumpFolder "_prep_pos_master.sql"
    @'
DROP TABLE IF EXISTS public._tmp_sync_pos_master;
CREATE TABLE public._tmp_sync_pos_master (LIKE public.ot_pos_trans_master INCLUDING DEFAULTS);
'@ | Set-Content -Path $masterPrepFile -Encoding UTF8

    $masterMergeFile = Join-Path $dumpFolder "_merge_pos_master.sql"
    @'
BEGIN;
UPDATE public._tmp_sync_pos_master t
SET member_id = NULL
WHERE t.member_id IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM public.web_members wm WHERE wm.id = t.member_id);

ALTER TABLE public.ot_pos_trans_master DISABLE TRIGGER USER;
INSERT INTO public.ot_pos_trans_master
SELECT * FROM public._tmp_sync_pos_master;
ALTER TABLE public.ot_pos_trans_master ENABLE TRIGGER USER;

DROP TABLE IF EXISTS public._tmp_sync_pos_master;
COMMIT;
'@ | Set-Content -Path $masterMergeFile -Encoding UTF8

    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $masterPrepFile -Label "Creating temp table for ot_pos_trans_master"
    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $masterTempDumpFile -Label "Loading Production ot_pos_trans_master into temp table"
    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $masterMergeFile -Label "Restoring ot_pos_trans_master (FK-safe member_id)"

    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "ot_pos_trans_detail.sql") -Label "Restoring ot_pos_trans_detail"
    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "ot_hrd_absen_harian.sql") -Label "Restoring ot_hrd_absen_harian"
    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "ot_hrd_karyawan_payroll_details.sql") -Label "Restoring ot_hrd_karyawan_payroll_details"
    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "ot_hrd_presensi_rekap.sql") -Label "Restoring ot_hrd_presensi_rekap"

    if ($IncludeWebServices) {
        $prepWsFile = Join-Path $dumpFolder "_prep_web_services.sql"
        @'
BEGIN;
UPDATE public.ot_pos_gc_compliment
SET web_service_id = NULL
WHERE web_service_id IS NOT NULL;

DELETE FROM public.web_outlet_services;
DELETE FROM public.web_services;
COMMIT;
'@ | Set-Content -Path $prepWsFile -Encoding UTF8

        Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $prepWsFile -Label "Clearing web_services FK refs & deleting Staging web_services + web_outlet_services"
        Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "web_services.sql") -Label "Restoring web_services"
        Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "web_outlet_services.sql") -Label "Restoring web_outlet_services"
    }

    if ($IncludeGuestRatings) {
        $truncGuestRatingFile = Join-Path $dumpFolder "_truncate_guest_rating_sub.sql"
        @'
TRUNCATE TABLE public.web_guest_rating_submissions;
'@ | Set-Content -Path $truncGuestRatingFile -Encoding UTF8

        Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $truncGuestRatingFile -Label "Truncating web_guest_rating_submissions"
        Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "web_guest_rating_submissions.sql") -Label "Restoring web_guest_rating_submissions"
    }
}

if ($OnlyHrdPrefix) {
    $hrdAuthFkTables = @(
        "hrd_report_tr_category",
        "hrd_report_tr",
        "hrd_master_faults",
        "hrd_kpi_master_faults",
        "hrd_report_kpi",
        "hrd_report_tr_variable",
        "hrd_kpi_variable",
        "hrd_tr_faults",
        "hrd_kpi_faults"
    )

    $truncHrdPrefixSql = "TRUNCATE TABLE`n    " + (($hrdPrefixTables | ForEach-Object { "public.$_" }) -join ",`n    ") + ";"
    $truncHrdPrefixFile = Join-Path $dumpFolder "_truncate_hrd_prefix.sql"
    $truncHrdPrefixSql | Set-Content -Path $truncHrdPrefixFile -Encoding UTF8

    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $truncHrdPrefixFile -Label "Truncating all 17 hrd_* tables (no CASCADE)"

    foreach ($tbl in $hrdPrefixTables) {
        $srcDumpFile = Join-Path $dumpFolder "$tbl.sql"
        if ($hrdAuthFkTables -contains $tbl) {
            # Safely NULL created_by / update_by UUIDs that do not exist in Staging auth.users
            $tmpTbl = "_tmp_sync_$tbl"
            $tblDump = Get-Content $srcDumpFile -Raw -Encoding UTF8
            $tmpDumpFile = Join-Path $dumpFolder "_tmp_load_$tbl.sql"
            $tblDump.Replace("COPY public.$tbl (", "COPY public.$tmpTbl (") | Set-Content -Path $tmpDumpFile -Encoding UTF8

            $prepFile = Join-Path $dumpFolder "_prep_$tbl.sql"
            @"
DROP TABLE IF EXISTS public.$tmpTbl;
CREATE TABLE public.$tmpTbl (LIKE public.$tbl INCLUDING DEFAULTS);
"@ | Set-Content -Path $prepFile -Encoding UTF8

            $mergeFile = Join-Path $dumpFolder "_merge_$tbl.sql"
            @"
BEGIN;
UPDATE public.$tmpTbl t
SET created_by = NULL
WHERE t.created_by IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = t.created_by);

UPDATE public.$tmpTbl t
SET update_by = NULL
WHERE t.update_by IS NOT NULL
  AND NOT EXISTS (SELECT 1 FROM auth.users u WHERE u.id = t.update_by);

INSERT INTO public.$tbl
SELECT * FROM public.$tmpTbl;

DROP TABLE IF EXISTS public.$tmpTbl;
COMMIT;
"@ | Set-Content -Path $mergeFile -Encoding UTF8

            Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $prepFile -Label "Creating temp table for $tbl"
            Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $tmpDumpFile -Label "Loading Production $tbl into temp table"
            Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $mergeFile -Label "Restoring $tbl (FK-safe auth.users refs)"
        } else {
            Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $srcDumpFile -Label "Restoring $tbl"
        }
    }
} elseif ($IncludeHrdSchedule -or $OnlyHrdSchedule) {
    $truncHrdSchedFile = Join-Path $dumpFolder "_truncate_hrd_schedule.sql"
    @'
TRUNCATE TABLE
    public.hrd_presensi_ijin,
    public.hrd_presensi_cuti,
    public.hrd_jadwal_harian,
    public.hrd_jadwal_tetap,
    public.hrd_master_shift,
    public.hrd_presensi_tag;
'@ | Set-Content -Path $truncHrdSchedFile -Encoding UTF8

    Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $truncHrdSchedFile -Label "Truncating 6 HRD schedule/leave tables (no CASCADE)"

    foreach ($tbl in $hrdScheduleTables) {
        Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile (Join-Path $dumpFolder "$tbl.sql") -Label "Restoring $tbl"
    }
}

# Sync any serial sequences on restored tables
if (-not $OnlyHrdSchedule) {
$seqTableList = if ($OnlyHrdPrefix) {
    ($hrdPrefixTables | ForEach-Object { "'$_'" }) -join ",`n              "
} else {
    @(
        "'ot_pos_trans_payment'",
        "'ot_pos_trans_payment_details'",
        "'ot_pos_trans_master'",
        "'ot_pos_trans_detail'",
        "'ot_hrd_absen_harian'",
        "'ot_hrd_karyawan_payroll_details'",
        "'ot_hrd_presensi_rekap'",
        "'web_services'",
        "'web_outlet_services'",
        "'web_guest_rating_submissions'"
    ) -join ",`n              "
}
$syncSeqFile = Join-Path $dumpFolder "_sync_sequences.sql"
@"
DO `$`$
DECLARE
    rec record;
    seq_name text;
    max_val bigint;
BEGIN
    FOR rec IN
        SELECT table_name, column_name
        FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name IN (
              $seqTableList
          )
    LOOP
        seq_name := pg_get_serial_sequence(format('public.%I', rec.table_name), rec.column_name);
        IF seq_name IS NOT NULL THEN
            EXECUTE format('SELECT COALESCE(MAX(%I), 1) FROM public.%I', rec.column_name, rec.table_name) INTO max_val;
            EXECUTE format('SELECT setval(%L, %s)', seq_name, max_val);
        END IF;
    END LOOP;
END `$`$;
"@ | Set-Content -Path $syncSeqFile -Encoding UTF8

Invoke-PsqlFile -DbUrl $stagingUrl -SqlFile $syncSeqFile -Label "Synchronizing serial sequences"
}

# ==============================================================================
# PHASE 4: Verification (Production vs Staging Row Counts)
# ==============================================================================
Write-Host "`n========================================================" -ForegroundColor Cyan
Write-Host "[PHASE 4] Verifying Row Counts (Production vs Staging)..." -ForegroundColor Cyan
Write-Host "========================================================" -ForegroundColor Cyan

$verifyTableList = @("'master_outlet'", "'ot_hrd_karyawan_info'")
if ($OnlyHrdPrefix) {
    $verifyTableList += ($hrdPrefixTables | ForEach-Object { "'$_'" })
} else {
    if (-not $OnlyHrdSchedule) {
        $verifyTableList += @(
            "'ot_pos_trans_payment'",
            "'ot_pos_trans_payment_details'",
            "'ot_pos_trans_master'",
            "'ot_pos_trans_detail'",
            "'ot_hrd_absen_harian'",
            "'ot_hrd_karyawan_payroll_details'",
            "'ot_hrd_presensi_rekap'",
            "'web_services'",
            "'web_outlet_services'",
            "'ot_pos_guest_rating'",
            "'web_guest_rating_submissions'"
        )
    }
    if ($IncludeHrdSchedule -or $OnlyHrdSchedule) {
        $verifyTableList += ($hrdScheduleTables | ForEach-Object { "'$_'" })
    }
}
$verifyTableSql = $verifyTableList -join ",`n          "

$verifyFile = Join-Path $dumpFolder "_verify_counts.sql"
@"
SELECT table_name,
       (xpath('/row/cnt/text()', xml_count))[1]::text::int AS row_count
FROM (
    SELECT table_name,
           query_to_xml(format('SELECT count(*) AS cnt FROM public.%I', table_name), false, true, '') AS xml_count
    FROM information_schema.tables
    WHERE table_schema = 'public'
      AND table_name IN (
          $verifyTableSql
      )
) t
ORDER BY table_name;
"@ | Set-Content -Path $verifyFile -Encoding UTF8

Write-Host "`n[PRODUCTION ROW COUNTS]:" -ForegroundColor Yellow
& $psqlPath $prodUrl -v ON_ERROR_STOP=1 -f $verifyFile
if ($LASTEXITCODE -ne 0) { Write-Error "Verification query failed on Production!"; exit 1 }

Write-Host "`n[STAGING ROW COUNTS AFTER RESTORE]:" -ForegroundColor Green
& $psqlPath $stagingUrl -v ON_ERROR_STOP=1 -f $verifyFile
if ($LASTEXITCODE -ne 0) { Write-Error "Verification query failed on Staging!"; exit 1 }

$preservedFile = Join-Path $dumpFolder "_verify_preserved_staging.sql"
@'
SELECT tbl, cnt FROM (
    SELECT 'users_profile' AS tbl, count(*) AS cnt FROM public.users_profile
    UNION ALL SELECT 'profiles', count(*) FROM public.profiles
    UNION ALL SELECT 'web_members', count(*) FROM public.web_members
    UNION ALL SELECT 'web_bookings', count(*) FROM public.web_bookings
    UNION ALL SELECT 'web_booking_requests', count(*) FROM public.web_booking_requests
    UNION ALL SELECT 'ot_pos_gc_compliment', count(*) FROM public.ot_pos_gc_compliment
) s
ORDER BY tbl;
'@ | Set-Content -Path $preservedFile -Encoding UTF8

Write-Host "`n[STAGING PRESERVED TABLES]:" -ForegroundColor Cyan
& $psqlPath $stagingUrl -v ON_ERROR_STOP=1 -f $preservedFile
if ($LASTEXITCODE -ne 0) { Write-Error "Preserved check failed on Staging!"; exit 1 }

Write-Host "`n========================================================" -ForegroundColor Green
Write-Host "Selective Production -> Staging restore completed successfully!" -ForegroundColor Green
Write-Host "Backup dump files saved at: $dumpFolder" -ForegroundColor Gray
Write-Host "========================================================" -ForegroundColor Green
