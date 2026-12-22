// supabase/functions/pay-webhook/index.ts
//
// Recebe o aviso de pagamento da InfinitePay (reserva E plano).
//
// IMPORTANTE: no painel do Supabase, esteja com "Verify JWT with legacy
// secret" DESLIGADO (a InfinitePay chama sem Authorization; o pay-create e o
// pay-check já rodam com essa chave desligada). Se o toggle ligar sozinho
// depois de um deploy, desligue de novo.
//
// A InfinitePay NÃO assina o webhook (doc oficial: "O webhook não tem
// assinatura. Para ter certeza de que o pagamento foi aprovado, confirme
// cada aviso pelo payment_check"). Por isso esta função NÃO confia em nada
// do corpo: pergunta à InfinitePay se o pedido está mesmo pago, e só marca
// como pago quando a resposta é paid: true.
//
// O order_nsu é o que identifica o pedido:
//   - reserva: bookings.id  -> confirm_payment(...)
//   - plano:   payments.id  -> confirm_plan_payment(...)
// A função olha em qual tabela o id existe e chama a porta certa.

import { createClient } from 'npm:@supabase/supabase-js@2';

const URL_SB  = Deno.env.get('SUPABASE_URL')!;
// o projeto usa as chaves novas (sb_secret_...); cai no legado se não houver
const SERVICE = (() => {
  try {
    const j = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}');
    if (j && j.default) return j.default as string;
  } catch (_) { /* segue pro legado */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
})();
const HANDLE  = Deno.env.get('INFINITEPAY_HANDLE') ?? 'igor-gustavo-de-lima-';

const sup = createClient(URL_SB, SERVICE, { auth: { persistSession: false } });

const out = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', 'Access-Control-Allow-Origin': '*' }
  });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return out({ ok: true });
  if (req.method !== 'POST') return out({ ok: false, error: 'metodo' }, 405);

  let body: any = {};
  try { body = await req.json(); } catch { return out({ ok: false, error: 'json_invalido' }, 400); }

  // Só o evento de pagamento aprovado interessa; os outros não mexem em nada.
  const evento = String(body.event || body.event_type || '').toLowerCase();
  if (evento && evento !== 'paid') return out({ ok: true, ignorado: evento });

  const order = String(body.order_nsu || '').trim();
  if (!order) return out({ ok: false, error: 'sem_order_nsu' }, 400);

  const transaction = String(body.transaction_nsu || '').trim();
  const slug        = String(body.invoice_slug || body.slug || '').trim();
  if (!transaction && !slug) return out({ ok: false, error: 'sem_dados_da_compra' }, 400);

  // ---- A TRAVA: confere direto na InfinitePay ----
  let check: any;
  try {
    const r = await fetch('https://api.checkout.infinitepay.io/payment_check', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        handle: HANDLE,
        order_nsu: order,
        transaction_nsu: transaction,
        slug
      })
    });
    check = await r.json();
  } catch (_) {
    // não conseguimos confirmar agora: 400 faz a InfinitePay reenviar depois
    return out({ ok: false, error: 'payment_check_falhou' }, 400);
  }

  if (!check || check.success !== true || check.paid !== true) {
    return out({ ok: false, error: 'nao_pago' }, 200); // aviso falso: ignora
  }

  const metodo = check.capture_method === 'credit_card' ? 'card' : 'pix';
  const ref = transaction || slug || null;

  // ---- é pagamento de PLANO? (o id existe em payments) ----
  let ehPlano = false;
  {
    const { data: pay, error: ePay } = await sup
      .from('payments')
      .select('id')
      .eq('id', order)
      .maybeSingle();
    // erro aqui (grant faltando, rede) NÃO pode virar "não é plano":
    // isso mandaria o pagamento de plano para confirm_payment e o plano
    // nunca ativaria. Devolve 400 para a InfinitePay reenviar depois.
    if (ePay) {
      return out({ ok: false, error: 'erro_interno', detalhe: String((ePay as any).message || ePay) }, 400);
    }
    ehPlano = !!pay;
  }

  if (ehPlano) {
    const { data, error } = await sup.rpc('confirm_plan_payment', {
      p_payment: order,
      p_paid_cents: Number(check.paid_amount || check.amount || 0) || null,
      p_ref: ref
    });
    if (error) {
      return out({ ok: false, error: 'erro_interno', detalhe: String((error as any).message || error) }, 400);
    }
    return out({ ok: true, plano: true, result: data });
  }

  // ---- senão, é reserva (bookings.id) ----
  const { data, error } = await sup.rpc('confirm_payment', {
    p_id: order,
    p_ref: ref,
    p_method: metodo
  });

  if (error) {
    return out({ ok: false, error: 'erro_interno', detalhe: String((error as any).message || error) }, 400);
  }
  return out({ ok: true, code: (data as any)?.code ?? null });
});
