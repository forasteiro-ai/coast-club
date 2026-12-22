-- =====================================================================
--  COAST CLUB · PAGAMENTO DO PLANO PELA INFINITEPAY (confirmação)
--  Aplicar no SQL Editor do Supabase. Idempotente.
--
--  O cliente aceita o contrato no site, o site chama request_plan() (já
--  existia: cria subscription + payment pendentes) e depois a Edge
--  Function plan-create gera o link da InfinitePay com order_nsu =
--  payments.id.
--
--  Quando a InfinitePay avisa que pagou, o pay-webhook confere o
--  pagamento no /payment_check e chama confirm_plan_payment(payment_id).
--  Esta função é a ÚNICA porta para ativar o plano pelo pagamento:
--  só o service_role (Edge Function) executa. O cliente e o anon não.
-- =====================================================================

create or replace function public.confirm_plan_payment(
  p_payment    uuid,
  p_paid_cents int default null,
  p_ref        text default null
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_pay payments;
  v_res jsonb;
begin
  select * into v_pay from payments where id = p_payment for update;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'pagamento_inexistente');
  end if;

  -- já pago: idempotente (webhook pode chegar duas vezes)
  if v_pay.status = 'pago' then
    return jsonb_build_object('ok', true, 'ja_pago', true);
  end if;
  if v_pay.status <> 'pendente' then
    return jsonb_build_object('ok', false, 'error', 'pagamento_nao_pendente', 'status', v_pay.status);
  end if;

  -- ativa o ciclo da assinatura e marca o pagamento como pago
  v_res := public.activate_plan(v_pay.subscription, v_pay.id, p_paid_cents);

  if (v_res ->> 'ok')::boolean then
    update payments
       set raw = coalesce(raw, '{}'::jsonb) || jsonb_build_object('ref', p_ref, 'confirmed_by', 'infinite')
     where id = v_pay.id;
  end if;

  return v_res;
end;
$$;

-- só a Edge Function (service_role) confirma pagamento de plano
revoke all on function public.confirm_plan_payment(uuid, int, text) from public, anon, authenticated;
grant execute on function public.confirm_plan_payment(uuid, int, text) to service_role;

-- ---------------------------------------------------------------------
--  Ver o que o cliente pagou (para o painel do dono / suporte)
-- ---------------------------------------------------------------------
create or replace function public.owner_plan_payments(p_customer uuid default null)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select case when not public.is_owner() then
           jsonb_build_object('ok', false, 'error', 'sem_permissao')
         else jsonb_build_object('ok', true, 'payments', coalesce((
           select jsonb_agg(jsonb_build_object(
                    'id', p.id, 'customer', p.customer, 'plan_id', p.plan_id,
                    'amount_cents', p.amount_cents, 'status', p.status,
                    'paid_at', p.paid_at, 'created_at', p.created_at,
                    'checkout_url', p.checkout_url,
                    'name', (select pr.name from profiles pr where pr.id = p.customer)
                  ) order by p.created_at desc)
             from payments p
            where (p_customer is null or p.customer = p_customer)
         ), '[]'::jsonb))
  end;
$$;

revoke all on function public.owner_plan_payments(uuid) from public, anon;
grant execute on function public.owner_plan_payments(uuid) to authenticated;

-- =====================================================================
-- FIM
-- =====================================================================
