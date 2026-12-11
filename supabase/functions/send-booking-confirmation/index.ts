import { createClient } from 'npm:@supabase/supabase-js@2'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

const DEFAULT_LOGO_URL = 'https://members.zenfamilyspa.id/pwa-512x512.png'
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/

type NotificationChannel = 'WHATSAPP' | 'EMAIL'

interface ChannelDispatchResult {
  status: 'SENT' | 'FAILED' | 'SKIPPED' | 'ALREADY_SENT'
  recipient: string | null
  error: string | null
}

interface GuestRow {
  guest_order: number
  guest_name: string
  guest_gender: string | null
  service_type: string
  guest_notes: string | null
}

const DAY_NAMES_ID = ['Minggu', 'Senin', 'Selasa', 'Rabu', 'Kamis', 'Jumat', 'Sabtu']
const MONTH_NAMES_ID = [
  'Januari',
  'Februari',
  'Maret',
  'April',
  'Mei',
  'Juni',
  'Juli',
  'Agustus',
  'September',
  'Oktober',
  'November',
  'Desember',
]

function jsonResponse(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
}

function escapeHtml(raw: unknown): string {
  const str = String(raw ?? '')
  return str
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function sanitizeOutletName(rawName: unknown, kodeOutlet: string): string {
  let clean = typeof rawName === 'string' ? rawName.trim() : ''
  if (!clean) return 'Zen Family Spa & Reflexology'
  if (kodeOutlet) {
    const escaped = kodeOutlet.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
    clean = clean
      .replace(new RegExp(`^\\[\\s*${escaped}\\s*\\]\\s*[-:.]?\\s*`, 'i'), '')
      .replace(new RegExp(`^${escaped}\\s*[-:.]?\\s*`, 'i'), '')
      .trim()
  }
  return clean || 'Zen Family Spa & Reflexology'
}

function normalizeValidPosWhatsapp(raw: unknown): string | null {
  if (typeof raw !== 'string') return null
  const trimmed = raw.trim()
  if (!trimmed || trimmed.toUpperCase() === '(NONE)') return null

  const hasIntlPrefix = trimmed.startsWith('+') || trimmed.startsWith('00')
  let digits = trimmed.replace(/\D/g, '')
  if (!digits) return null

  if (trimmed.startsWith('00') && digits.startsWith('00')) {
    digits = digits.slice(2)
  }

  let candidateId: string | null = null
  if (digits.startsWith('628')) {
    candidateId = '0' + digits.slice(2)
  } else if (!hasIntlPrefix && digits.startsWith('08')) {
    candidateId = digits
  } else if (!hasIntlPrefix && digits.startsWith('8')) {
    candidateId = '0' + digits
  }

  if (candidateId !== null) {
    if (/^08\d{8,12}$/.test(candidateId) && !/^080+$/.test(candidateId)) {
      return candidateId
    }
    return null
  }

  if (hasIntlPrefix && /^[1-9]\d{7,14}$/.test(digits) && !/^(\d)\1+$/.test(digits)) {
    return '+' + digits
  }

  return null
}

function toFonnteTarget(normalizedWa: string): { target: string; countryCode: string } {
  if (normalizedWa.startsWith('0')) {
    return { target: '62' + normalizedWa.slice(1), countryCode: '62' }
  }
  if (normalizedWa.startsWith('+')) {
    return { target: normalizedWa.slice(1), countryCode: '0' }
  }
  return { target: normalizedWa, countryCode: '62' }
}

function formatDateIndo(rawDate: unknown): string {
  const str = typeof rawDate === 'string' ? rawDate.trim() : ''
  const m = str.match(/^(\d{4})-(\d{2})-(\d{2})/)
  if (!m) return str || '-'

  const year = Number(m[1])
  const monthIdx = Number(m[2]) - 1
  const day = Number(m[3])
  const utcDate = new Date(Date.UTC(year, monthIdx, day))
  const dayName = DAY_NAMES_ID[utcDate.getUTCDay()] || ''
  const monthName = MONTH_NAMES_ID[monthIdx] || m[2]
  return `${dayName}, ${String(day).padStart(2, '0')} ${monthName} ${year}`
}

function formatTimeWib(rawTime: unknown): string {
  const str = typeof rawTime === 'string' ? rawTime.trim() : ''
  const m = str.match(/^(\d{2}):(\d{2})/)
  return m ? `${m[1]}:${m[2]}` : str || '-'
}

function formatServiceLabel(serviceType: unknown): string {
  const code = String(serviceType || '').trim().toUpperCase()
  if (code === 'RF') return 'Reflexology (RF)'
  if (code === 'BM') return 'Body Massage (BM)'
  return code || '-'
}

function formatGenderLabel(gender: unknown): string {
  const code = String(gender || '').trim().toUpperCase()
  if (code === 'L') return 'Laki-laki'
  if (code === 'P') return 'Perempuan'
  return ''
}

function buildBookingEmailHtml(params: {
  logoUrl: string
  bookingNumber: string
  requestNumber: string | null
  memberName: string
  memberCode: string | null
  outletName: string
  outletAddress: string
  outletContact: string
  dateLabel: string
  timeLabel: string
  guestCount: number
  guests: GuestRow[]
  bookingNotes: string | null
}): string {
  const guestRowsHtml = params.guests
    .map((g, idx) => {
      const genderLabel = formatGenderLabel(g.guest_gender)
      const serviceLabel = formatServiceLabel(g.service_type)
      const notesHtml = g.guest_notes
        ? `<div style="font-size:12px;color:#6E6D61;margin-top:3px;">Catatan: ${escapeHtml(g.guest_notes)}</div>`
        : ''
      return `
        <tr>
          <td style="padding:10px 12px;border-bottom:1px solid #EAE3D7;color:#6E6D61;font-size:13px;vertical-align:top;width:32px;">${idx + 1}</td>
          <td style="padding:10px 12px;border-bottom:1px solid #EAE3D7;color:#3C3C32;font-size:13px;vertical-align:top;">
            <strong style="color:#3C3C32;">${escapeHtml(g.guest_name)}</strong>
            ${genderLabel ? `<span style="color:#6E6D61;font-size:12px;"> (${escapeHtml(genderLabel)})</span>` : ''}
            ${notesHtml}
          </td>
          <td style="padding:10px 12px;border-bottom:1px solid #EAE3D7;color:#5E6D24;font-weight:600;font-size:13px;vertical-align:top;text-align:right;white-space:nowrap;">
            ${escapeHtml(serviceLabel)}
          </td>
        </tr>
      `
    })
    .join('')

  return `<!DOCTYPE html>
<html lang="id">
<head>
  <meta charset="UTF-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  <title>Konfirmasi Booking ${escapeHtml(params.bookingNumber)}</title>
</head>
<body style="margin:0;padding:0;background-color:#F8F5F1;font-family:-apple-system,BlinkMacSystemFont,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;color:#3C3C32;">
  <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="background-color:#F8F5F1;padding:28px 14px;">
    <tr>
      <td align="center">
        <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="max-width:600px;background-color:#FFFFFF;border:1px solid #D2C0A7;border-radius:16px;overflow:hidden;">
          <!-- Header -->
          <tr>
            <td style="background-color:#5E6D24;padding:24px 28px;text-align:center;">
              <img src="${escapeHtml(params.logoUrl)}" alt="Zen Family Spa" width="56" height="56" style="display:block;margin:0 auto 12px auto;border-radius:12px;background:#FFFFFF;padding:4px;" />
              <div style="font-size:11px;letter-spacing:2px;text-transform:uppercase;color:#EAE3D7;margin-bottom:4px;">
                Zen Family Spa &amp; Reflexology
              </div>
              <h1 style="margin:0;font-size:21px;font-weight:700;color:#FFFFFF;">
                Konfirmasi Reservasi Anda
              </h1>
            </td>
          </tr>

          <!-- Booking Pill -->
          <tr>
            <td style="padding:24px 28px 12px 28px;">
              <p style="margin:0 0 12px 0;font-size:14px;line-height:1.6;color:#3C3C32;">
                Halo <strong>${escapeHtml(params.memberName)}</strong>,
              </p>
              <p style="margin:0 0 18px 0;font-size:14px;line-height:1.6;color:#3C3C32;">
                Terima kasih telah melakukan reservasi melalui Zen Members App. Permintaan reservasi Anda telah disetujui dan resmi terdaftar oleh Resepsionis cabang kami dengan rincian berikut:
              </p>

              <div style="background-color:#F8F5F1;border:1px solid #D2C0A7;border-radius:12px;padding:16px 18px;text-align:center;margin-bottom:20px;">
                <div style="font-size:11px;letter-spacing:1.2px;text-transform:uppercase;color:#6E6D61;margin-bottom:4px;">
                  Nomor Booking Resmi
                </div>
                <div style="font-family:ui-monospace,SFMono-Regular,Menlo,Monaco,Consolas,monospace;font-size:20px;font-weight:700;color:#5E6D24;">
                  ${escapeHtml(params.bookingNumber)}
                </div>
                ${
                  params.memberCode
                    ? `<div style="margin-top:6px;font-size:12px;color:#6E6D61;">Kode Member: <strong style="color:#3C3C32;">${escapeHtml(params.memberCode)}</strong></div>`
                    : ''
                }
              </div>

              <!-- Summary Details -->
              <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="border:1px solid #EAE3D7;border-radius:12px;overflow:hidden;margin-bottom:20px;">
                <tr>
                  <td style="padding:10px 14px;background-color:#FAF8F5;border-bottom:1px solid #EAE3D7;font-size:12px;color:#6E6D61;width:36%;">Cabang</td>
                  <td style="padding:10px 14px;background-color:#FAF8F5;border-bottom:1px solid #EAE3D7;font-size:13px;font-weight:600;color:#3C3C32;">${escapeHtml(params.outletName)}</td>
                </tr>
                ${
                  params.outletAddress
                    ? `<tr>
                  <td style="padding:10px 14px;border-bottom:1px solid #EAE3D7;font-size:12px;color:#6E6D61;vertical-align:top;">Alamat Cabang</td>
                  <td style="padding:10px 14px;border-bottom:1px solid #EAE3D7;font-size:13px;color:#3C3C32;line-height:1.5;">${escapeHtml(params.outletAddress)}</td>
                </tr>`
                    : ''
                }
                <tr>
                  <td style="padding:10px 14px;border-bottom:1px solid #EAE3D7;font-size:12px;color:#6E6D61;">Tanggal</td>
                  <td style="padding:10px 14px;border-bottom:1px solid #EAE3D7;font-size:13px;font-weight:600;color:#3C3C32;">${escapeHtml(params.dateLabel)}</td>
                </tr>
                <tr>
                  <td style="padding:10px 14px;border-bottom:1px solid #EAE3D7;font-size:12px;color:#6E6D61;">Jam Kedatangan</td>
                  <td style="padding:10px 14px;border-bottom:1px solid #EAE3D7;font-size:13px;font-weight:600;color:#5E6D24;">${escapeHtml(params.timeLabel)} WIB</td>
                </tr>
                <tr>
                  <td style="padding:10px 14px;${params.bookingNotes || params.outletContact ? 'border-bottom:1px solid #EAE3D7;' : ''}font-size:12px;color:#6E6D61;">Jumlah Tamu</td>
                  <td style="padding:10px 14px;${params.bookingNotes || params.outletContact ? 'border-bottom:1px solid #EAE3D7;' : ''}font-size:13px;font-weight:600;color:#3C3C32;">${params.guestCount} Orang</td>
                </tr>
                ${
                  params.bookingNotes
                    ? `<tr>
                  <td style="padding:10px 14px;${params.outletContact ? 'border-bottom:1px solid #EAE3D7;' : ''}font-size:12px;color:#6E6D61;vertical-align:top;">Catatan Reservasi</td>
                  <td style="padding:10px 14px;${params.outletContact ? 'border-bottom:1px solid #EAE3D7;' : ''}font-size:13px;color:#3C3C32;">${escapeHtml(params.bookingNotes)}</td>
                </tr>`
                    : ''
                }
                ${
                  params.outletContact
                    ? `<tr>
                  <td style="padding:10px 14px;font-size:12px;color:#6E6D61;">Kontak Cabang</td>
                  <td style="padding:10px 14px;font-size:13px;color:#3C3C32;">${escapeHtml(params.outletContact)}</td>
                </tr>`
                    : ''
                }
              </table>

              <!-- Guests Table -->
              <div style="font-size:13px;font-weight:700;color:#5E6D24;margin-bottom:8px;">
                Rincian Tamu &amp; Layanan
              </div>
              <table role="presentation" width="100%" cellspacing="0" cellpadding="0" style="border:1px solid #EAE3D7;border-radius:12px;overflow:hidden;margin-bottom:20px;">
                <thead>
                  <tr style="background-color:#F8F5F1;">
                    <th align="left" style="padding:9px 12px;font-size:11px;text-transform:uppercase;color:#6E6D61;border-bottom:1px solid #EAE3D7;">#</th>
                    <th align="left" style="padding:9px 12px;font-size:11px;text-transform:uppercase;color:#6E6D61;border-bottom:1px solid #EAE3D7;">Nama Tamu</th>
                    <th align="right" style="padding:9px 12px;font-size:11px;text-transform:uppercase;color:#6E6D61;border-bottom:1px solid #EAE3D7;">Layanan</th>
                  </tr>
                </thead>
                <tbody>
                  ${guestRowsHtml}
                </tbody>
              </table>

              <!-- Check-in Info -->
              <div style="background-color:#F3F6EA;border-left:4px solid #889D35;border-radius:8px;padding:12px 14px;font-size:13px;line-height:1.6;color:#3C3C32;">
                <strong>Informasi Check-In:</strong><br />
                Mohon hadir <strong>10–15 menit</strong> sebelum jadwal reservasi dan tunjukkan <strong>Nomor Booking</strong> atau <strong>Kartu Member QR</strong> di aplikasi Zen Members kepada Resepsionis saat kedatangan. Apabila terdapat perubahan jadwal, silakan hubungi cabang atau gunakan fitur Chat di aplikasi Zen Members.
              </div>
            </td>
          </tr>

          <!-- Footer -->
          <tr>
            <td style="padding:18px 28px;background-color:#FAF8F5;border-top:1px solid #EAE3D7;text-align:center;font-size:12px;color:#6E6D61;line-height:1.5;">
              Email ini dikirim secara otomatis oleh sistem reservasi Zen Family Spa &amp; Reflexology.<br />
              Kami menantikan kehadiran Anda untuk pengalaman relaksasi yang nyaman.
            </td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>`
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }

  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Metode tidak diizinkan. Gunakan POST.' }, 405)
  }

  try {
    const supabaseUrl = (Deno.env.get('SUPABASE_URL') || '').trim()
    const serviceRoleKey = (Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '').trim()

    if (!supabaseUrl || !serviceRoleKey) {
      return jsonResponse({ error: 'Konfigurasi server Supabase belum lengkap.' }, 500)
    }

    const authHeader = req.headers.get('Authorization') || ''
    const token = authHeader.replace(/^Bearer\s+/i, '').trim()
    if (!token) {
      return jsonResponse({ error: 'Token otorisasi tidak ditemukan.' }, 401)
    }

    const supabaseAdmin = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    })

    // 1. Verify caller JWT
    const { data: userData, error: userErr } = await supabaseAdmin.auth.getUser(token)
    if (userErr || !userData?.user) {
      return jsonResponse({ error: 'Sesi login tidak valid atau telah berakhir.' }, 401)
    }
    const callerUid = userData.user.id

    // 2. Strict Role 19 (Reception) check
    const { data: userProfile, error: profileErr } = await supabaseAdmin
      .from('users_profile')
      .select('uid, user_role, kode_outlet')
      .eq('uid', callerUid)
      .maybeSingle()

    if (profileErr || !userProfile || Number(userProfile.user_role) !== 19) {
      return jsonResponse(
        {
          error:
            'Akses ditolak. Hanya Resepsionis Cabang (Role 19) yang dapat mengirim notifikasi konfirmasi booking.',
        },
        403
      )
    }

    const userOutlet = (userProfile.kode_outlet || '').trim()
    if (!userOutlet) {
      return jsonResponse(
        { error: 'Kode outlet belum terdaftar pada profil resepsionis Anda.' },
        403
      )
    }

    // 3. Parse & validate request payload
    const body = await req.json().catch(() => null)
    if (!body || typeof body !== 'object') {
      return jsonResponse({ error: 'Payload JSON tidak valid.' }, 400)
    }

    const bookingId = typeof body.booking_id === 'string' ? body.booking_id.trim() : ''
    if (!UUID_RE.test(bookingId)) {
      return jsonResponse({ error: 'booking_id wajib berupa UUID yang valid.' }, 400)
    }

    const forceResend = Boolean(body.force_resend)
    const rawChannels = Array.isArray(body.channels) ? body.channels : ['WHATSAPP', 'EMAIL']
    const channels: NotificationChannel[] = []
    for (const ch of rawChannels) {
      const normalized = String(ch || '').trim().toUpperCase()
      if ((normalized === 'WHATSAPP' || normalized === 'EMAIL') && !channels.includes(normalized)) {
        channels.push(normalized)
      }
    }
    if (channels.length === 0) {
      return jsonResponse({ error: 'Pilih minimal satu kanal notifikasi (WHATSAPP atau EMAIL).' }, 400)
    }

    // 4. Load booking & validate outlet ownership
    const { data: booking, error: bookingErr } = await supabaseAdmin
      .from('web_bookings')
      .select(
        'id, booking_number, kode_outlet, booking_date, booking_time, contact_name, contact_phone_wa, contact_member_id, guest_count, status, notes'
      )
      .eq('id', bookingId)
      .maybeSingle()

    if (bookingErr) {
      return jsonResponse({ error: `Gagal memuat data booking: ${bookingErr.message}` }, 500)
    }
    if (!booking) {
      return jsonResponse({ error: 'Data booking tidak ditemukan.' }, 404)
    }
    if (String(booking.kode_outlet).trim() !== userOutlet) {
      return jsonResponse(
        { error: `Akses ditolak. Booking ini milik cabang lain (${booking.kode_outlet}).` },
        403
      )
    }

    // 5. Load guests (NO therapist fields), outlet, member, and originating request
    const [guestsRes, outletRes, reqRes, memberRes] = await Promise.all([
      supabaseAdmin
        .from('web_booking_guests')
        .select('guest_order, guest_name, guest_gender, service_type, guest_notes')
        .eq('booking_id', booking.id)
        .order('guest_order', { ascending: true }),
      supabaseAdmin
        .from('master_outlet')
        .select('kode_outlet, name_outlet, alamat, city, no_telp, no_wa, email')
        .eq('kode_outlet', booking.kode_outlet)
        .maybeSingle(),
      supabaseAdmin
        .from('web_booking_requests')
        .select('id, request_number')
        .eq('posted_booking_id', booking.id)
        .maybeSingle(),
      booking.contact_member_id
        ? supabaseAdmin
            .from('web_members')
            .select('id, full_name, email, phone_wa, phone_otentication, member_code')
            .eq('id', booking.contact_member_id)
            .maybeSingle()
        : Promise.resolve({ data: null, error: null }),
    ])

    const guests = ((guestsRes.data || []) as GuestRow[]).map((g) => ({
      guest_order: g.guest_order,
      guest_name: g.guest_name,
      guest_gender: g.guest_gender,
      service_type: g.service_type,
      guest_notes: g.guest_notes,
    }))
    const outlet = outletRes.data
    const linkedRequest = reqRes.data
    const member = memberRes.data

    const kodeOutlet = String(booking.kode_outlet).trim()
    const cleanOutletName = sanitizeOutletName(outlet?.name_outlet, kodeOutlet)
    const outletAddress = [outlet?.alamat, outlet?.city]
      .map((v) => (typeof v === 'string' ? v.trim() : ''))
      .filter(Boolean)
      .join(', ')
    const outletContactParts: string[] = []
    if (outlet?.no_wa && String(outlet.no_wa).trim()) {
      outletContactParts.push(`WA ${String(outlet.no_wa).trim()}`)
    }
    if (outlet?.no_telp && String(outlet.no_telp).trim()) {
      outletContactParts.push(`Telp ${String(outlet.no_telp).trim()}`)
    }
    const outletContact = outletContactParts.join(' / ')

    const memberName =
      (member?.full_name && String(member.full_name).trim()) ||
      String(booking.contact_name || 'Tamu Zen').trim()
    const memberCode =
      member?.member_code && String(member.member_code).trim()
        ? String(member.member_code).trim()
        : null
    const dateLabel = formatDateIndo(booking.booking_date)
    const timeLabel = formatTimeWib(booking.booking_time)
    const guestCount = guests.length > 0 ? guests.length : Number(booking.guest_count) || 1
    const bookingNotes =
      booking.notes && String(booking.notes).trim() ? String(booking.notes).trim() : null
    const logoUrl = (Deno.env.get('DIGITAL_BILL_IMAGE_URL') || DEFAULT_LOGO_URL).trim()

    const results: Partial<Record<NotificationChannel, ChannelDispatchResult>> = {}

    const logDispatch = async (params: {
      channel: NotificationChannel
      recipient: string | null
      status: 'SENT' | 'FAILED' | 'SKIPPED'
      provider: 'FONNTE' | 'N8N_WEBHOOK'
      errorMessage?: string | null
      providerResponse?: unknown
      sentAt?: string | null
    }) => {
      await supabaseAdmin.from('web_booking_notification_logs').insert({
        booking_id: booking.id,
        request_id: linkedRequest?.id ?? null,
        kode_outlet: kodeOutlet,
        channel: params.channel,
        recipient: params.recipient,
        status: params.status,
        provider: params.provider,
        error_message: params.errorMessage ?? null,
        provider_response: params.providerResponse ?? null,
        triggered_by: callerUid,
        is_resend: forceResend,
        sent_at: params.sentAt ?? null,
      })
    }

    // 6. Dispatch each requested channel independently
    for (const channel of channels) {
      if (!forceResend) {
        const { data: existingSent } = await supabaseAdmin
          .from('web_booking_notification_logs')
          .select('id, recipient')
          .eq('booking_id', booking.id)
          .eq('channel', channel)
          .eq('status', 'SENT')
          .order('created_at', { ascending: false })
          .limit(1)
          .maybeSingle()

        if (existingSent) {
          results[channel] = {
            status: 'ALREADY_SENT',
            recipient: existingSent.recipient ?? null,
            error: null,
          }
          continue
        }
      }

      if (channel === 'WHATSAPP') {
        const normalizedWa = normalizeValidPosWhatsapp(
          member?.phone_wa || booking.contact_phone_wa
        )

        if (!normalizedWa) {
          const msg = 'Nomor WhatsApp penerima tidak tersedia atau tidak valid.'
          await logDispatch({
            channel: 'WHATSAPP',
            recipient: null,
            status: 'SKIPPED',
            provider: 'FONNTE',
            errorMessage: msg,
          })
          results.WHATSAPP = { status: 'SKIPPED', recipient: null, error: msg }
          continue
        }

        const fonnteToken = (Deno.env.get('FONNTE_TOKEN') || '').trim()
        if (!fonnteToken) {
          const msg = 'FONNTE_TOKEN belum dikonfigurasi pada server.'
          await logDispatch({
            channel: 'WHATSAPP',
            recipient: normalizedWa,
            status: 'FAILED',
            provider: 'FONNTE',
            errorMessage: msg,
          })
          results.WHATSAPP = { status: 'FAILED', recipient: normalizedWa, error: msg }
          continue
        }

        const guestLines =
          guests.length > 0
            ? guests.map((g, idx) => {
                const gGender = formatGenderLabel(g.guest_gender)
                const gService = formatServiceLabel(g.service_type)
                return `${idx + 1}. ${g.guest_name}${gGender ? ` (${gGender})` : ''} — ${gService}`
              })
            : [`1. ${memberName} — ${guestCount} Tamu`]

        const waMessageParts: string[] = [
          '*ZEN FAMILY SPA & REFLEXOLOGY*',
          '*Konfirmasi Reservasi Resmi*',
          '',
          `Halo *${memberName}*, reservasi Anda telah disetujui oleh Resepsionis cabang kami.`,
          '',
          `*No. Booking :* ${booking.booking_number}`,
          `*Cabang :* ${cleanOutletName}`,
        ]
        if (outletAddress) {
          waMessageParts.push(`*Alamat :* ${outletAddress}`)
        }
        waMessageParts.push(
          `*Tanggal :* ${dateLabel}`,
          `*Jam Kedatangan :* ${timeLabel} WIB`,
          `*Jumlah Tamu :* ${guestCount} Orang`,
          '',
          '*Rincian Tamu & Layanan:*',
          ...guestLines
        )
        if (bookingNotes) {
          waMessageParts.push('', `*Catatan :* ${bookingNotes}`)
        }
        waMessageParts.push(
          '',
          `*Info Check-In :* Mohon hadir 10–15 menit sebelum jadwal dan tunjukkan Nomor Booking *${booking.booking_number}*${
            memberCode ? ` atau Kartu Member QR (*${memberCode}*)` : ''
          } kepada Resepsionis.`
        )
        if (outletContact) {
          waMessageParts.push(
            '',
            '_Catatan: Pesan ini dikirim secara otomatis dari sistem Pusat. Mohon *tidak membalas* ke nomor WhatsApp ini. Untuk konfirmasi atau perubahan jadwal, silakan hubungi langsung nomor cabang di bawah ini atau melalui Chat di Zen Members App:_',
            `*Kontak Cabang :* ${outletContact}`
          )
        } else {
          waMessageParts.push(
            '',
            '_Catatan: Pesan ini dikirim secara otomatis dari sistem Pusat. Mohon *tidak membalas* ke nomor WhatsApp ini. Untuk konfirmasi atau perubahan jadwal, silakan gunakan fitur Chat di Zen Members App._'
          )
        }
        waMessageParts.push(
          '',
          'Terima kasih telah memilih Zen Family Spa & Reflexology. Kami menantikan kedatangan Anda.'
        )

        const waMessage = waMessageParts.join('\n')
        const { target, countryCode } = toFonnteTarget(normalizedWa)
        const formParams: Record<string, string> = {
          target,
          message: waMessage,
          countryCode,
        }
        if (logoUrl) {
          formParams.url = logoUrl
        }
        const formBody = new URLSearchParams(formParams)

        try {
          const fonnteRes = await fetch('https://api.fonnte.com/send', {
            method: 'POST',
            headers: {
              Authorization: fonnteToken,
              'Content-Type': 'application/x-www-form-urlencoded',
            },
            body: formBody.toString(),
            signal: AbortSignal.timeout(15000),
          })

          const fonnteData = await fonnteRes.json().catch(() => ({}))
          if (!fonnteRes.ok || fonnteData?.status === false) {
            const reason =
              typeof fonnteData?.reason === 'string' && fonnteData.reason.trim()
                ? fonnteData.reason.trim()
                : `Fonnte mengembalikan status HTTP ${fonnteRes.status}.`
            await logDispatch({
              channel: 'WHATSAPP',
              recipient: normalizedWa,
              status: 'FAILED',
              provider: 'FONNTE',
              errorMessage: reason,
              providerResponse: fonnteData,
            })
            results.WHATSAPP = { status: 'FAILED', recipient: normalizedWa, error: reason }
          } else {
            await logDispatch({
              channel: 'WHATSAPP',
              recipient: normalizedWa,
              status: 'SENT',
              provider: 'FONNTE',
              providerResponse: fonnteData,
              sentAt: new Date().toISOString(),
            })
            results.WHATSAPP = { status: 'SENT', recipient: normalizedWa, error: null }
          }
        } catch (waErr) {
          const reason =
            waErr instanceof Error ? waErr.message : 'Gagal menghubungi layanan WhatsApp Fonnte.'
          await logDispatch({
            channel: 'WHATSAPP',
            recipient: normalizedWa,
            status: 'FAILED',
            provider: 'FONNTE',
            errorMessage: reason,
          })
          results.WHATSAPP = { status: 'FAILED', recipient: normalizedWa, error: reason }
        }
      }

      if (channel === 'EMAIL') {
        const rawEmail =
          member?.email && typeof member.email === 'string' ? member.email.trim() : ''

        if (!rawEmail || !EMAIL_RE.test(rawEmail)) {
          const msg = 'Alamat email member tidak tersedia atau tidak valid.'
          await logDispatch({
            channel: 'EMAIL',
            recipient: rawEmail || null,
            status: 'SKIPPED',
            provider: 'N8N_WEBHOOK',
            errorMessage: msg,
          })
          results.EMAIL = { status: 'SKIPPED', recipient: rawEmail || null, error: msg }
          continue
        }

        const n8nWebhookUrl = (Deno.env.get('N8N_BOOKING_EMAIL_WEBHOOK_URL') || '').trim()
        const n8nWebhookSecret = (Deno.env.get('N8N_BOOKING_EMAIL_WEBHOOK_SECRET') || '').trim()

        if (!n8nWebhookUrl) {
          const msg = 'Secret N8N_BOOKING_EMAIL_WEBHOOK_URL belum dikonfigurasi di Supabase.'
          await logDispatch({
            channel: 'EMAIL',
            recipient: rawEmail,
            status: 'FAILED',
            provider: 'N8N_WEBHOOK',
            errorMessage: msg,
          })
          results.EMAIL = { status: 'FAILED', recipient: rawEmail, error: msg }
          continue
        }

        const subject = `Konfirmasi Reservasi Zen Family Spa — ${booking.booking_number} (${cleanOutletName})`
        const htmlBody = buildBookingEmailHtml({
          logoUrl,
          bookingNumber: booking.booking_number,
          requestNumber: linkedRequest?.request_number ?? null,
          memberName,
          memberCode,
          outletName: cleanOutletName,
          outletAddress,
          outletContact,
          dateLabel,
          timeLabel,
          guestCount,
          guests,
          bookingNotes,
        })

        const guestTextLines = guests.map(
          (g, idx) =>
            `${idx + 1}. ${g.guest_name}${
              g.guest_gender ? ` (${formatGenderLabel(g.guest_gender)})` : ''
            } - ${formatServiceLabel(g.service_type)}`
        )
        const textBody = [
          'ZEN FAMILY SPA & REFLEXOLOGY - Konfirmasi Reservasi',
          `Halo ${memberName},`,
          `Nomor Booking: ${booking.booking_number}`,
          `Cabang: ${cleanOutletName}`,
          outletAddress ? `Alamat: ${outletAddress}` : '',
          `Tanggal: ${dateLabel}`,
          `Jam Kedatangan: ${timeLabel} WIB`,
          `Jumlah Tamu: ${guestCount} Orang`,
          'Rincian Tamu & Layanan:',
          ...guestTextLines,
          bookingNotes ? `Catatan: ${bookingNotes}` : '',
          outletContact ? `Kontak Cabang: ${outletContact}` : '',
          'Mohon hadir 10-15 menit sebelum jadwal dan tunjukkan Nomor Booking atau Kartu Member QR saat check-in.',
        ]
          .filter(Boolean)
          .join('\n')

        const n8nPayload = {
          event: 'booking_confirmed',
          booking_id: booking.id,
          booking_number: booking.booking_number,
          request_number: linkedRequest?.request_number ?? null,
          kode_outlet: kodeOutlet,
          to_email: rawEmail,
          to_name: memberName,
          subject,
          html_body: htmlBody,
          text_body: textBody,
          booking_summary: {
            outlet_name: cleanOutletName,
            outlet_address: outletAddress || null,
            outlet_contact: outletContact || null,
            booking_date: booking.booking_date,
            booking_date_label: dateLabel,
            booking_time: timeLabel,
            guest_count: guestCount,
            member_code: memberCode,
            guests,
            notes: bookingNotes,
          },
        }

        const headers: Record<string, string> = {
          'Content-Type': 'application/json',
        }
        if (n8nWebhookSecret) {
          headers['x-zen-webhook-secret'] = n8nWebhookSecret
        }

        try {
          const n8nRes = await fetch(n8nWebhookUrl, {
            method: 'POST',
            headers,
            body: JSON.stringify(n8nPayload),
            signal: AbortSignal.timeout(15000),
          })

          const rawText = await n8nRes.text().catch(() => '')
          let parsed: Record<string, unknown> | null = null
          if (rawText) {
            try {
              parsed = JSON.parse(rawText) as Record<string, unknown>
            } catch {
              parsed = { raw: rawText.slice(0, 500) }
            }
          }

          if (!n8nRes.ok || parsed?.success === false) {
            const reason =
              typeof parsed?.error === 'string' && parsed.error.trim()
                ? parsed.error.trim()
                : typeof parsed?.message === 'string' && parsed.message.trim()
                ? parsed.message.trim()
                : `Webhook n8n mengembalikan status HTTP ${n8nRes.status}.`

            await logDispatch({
              channel: 'EMAIL',
              recipient: rawEmail,
              status: 'FAILED',
              provider: 'N8N_WEBHOOK',
              errorMessage: reason,
              providerResponse: parsed,
            })
            results.EMAIL = { status: 'FAILED', recipient: rawEmail, error: reason }
          } else {
            await logDispatch({
              channel: 'EMAIL',
              recipient: rawEmail,
              status: 'SENT',
              provider: 'N8N_WEBHOOK',
              providerResponse: parsed,
              sentAt: new Date().toISOString(),
            })
            results.EMAIL = { status: 'SENT', recipient: rawEmail, error: null }
          }
        } catch (emailErr) {
          const reason =
            emailErr instanceof Error
              ? emailErr.message
              : 'Gagal menghubungi webhook email n8n.'
          await logDispatch({
            channel: 'EMAIL',
            recipient: rawEmail,
            status: 'FAILED',
            provider: 'N8N_WEBHOOK',
            errorMessage: reason,
          })
          results.EMAIL = { status: 'FAILED', recipient: rawEmail, error: reason }
        }
      }
    }

    return jsonResponse({
      success: true,
      booking_id: booking.id,
      booking_number: booking.booking_number,
      whatsapp: results.WHATSAPP ?? null,
      email: results.EMAIL ?? null,
    })
  } catch (err) {
    return jsonResponse(
      {
        error:
          err instanceof Error
            ? err.message
            : 'Terjadi kesalahan server saat mengirim notifikasi booking.',
      },
      500
    )
  }
})
