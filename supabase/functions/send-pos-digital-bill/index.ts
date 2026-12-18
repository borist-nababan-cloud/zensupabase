import { createClient } from 'npm:@supabase/supabase-js@2'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const FALLBACK_SYSTEM_UUID = '00000000-0000-0000-0000-000000000000'

const MONTH_NAMES_ID = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'Mei',
  'Jun',
  'Jul',
  'Agu',
  'Sep',
  'Okt',
  'Nov',
  'Des',
]

interface BillItemInput {
  produk_jasa_nama?: string
  qty?: number
  disc_percent?: number
  subtotal?: number
  trans_type_id?: string
}

function jsonResponse(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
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

function getOutletTzLabel(city?: string | null, province?: string | null): 'WITA' | 'WIB' {
  const combined = `${city || ''} ${province || ''}`.toLowerCase()
  if (
    /bali|denpasar|badung|gianyar|tabanan|buleleng|klungkung|karangasem|bangli|jembrana|makassar|sulawesi|manado|balikpapan|samarinda|kalimantan timur|kalimantan selatan|banjarmasin|lombok|mataram|nusa tenggara|kupang/.test(
      combined
    )
  ) {
    return 'WITA'
  }
  return 'WIB'
}

function formatRupiah(value: unknown): string {
  const num = Number(value)
  const rounded = Number.isFinite(num) ? Math.round(num) : 0
  const sign = rounded < 0 ? '-' : ''
  const absStr = String(Math.abs(rounded)).replace(/\B(?=(\d{3})+(?!\d))/g, '.')
  return `${sign}Rp ${absStr}`
}

function formatBillDate(rawDate: unknown): string {
  const str = typeof rawDate === 'string' ? rawDate.trim() : ''
  const m = str.match(/^(\d{4})-(\d{2})-(\d{2})$/)
  if (m) {
    const year = m[1]
    const monthIdx = Number(m[2]) - 1
    const day = m[3]
    const monthLabel = MONTH_NAMES_ID[monthIdx] || m[2]
    return `${day} ${monthLabel} ${year}`
  }
  if (str) return str

  const nowWib = new Date(Date.now() + 7 * 60 * 60 * 1000)
  const dd = String(nowWib.getUTCDate()).padStart(2, '0')
  const mm = MONTH_NAMES_ID[nowWib.getUTCMonth()] || '01'
  const yyyy = nowWib.getUTCFullYear()
  return `${dd} ${mm} ${yyyy}`
}

function formatBillTime(rawTime: unknown): string {
  const str = typeof rawTime === 'string' ? rawTime.trim() : ''
  const m = str.match(/^(\d{2}):(\d{2})/)
  if (m) return `${m[1]}:${m[2]}`

  const nowWib = new Date(Date.now() + 7 * 60 * 60 * 1000)
  const hh = String(nowWib.getUTCHours()).padStart(2, '0')
  const mi = String(nowWib.getUTCMinutes()).padStart(2, '0')
  return `${hh}:${mi}`
}

function sanitizeOutletName(rawName: string, kodeOutlet: string): string {
  let clean = rawName.trim()
  if (!clean) return 'Zen Family Spa & Reflexology'
  if (kodeOutlet) {
    const escaped = kodeOutlet.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
    clean = clean.replace(new RegExp(`^${escaped}\\s*[-:.]?\\s*`, 'i'), '').trim()
  }
  return clean || rawName.trim()
}

function formatQty(rawQty: unknown): string {
  const n = Number(rawQty)
  if (!Number.isFinite(n) || n <= 0) return '1'
  if (Number.isInteger(n)) return String(n)
  return n.toFixed(1).replace(/\.0$/, '')
}

async function verifyCallerApiKey(
  req: Request,
  supabaseUrl: string,
  anonKey: string,
  serviceRoleKey: string
): Promise<boolean> {
  const apiKeyHeader = (req.headers.get('apikey') || '').trim()
  const authHeader = (req.headers.get('Authorization') || '').trim()
  const bearerToken = authHeader.replace(/^Bearer\s+/i, '').trim()

  const candidate = apiKeyHeader || bearerToken
  if (!candidate) return false

  if ((anonKey && candidate === anonKey) || (serviceRoleKey && candidate === serviceRoleKey)) {
    return true
  }

  // Validate sb_publishable_... or JWT key directly against this Supabase project's Auth Gateway
  try {
    const checkRes = await fetch(`${supabaseUrl}/auth/v1/settings`, {
      method: 'GET',
      headers: { apikey: candidate },
    })
    return checkRes.ok
  } catch {
    return false
  }
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }
  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Method not allowed' }, 405)
  }

  try {
    const supabaseUrl = (Deno.env.get('SUPABASE_URL') || '').trim()
    const anonKey = (Deno.env.get('SUPABASE_ANON_KEY') || '').trim()
    const serviceRoleKey = (Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '').trim()
    const bridgeUrl = (Deno.env.get('WA_BRIDGE_URL') || '').trim().replace(/\/+$/, '')
    const bridgeSecret = (Deno.env.get('WA_BRIDGE_SECRET') || '').trim()

    if (!supabaseUrl || !serviceRoleKey) {
      return jsonResponse({ error: 'Server Supabase configuration is incomplete.' }, 500)
    }

    const authorized = await verifyCallerApiKey(req, supabaseUrl, anonKey, serviceRoleKey)
    if (!authorized) {
      return jsonResponse({ error: 'Unauthorized' }, 401)
    }

    const body = await req.json().catch(() => null)
    if (!body || typeof body !== 'object') {
      return jsonResponse({ error: 'Invalid JSON payload.' }, 400)
    }

    const idPayment = typeof body.id_payment === 'string' ? body.id_payment.trim() : ''
    const kodeOutlet = typeof body.kode_outlet === 'string' ? body.kode_outlet.trim() : ''
    if (!idPayment || !kodeOutlet) {
      return jsonResponse({ error: 'id_payment and kode_outlet are required.' }, 400)
    }

    const supabaseAdmin = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    })

    // 1. Validate outlet against master_outlet
    const { data: outletRow, error: outletErr } = await supabaseAdmin
      .from('master_outlet')
      .select('kode_outlet, name_outlet, city, province')
      .eq('kode_outlet', kodeOutlet)
      .maybeSingle()

    if (outletErr || !outletRow) {
      return jsonResponse({ error: 'Invalid kode_outlet.' }, 400)
    }

    const rawOutletName =
      typeof body.outlet_name === 'string' && body.outlet_name.trim()
        ? body.outlet_name.trim()
        : outletRow.name_outlet || ''
    const outletName = sanitizeOutletName(rawOutletName, kodeOutlet)
    const tzLabel = getOutletTzLabel(outletRow.city, outletRow.province)

    // 2. Complete related web_bookings unconditionally when booking_ids are passed
    const bookingIdSet = new Set<string>()
    if (Array.isArray(body.booking_ids)) {
      for (const rawId of body.booking_ids) {
        if (typeof rawId === 'string' && UUID_RE.test(rawId.trim())) {
          bookingIdSet.add(rawId.trim())
        }
      }
    }
    if (typeof body.booking_id === 'string' && UUID_RE.test(body.booking_id.trim())) {
      bookingIdSet.add(body.booking_id.trim())
    }

    const bookingResults: Array<Record<string, unknown>> = []
    for (const bookingId of bookingIdSet) {
      const { data: rpcData, error: rpcErr } = await supabaseAdmin.rpc(
        'mark_desktop_booking_completed',
        {
          p_booking_id: bookingId,
          p_kode_outlet: kodeOutlet,
        }
      )
      bookingResults.push({
        booking_id: bookingId,
        result: rpcErr ? { success: false, error: rpcErr.message } : rpcData,
      })
    }
    const primaryBookingId = bookingIdSet.size > 0 ? Array.from(bookingIdSet)[0] : null

    // 3. Determine whether WhatsApp bill should be dispatched
    if (body.send_wa === false) {
      return jsonResponse({
        success: true,
        wa_sent: false,
        reason: 'disabled_by_caller',
        bookings_completed: bookingResults,
      })
    }

    let normalizedWa = normalizeValidPosWhatsapp(body.phone_wa)
    const inputMemberId =
      typeof body.member_id === 'string' && UUID_RE.test(body.member_id.trim())
        ? body.member_id.trim()
        : null

    let resolvedMember: {
      id: string
      full_name: string | null
      phone_wa: string | null
      send_bill_wa: boolean | null
      phone_otentication: boolean | null
    } | null = null

    if (inputMemberId) {
      const { data: memberById } = await supabaseAdmin
        .from('web_members')
        .select('id, full_name, phone_wa, send_bill_wa, phone_otentication')
        .eq('id', inputMemberId)
        .eq('active', true)
        .maybeSingle()
      if (memberById) {
        resolvedMember = memberById
      }
    }

    if (!resolvedMember && normalizedWa) {
      const { data: rpcLookup } = await supabaseAdmin.rpc('lookup_desktop_member_by_scan', {
        p_query: normalizedWa,
        p_booking_id: primaryBookingId,
      })
      if (rpcLookup && rpcLookup.found === true && typeof rpcLookup.member_id === 'string') {
        resolvedMember = {
          id: rpcLookup.member_id,
          full_name: rpcLookup.full_name || null,
          phone_wa: rpcLookup.phone_wa || null,
          send_bill_wa: rpcLookup.send_bill_wa ?? true,
          phone_otentication: rpcLookup.phone_otentication ?? false,
        }
      }
    }

    if (resolvedMember) {
      if (!normalizedWa && resolvedMember.phone_wa) {
        normalizedWa = normalizeValidPosWhatsapp(resolvedMember.phone_wa)
      }

      if (resolvedMember.send_bill_wa === false) {
        await supabaseAdmin.from('web_digital_bill_logs').insert({
          id_payment: idPayment,
          kode_outlet: kodeOutlet,
          channel: 'WHATSAPP',
          recipient: normalizedWa || resolvedMember.phone_wa || '-',
          member_id: resolvedMember.id,
          booking_id: primaryBookingId,
          status: 'SKIPPED',
          provider: 'OUTLET_WA_BRIDGE',
          error_message: 'Member disabled send_bill_wa preference.',
        })

        return jsonResponse({
          success: true,
          wa_sent: false,
          reason: 'member_opted_out_wa',
          bookings_completed: bookingResults,
        })
      }
    }

    if (!normalizedWa) {
      return jsonResponse({
        success: true,
        wa_sent: false,
        reason: 'no_valid_whatsapp',
        bookings_completed: bookingResults,
      })
    }

    // 4. Idempotency check: prevent duplicate SENT bill for the same id_payment
    const { data: existingSent } = await supabaseAdmin
      .from('web_digital_bill_logs')
      .select('id')
      .eq('id_payment', idPayment)
      .eq('channel', 'WHATSAPP')
      .eq('status', 'SENT')
      .maybeSingle()

    if (existingSent) {
      return jsonResponse({
        success: true,
        wa_sent: false,
        reason: 'already_sent',
        bookings_completed: bookingResults,
      })
    }

    if (!bridgeUrl || !bridgeSecret) {
      await supabaseAdmin.from('web_digital_bill_logs').insert({
        id_payment: idPayment,
        kode_outlet: kodeOutlet,
        channel: 'WHATSAPP',
        recipient: normalizedWa,
        member_id: resolvedMember?.id ?? null,
        booking_id: primaryBookingId,
        status: 'FAILED',
        provider: 'OUTLET_WA_BRIDGE',
        error_message: 'Server WA_BRIDGE_URL / WA_BRIDGE_SECRET secret is not configured.',
      })
      return jsonResponse(
        {
          success: false,
          wa_sent: false,
          provider: 'OUTLET_WA_BRIDGE',
          error: 'Server WA Bridge configuration is incomplete.',
          bookings_completed: bookingResults,
        },
        500
      )
    }

    // 4b. Verify Outlet WhatsApp Bridge session is CONNECTED
    const { data: sessionRow, error: sessionErr } = await supabaseAdmin
      .from('crm_wa_sessions')
      .select('status, wa_phone, connected_by')
      .eq('kode_outlet', kodeOutlet)
      .maybeSingle()

    if (sessionErr || !sessionRow || sessionRow.status !== 'CONNECTED') {
      const skipReason = sessionErr
        ? `Gagal membaca sesi WhatsApp outlet: ${sessionErr.message}`
        : sessionRow
          ? `Sesi WhatsApp outlet ${kodeOutlet} berstatus ${sessionRow.status}.`
          : `Sesi WhatsApp outlet ${kodeOutlet} belum terhubung.`

      await supabaseAdmin.from('web_digital_bill_logs').insert({
        id_payment: idPayment,
        kode_outlet: kodeOutlet,
        channel: 'WHATSAPP',
        recipient: normalizedWa,
        member_id: resolvedMember?.id ?? null,
        booking_id: primaryBookingId,
        status: 'SKIPPED',
        provider: 'OUTLET_WA_BRIDGE',
        error_message: skipReason,
      })

      return jsonResponse({
        success: true,
        wa_sent: false,
        reason: 'outlet_wa_not_connected',
        provider: 'OUTLET_WA_BRIDGE',
        error: skipReason,
        bookings_completed: bookingResults,
      })
    }

    // 5. Build WhatsApp Digital Bill text (Strictly NO kode_outlet and NO raw id_payment!)
    const billDateStr = formatBillDate(body.payment_date)
    const billTimeStr = formatBillTime(body.payment_time)
    const customerName =
      typeof body.customer_name === 'string' && body.customer_name.trim()
        ? body.customer_name.trim()
        : resolvedMember?.full_name?.trim() || ''

    const items: BillItemInput[] = Array.isArray(body.items) ? body.items : []
    const itemLines: string[] = []
    for (const item of items) {
      if (!item || typeof item !== 'object') continue
      const itemName =
        typeof item.produk_jasa_nama === 'string' && item.produk_jasa_nama.trim()
          ? item.produk_jasa_nama.trim()
          : 'Layanan / Produk'
      const qtyStr = formatQty(item.qty)
      const discPct = Number(item.disc_percent || 0)
      const discNote = discPct > 0 ? ` (Disc ${discPct}%)` : ''
      const lineTotal = formatRupiah(item.subtotal || 0)
      itemLines.push(`• ${itemName}${discNote}\n   ${qtyStr}x — ${lineTotal}`)
    }
    if (itemLines.length === 0) {
      itemLines.push(`• Perawatan / Produk Zen\n   1x — ${formatRupiah(body.total || 0)}`)
    }

    const subtotalVal = Number(body.subtotal || 0)
    const discPromoVal = Number(body.disc_promo || 0)
    const discPurposeVal = Number(body.disc_purpose || 0)
    const gcVal = Number(body.gc_value || 0)
    const totalVal = Number(body.total || 0)
    const promoName = typeof body.promo_name === 'string' ? body.promo_name.trim() : ''

    const summaryLines: string[] = []
    const hasDeductions = discPromoVal > 0 || discPurposeVal > 0 || gcVal > 0
    if (hasDeductions && subtotalVal > 0) {
      summaryLines.push(`Subtotal : ${formatRupiah(subtotalVal)}`)
    }
    if (discPromoVal > 0) {
      summaryLines.push(
        `${promoName ? `Promo (${promoName})` : 'Potongan Promo'} : -${formatRupiah(discPromoVal)}`
      )
    }
    if (discPurposeVal > 0) {
      summaryLines.push(`Diskon Tambahan : -${formatRupiah(discPurposeVal)}`)
    }
    if (gcVal > 0) {
      summaryLines.push(`Gift Certificate : -${formatRupiah(gcVal)}`)
    }
    summaryLines.push(`*Total Pembayaran : ${formatRupiah(totalVal)}*`)

    const ratingCodes: string[] = []
    if (Array.isArray(body.rating_codes)) {
      for (const rc of body.rating_codes) {
        if (typeof rc === 'string' && rc.trim() && !ratingCodes.includes(rc.trim())) {
          ratingCodes.push(rc.trim())
        }
      }
    }

    const messageParts: string[] = [
      '*ZEN FAMILY SPA & REFLEXOLOGY*',
      '*Digital Bill*',
      '',
      `Outlet : ${outletName}`,
      `Tanggal : ${billDateStr}, ${billTimeStr} ${tzLabel}`,
    ]
    if (customerName) {
      messageParts.push(`Tamu : ${customerName}`)
    }
    messageParts.push(
      '--------------------------------',
      '*Rincian Transaksi:*',
      itemLines.join('\n'),
      '--------------------------------',
      ...summaryLines,
      '',
      'Terima kasih telah berkunjung ke Zen Family Spa & Reflexology.'
    )

    if (ratingCodes.length === 1) {
      messageParts.push(
        '',
        'Bantu kami meningkatkan pelayanan dengan mengisi ulasan singkat:',
        `https://zfeedback.zenfamilyspa.id/?ratingcode=${encodeURIComponent(ratingCodes[0])}`
      )
    } else if (ratingCodes.length > 1) {
      messageParts.push(
        '',
        'Bantu kami meningkatkan pelayanan dengan mengisi ulasan singkat:',
        ...ratingCodes.map(
          (code, idx) =>
            `Tamu ${idx + 1}: https://zfeedback.zenfamilyspa.id/?ratingcode=${encodeURIComponent(code)}`
        )
      )
    }

    const billMessage = messageParts.join('\n')

    // 6. Send clean text Digital Bill via Outlet WhatsApp Bridge (zen-wa-bridge, no media, no Fonnte fallback)
    let targetChatId = ''
    let targetRemoteJid = normalizedWa
    const { data: chatRow } = await supabaseAdmin
      .from('crm_wa_chats')
      .select('id, remote_jid, phone_number')
      .eq('kode_outlet', kodeOutlet)
      .eq('phone_number', normalizedWa)
      .order('last_message_at', { ascending: false })
      .limit(1)
      .maybeSingle()

    if (chatRow?.remote_jid) {
      targetChatId = chatRow.id
      targetRemoteJid = chatRow.remote_jid
    }

    const sentByUserId =
      typeof sessionRow.connected_by === 'string' && UUID_RE.test(sessionRow.connected_by.trim())
        ? sessionRow.connected_by.trim()
        : FALLBACK_SYSTEM_UUID

    let bridgeRes: Response
    try {
      bridgeRes = await fetch(`${bridgeUrl}/api/messages/send-text`, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'X-Bridge-Secret': bridgeSecret,
        },
        body: JSON.stringify({
          kode_outlet: kodeOutlet,
          chat_id: targetChatId,
          remote_jid: targetRemoteJid,
          text: billMessage,
          sent_by_user_id: sentByUserId,
          sent_by_name: 'POS Digital Bill',
          sent_by_role: 0,
        }),
        signal: AbortSignal.timeout(15000),
      })
    } catch (fetchErr) {
      const reason =
        fetchErr instanceof Error ? fetchErr.message : 'Network error calling Outlet WhatsApp Bridge.'
      await supabaseAdmin.from('web_digital_bill_logs').insert({
        id_payment: idPayment,
        kode_outlet: kodeOutlet,
        channel: 'WHATSAPP',
        recipient: normalizedWa,
        member_id: resolvedMember?.id ?? null,
        booking_id: primaryBookingId,
        status: 'FAILED',
        provider: 'OUTLET_WA_BRIDGE',
        error_message: reason,
      })
      console.error(
        '[send-pos-digital-bill] Outlet WA Bridge network failure:',
        JSON.stringify({ kode_outlet: kodeOutlet, reason })
      )
      return jsonResponse(
        {
          success: false,
          wa_sent: false,
          provider: 'OUTLET_WA_BRIDGE',
          error: reason,
          bookings_completed: bookingResults,
        },
        502
      )
    }

    const bridgeData = await bridgeRes.json().catch(() => ({}))
    if (!bridgeRes.ok || typeof bridgeData?.error === 'string') {
      const reason =
        typeof bridgeData?.error === 'string' && bridgeData.error.trim()
          ? bridgeData.error.trim()
          : `Outlet WhatsApp Bridge returned HTTP ${bridgeRes.status}.`

      await supabaseAdmin.from('web_digital_bill_logs').insert({
        id_payment: idPayment,
        kode_outlet: kodeOutlet,
        channel: 'WHATSAPP',
        recipient: normalizedWa,
        member_id: resolvedMember?.id ?? null,
        booking_id: primaryBookingId,
        status: 'FAILED',
        provider: 'OUTLET_WA_BRIDGE',
        provider_response: bridgeData,
        error_message: reason,
      })

      console.error(
        '[send-pos-digital-bill] Outlet WA Bridge rejected:',
        JSON.stringify({
          http_status: bridgeRes.status,
          reason,
          kode_outlet: kodeOutlet,
        })
      )
      return jsonResponse(
        {
          success: false,
          wa_sent: false,
          provider: 'OUTLET_WA_BRIDGE',
          error: reason,
          bookings_completed: bookingResults,
        },
        502
      )
    }

    await supabaseAdmin.from('web_digital_bill_logs').insert({
      id_payment: idPayment,
      kode_outlet: kodeOutlet,
      channel: 'WHATSAPP',
      recipient: normalizedWa,
      member_id: resolvedMember?.id ?? null,
      booking_id: primaryBookingId,
      status: 'SENT',
      provider: 'OUTLET_WA_BRIDGE',
      provider_response: bridgeData,
    })

    return jsonResponse({
      success: true,
      wa_sent: true,
      provider: 'OUTLET_WA_BRIDGE',
      recipient: normalizedWa,
      member_matched: Boolean(resolvedMember),
      bookings_completed: bookingResults,
    })
  } catch (err) {
    return jsonResponse(
      { error: err instanceof Error ? err.message : 'Unexpected server error.' },
      500
    )
  }
})
