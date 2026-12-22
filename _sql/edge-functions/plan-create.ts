// supabase/functions/plan-create/index.ts
//
// Cria o link de pagamento da InfinitePay para um pagamento de PLANO
// (tabela payments), depois que o cliente aceitou o contrato no site.
//
// Chamada pelo navegador do cliente com o JWT da conta dele:
//   POST /functions/v1/plan-create   { "payment_id": "<uuid>" }
//   Authorization: Bearer <access_token>
//   apikey: sb_publishable_...
//
// Deploy com "Verify JWT with legacy secret" DESLIGADO (como pay-create):
// a função valida o token do usuário por conta própria (auth.getUser).

import { createClient } from 'npm:@supabase/supabase-js@2';

const URL_SB = Deno.env.get('SUPABASE_URL')!;
const SERVICE = (() => {
  try {
    const j = JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}');
    if (j && j.default) return j.default as string;
  } catch (_) { /* segue pro legado */ }
  return Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!;
})();
const HANDLE = Deno.env.get('INFINITEPAY_HANDLE') ?? 'igor-gustavo-de-lima-';
const SITE = Deno.env.get('COAST_SITE_URL') ?? 'https://coastclubbarbershop.com.br';

const sup = createClient(URL_SB, SERVICE, { auth: { persistSession: false } });

const cors = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS'
};
const out = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json', ...cors }
  });

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: cors });
  if (req.method !== 'POST') return out({ ok: false, error: 'metodo' }, 405);

  // 1) quem está chamando é um cliente logado?
  const jw = (req.headers.get('Authorization') || '').replace(/^Bearer\s+/i, '').trim();
  if (!jw) return out({ ok: false, error: 'nao_autenticado' }, 401);
  const { data: who, error: eWho } = await sup.auth.getUser(jw);
  if (eWho || !who || !who.user) return out({ ok: false, error: 'nao_autenticado' }, 401);
  const uid = who.user.id;

  // 2) o pagamento existe, é dele e está pendente?
  let body: any = {};
  try { body = await req.json(); } catch { return out({ ok: false, error: 'json_invalido' }, 400); }
  const payId = String(body.payment_id || '').trim();
  if (!payId) return out({ ok: false, error: 'payment_id_ausente' }, 400);

  const { data: pay, error: ePay } = await sup
    .from('payments')
    .select('id, customer, subscription, plan_id, amount_cents, status, checkout_url')
    .eq('id', payId)
    .maybeSingle();

  if (ePay) return out({ ok: false, error: 'erro_interno', detalhe: ePay.message }, 500);
  if (!pay) return out({ ok: false, error: 'pagamento_inexistente' }, 404);
  if (pay.customer !== uid) return out({ ok: false, error: 'sem_permissao' }, 403);
  if (pay.status !== 'pendente') return out({ ok: false, error: 'pagamento_ja_resolvido', status: pay.status }, 400);
  if (pay.checkout_url) return out({ ok: true, url: pay.checkout_url }); // reaproveita o link já criado

  // nome do plano, só para aparecer no checkout
  let nome = 'Plano Coast Club';
  try {
    const { data: pl } = await sup.from('plans').select('name').eq('id', pay.plan_id).maybeSingle();
    if (pl && pl.name) nome = pl.name;
  } catch (_) { /* usa o padrão */ }

  // 3) cria o link na InfinitePay (handle basta; a chave de API é opcional p/ criar link)
  const desc = `${nome} — ${new Date().toLocaleDateString('pt-BR', { timeZone: 'America/Sao_Paulo' })}`;
  let link: any = null;
  try {
    const r = await fetch('https://api.checkout.infinitepay.io/links', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        handle: HANDLE,
        items: [{ description: desc, price: Number(pay.amount_cents), quantity: 1 }],
        order_nsu: pay.id,                       // o webhook usa isso para achar o pagamento
        redirect_url: `${SITE}/?plano_pago=${encodeURIComponent(pay.id)}`,
        webhook_url: `${URL_SB}/functions/v1/pay-webhook`
      })
    });
    link = await r.json();
  } catch (e) {
    return out({ ok: false, error: 'gateway_indisponivel', detalhe: String(e) }, 502);
  }

  if (!link || !link.url) return out({ ok: false, error: 'gateway_recusou', detalhe: link }, 502);

  // guarda o link para reaproveitar (se o cliente recarregar a página, não cria outro)
  await sup.from('payments').update({ checkout_url: link.url }).eq('id', pay.id);

  return out({ ok: true, url: link.url, amount_cents: pay.amount_cents, plan_name: nome });
});
