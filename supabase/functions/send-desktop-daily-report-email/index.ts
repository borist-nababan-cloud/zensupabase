import { createClient } from 'npm:@supabase/supabase-js@2'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

const EMAIL_RE = /^[^\s@]+@[^\s@]+\.[^\s@]+$/
const DATE_RE = /^\d{4}-\d{2}-\d{2}$/
const MAX_RECIPIENTS = 25
const MAX_SUBJECT_LEN = 200
const MAX_HTML_LEN = 512_000
const MAX_NOTES_LEN = 32_000
const MAX_PDF_BASE64_LEN = 7_000_000 // ~5 MB PDF

function jsonResponse(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
}

function escapeHtml(raw: unknown): string {
  return String(raw ?? '')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;')
    .replace(/'/g, '&#39;')
}

function sanitizePdfFilename(raw: unknown, fallbackDate: string): string {
  const base = typeof raw === 'string' ? raw.trim() : ''
  const cleaned = base
    .replace(/[^A-Za-z0-9._-]+/g, '_')
    .replace(/^[._]+/, '')
    .slice(0, 80)

  if (cleaned) {
    return cleaned.toLowerCase().endsWith('.pdf') ? cleaned : `${cleaned}.pdf`
  }

  const compactDate = fallbackDate ? fallbackDate.replace(/-/g, '') : 'report'
  return `${compactDate}.pdf`
}

function composeFinalReportHtml(htmlBody: string, notesText: string): string {
  const trimmedNotes = notesText.trim()
  let notesHtml = ''
  if (trimmedNotes) {
    const formattedNotes = escapeHtml(trimmedNotes).replace(/\r?\n/g, '<br>')
    notesHtml = `
<div style="margin-top:20px;padding:12px 14px;background-color:#F8F5F1;border:1px solid #D2C0A7;border-left:4px solid #889D35;border-radius:6px;font-family:Arial,sans-serif;font-size:13px;color:#3C3C32;line-height:1.5;">
  ${formattedNotes}
</div>`
  }

  const disclaimerHtml = `
<hr style="margin-top:24px;border:none;border-top:1px solid #D2C0A7;" />
<small style="display:block;font-family:Arial,sans-serif;font-size:11px;color:#6E6B62;line-height:1.45;">
  This email and any files transmitted with it are confidential and intended solely for the use of the
  individual or entity to whom they are addressed. If you have received this email in error please notify
  the author and delete this email from your system. This message contains confidential information and is
  intended only for the individual named. If you are not the named addressee you should not disseminate,
  distribute or copy this e-mail. Unauthorized use of this message and its contents in any manner or form
  is strictly prohibited and may be unlawful. Zen Family Spa And Reflexology and the author give no warranty
  as to the accuracy or completeness of this message and its contents. Any opinion expressed in this message
  and its contents may be personal to the author and not reflect the opinion of Zen Family Spa And Reflexology.
  Any confidentiality or privilege is not waived or lost because this message and its contents have been sent
  to you by mistake.
</small>`

  const extraSection = `${notesHtml}${disclaimerHtml}`
  const bodyCloseMatch = htmlBody.match(/<\/body\s*>/i)
  if (bodyCloseMatch && bodyCloseMatch.index !== undefined) {
    return (
      htmlBody.slice(0, bodyCloseMatch.index) +
      extraSection +
      htmlBody.slice(bodyCloseMatch.index)
    )
  }

  return `<!DOCTYPE html><html><head><meta charset="utf-8"></head><body>${htmlBody}${extraSection}</body></html>`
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

function resolveWebhookConfig(): { webhookUrl: string; webhookSecret: string } {
  let webhookUrl = (Deno.env.get('N8N_DESKTOP_REPORT_EMAIL_WEBHOOK_URL') || '').trim()
  if (!webhookUrl) {
    const bookingWebhookUrl = (Deno.env.get('N8N_BOOKING_EMAIL_WEBHOOK_URL') || '').trim()
    if (bookingWebhookUrl) {
      try {
        const parsed = new URL(bookingWebhookUrl)
        webhookUrl = `${parsed.origin}/webhook/zen-desktop-daily-report-email`
      } catch {
        webhookUrl = ''
      }
    }
  }

  const webhookSecret = (
    Deno.env.get('N8N_DESKTOP_REPORT_EMAIL_WEBHOOK_SECRET') ||
    Deno.env.get('N8N_BOOKING_EMAIL_WEBHOOK_SECRET') ||
    ''
  ).trim()

  return { webhookUrl, webhookSecret }
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }
  if (req.method !== 'POST') {
    return jsonResponse({ success: false, error: 'Method not allowed' }, 405)
  }

  const supabaseUrl = (Deno.env.get('SUPABASE_URL') || '').trim().replace(/\/+$/, '')
  const anonKey = (Deno.env.get('SUPABASE_ANON_KEY') || '').trim()
  const serviceRoleKey = (Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || '').trim()

  if (!supabaseUrl || !serviceRoleKey) {
    return jsonResponse({ success: false, error: 'Konfigurasi server Supabase belum lengkap.' }, 500)
  }

  const isAuthorized = await verifyCallerApiKey(req, supabaseUrl, anonKey, serviceRoleKey)
  if (!isAuthorized) {
    return jsonResponse({ success: false, error: 'Unauthorized: API key tidak valid.' }, 401)
  }

  let body: Record<string, unknown>
  try {
    const parsed = await req.json()
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return jsonResponse({ success: false, error: 'Payload JSON tidak valid.' }, 400)
    }
    body = parsed as Record<string, unknown>
  } catch {
    return jsonResponse({ success: false, error: 'Body permintaan harus berupa JSON valid.' }, 400)
  }

  const kodeOutlet = typeof body.kode_outlet === 'string' ? body.kode_outlet.trim() : ''
  const outletNameInput = typeof body.outlet_name === 'string' ? body.outlet_name.trim() : ''
  const tanggal = typeof body.tanggal === 'string' ? body.tanggal.trim() : ''
  const subject = typeof body.subject === 'string' ? body.subject.trim() : ''
  const htmlBodyRaw = typeof body.html_body === 'string' ? body.html_body.trim() : ''
  const notesText = typeof body.notes_text === 'string' ? body.notes_text : ''
  const pdfFilenameRaw = body.pdf_filename
  const pdfBase64Raw = typeof body.pdf_base64 === 'string' ? body.pdf_base64 : ''

  if (!kodeOutlet) {
    return jsonResponse({ success: false, error: 'Field kode_outlet wajib diisi.' }, 400)
  }

  if (tanggal && !DATE_RE.test(tanggal)) {
    return jsonResponse({ success: false, error: 'Format tanggal harus YYYY-MM-DD.' }, 400)
  }

  if (!subject || subject.length > MAX_SUBJECT_LEN) {
    return jsonResponse(
      { success: false, error: `Subject wajib diisi (maks. ${MAX_SUBJECT_LEN} karakter).` },
      400
    )
  }

  if (!htmlBodyRaw || htmlBodyRaw.length > MAX_HTML_LEN) {
    return jsonResponse(
      { success: false, error: `Konten html_body wajib diisi (maks. ${MAX_HTML_LEN} karakter).` },
      400
    )
  }

  if (notesText.length > MAX_NOTES_LEN) {
    return jsonResponse(
      { success: false, error: `Catatan terlalu panjang (maks. ${MAX_NOTES_LEN} karakter).` },
      400
    )
  }

  // Validasi dan deduplikasi daftar penerima
  const rawRecipients = Array.isArray(body.recipients) ? body.recipients : []
  const seen = new Set<string>()
  const recipients: string[] = []
  for (const item of rawRecipients) {
    if (typeof item !== 'string') continue
    const addr = item.trim()
    if (!addr || !EMAIL_RE.test(addr)) continue
    const lower = addr.toLowerCase()
    if (seen.has(lower)) continue
    seen.add(lower)
    recipients.push(addr)
    if (recipients.length >= MAX_RECIPIENTS) break
  }

  if (recipients.length === 0) {
    return jsonResponse(
      { success: false, error: 'Minimal 1 alamat email penerima aktif yang valid diperlukan.' },
      400
    )
  }

  // Validasi opsional lampiran PDF Base64
  let cleanPdfBase64 = ''
  if (pdfBase64Raw.trim()) {
    cleanPdfBase64 = pdfBase64Raw.replace(/\s+/g, '')
    if (cleanPdfBase64.length > MAX_PDF_BASE64_LEN) {
      return jsonResponse(
        { success: false, error: 'Ukuran lampiran PDF melebihi batas maksimum (~5 MB).' },
        400
      )
    }
    if (!cleanPdfBase64.startsWith('JVBERi0')) {
      return jsonResponse(
        { success: false, error: 'Format lampiran tidak valid (wajib berupa file PDF).' },
        400
      )
    }
  }

  // Verifikasi kode_outlet aktif di public.master_outlet
  const adminClient = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  })

  const { data: outletRow, error: outletErr } = await adminClient
    .from('master_outlet')
    .select('kode_outlet, name_outlet, active')
    .eq('kode_outlet', kodeOutlet)
    .maybeSingle()

  if (outletErr) {
    return jsonResponse(
      { success: false, error: 'Gagal memverifikasi outlet di database.' },
      500
    )
  }

  if (!outletRow || outletRow.active !== true) {
    return jsonResponse(
      { success: false, error: `Outlet '${kodeOutlet}' tidak ditemukan atau tidak aktif.` },
      403
    )
  }

  const { webhookUrl, webhookSecret } = resolveWebhookConfig()
  if (!webhookUrl) {
    return jsonResponse(
      {
        success: false,
        error:
          'Secret N8N_DESKTOP_REPORT_EMAIL_WEBHOOK_URL atau N8N_BOOKING_EMAIL_WEBHOOK_URL belum dikonfigurasi di Supabase.',
      },
      500
    )
  }

  const finalHtml = composeFinalReportHtml(htmlBodyRaw, notesText)
  const pdfFilename = sanitizePdfFilename(pdfFilenameRaw, tanggal)
  const outletName = outletNameInput || String(outletRow.name_outlet || kodeOutlet)

  const n8nPayload = {
    kode_outlet: kodeOutlet,
    outlet_name: outletName,
    tanggal: tanggal || '',
    to_emails: recipients.join(', '),
    recipients,
    subject,
    html_body: finalHtml,
    pdf_filename: cleanPdfBase64 ? pdfFilename : '',
    pdf_base64: cleanPdfBase64,
  }

  const headers: Record<string, string> = {
    'Content-Type': 'application/json',
  }
  if (webhookSecret) {
    headers['x-zen-webhook-secret'] = webhookSecret
  }

  try {
    const n8nRes = await fetch(webhookUrl, {
      method: 'POST',
      headers,
      body: JSON.stringify(n8nPayload),
      signal: AbortSignal.timeout(30_000),
    })

    const rawText = await n8nRes.text()
    let parsedResp: Record<string, unknown> | null = null
    try {
      parsedResp = rawText ? (JSON.parse(rawText) as Record<string, unknown>) : null
    } catch {
      parsedResp = null
    }

    if (!n8nRes.ok || parsedResp?.success === false) {
      const errMsg =
        typeof parsedResp?.error === 'string' && parsedResp.error.trim()
          ? parsedResp.error.trim()
          : typeof parsedResp?.message === 'string' && parsedResp.message.trim()
          ? parsedResp.message.trim()
          : `Webhook n8n mengembalikan status HTTP ${n8nRes.status}.`
      return jsonResponse({ success: false, error: errMsg }, 502)
    }

    return jsonResponse({
      success: true,
      messageId: typeof parsedResp?.messageId === 'string' ? parsedResp.messageId : null,
      recipient_count: recipients.length,
      kode_outlet: kodeOutlet,
      tanggal: tanggal || null,
    })
  } catch (err) {
    const isTimeout = err instanceof Error && err.name === 'TimeoutError'
    const message = isTimeout
      ? 'Waktu tunggu koneksi ke webhook email n8n habis (timeout).'
      : err instanceof Error
      ? err.message
      : 'Gagal menghubungi webhook email n8n.'
    return jsonResponse({ success: false, error: message }, isTimeout ? 504 : 502)
  }
})
