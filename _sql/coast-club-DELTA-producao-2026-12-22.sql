-- =====================================================================
--  COAST CLUB · DELTA: alinha a produção ao BANCO-COMPLETO
--  Idempotente. Rode uma vez no SQL Editor do Supabase.
--
--  O que muda:
--   · book_slot        passa a ler o horário especial (21-24/12 abre 7h)
--   · owner_checkout   crédito esgotado vira avulso (não trava o balcão)
--   · activate_plan    créditos vêm sempre do plano
--   · owner_customers  devolve sub_status / sub_price (painel)
--   · owner_customer_card  NOVA: o site chama, em produção dava 404
--   · grants do service_role nas tabelas (plan-create / pay-webhook)
--   · remove 2 policies duplicadas de business_hours
-- =====================================================================

grant execute on function public.confirm_payment(uuid, text, text) to service_role;

grant execute on function public.set_payment_link(uuid, text, text) to service_role;

grant execute on function public.release_expired() to service_role;

drop policy if exists business_hours_owner  on public.business_hours;

drop policy if exists business_hours_public on public.business_hours;

drop policy if exists bh_read on public.business_hours;

create policy bh_read on public.business_hours for select to anon, authenticated
  using (true);

drop policy if exists bh_write on public.business_hours;

create policy bh_write on public.business_hours for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

create or replace function public.book_slot(
  p_service_ids text[],
  p_date        date,
  p_time        time,
  p_name        text,
  p_wa          text,
  p_email       text default null,
  p_coupon      text default null,
  p_method      text default 'pix',
  p_last4       text default null
) returns jsonb
language plpgsql security definer set search_path = public
as $fn$
declare
  v_set   settings;
  v_q     jsonb;
  v_row   bookings;
  v_hour  int;
  v_min   int;
  v_step  int;
  v_dur   int;
  v_n     int;
  v_end   time;
  v_names text;
  v_ids   text[];
  v_day   record;
begin
  if p_name is null or length(trim(p_name)) < 3 then
    return jsonb_build_object('ok', false, 'error', 'nome_invalido');
  end if;
  if p_wa is null or length(regexp_replace(p_wa, '\D', '', 'g')) < 10 then
    return jsonb_build_object('ok', false, 'error', 'whatsapp_invalido');
  end if;
  if p_method is null or p_method not in ('pix', 'card') then
    return jsonb_build_object('ok', false, 'error', 'pagamento_invalido');
  end if;

  select * into v_set from settings where id = 1;
  v_step := coalesce(v_set.slot_minutes, 30);

  -- horário do dia: exceção (dez 21-24) ou o normal
  select * into v_day from public.day_hours(p_date);
  -- sem exceção e sem linha em settings: usa a própria settings
  if v_day is null or v_day.open_hour is null then
    v_day := row(v_set.open_hour, v_set.close_hour, v_set.lunch_hour, false);
  end if;

  v_q := public.quote_multi(p_service_ids, p_coupon);
  if not (v_q ->> 'ok')::boolean then
    return v_q;
  end if;
  v_n   := (v_q ->> 'services')::int;
  v_dur := (v_q ->> 'duration')::int;

  select array_agg(id order by id) into v_ids
    from services where id = any(p_service_ids) and active;
  select string_agg(name, ' + ' order by name) into v_names
    from services where id = any(v_ids);

  -- dia fechado pelo dono (feriado, emergência): ninguém reserva
  if exists (select 1 from public.business_hours h
              where h.date = p_date and coalesce(h.closed, false)) then
    return jsonb_build_object('ok', false, 'error', 'dia_fechado');
  end if;

  -- domingo só abre se tiver horário especial cadastrado
  if extract(dow from p_date) = 0 and not coalesce(v_day.is_special, false) then
    return jsonb_build_object('ok', false, 'error', 'domingo_fechado');
  end if;

  v_hour := extract(hour from p_time);
  v_min  := extract(minute from p_time);
  if v_min % v_step <> 0 then
    return jsonb_build_object('ok', false, 'error', 'horario_fora_da_grade', 'slot', v_step);
  end if;

  if v_hour < v_day.open_hour or v_hour >= v_day.close_hour then
    return jsonb_build_object('ok', false, 'error', 'fora_do_horario');
  end if;

  -- almoço: se a exceção trouxer lunch_hour nulo, aquele dia não tem pausa
  if v_day.lunch_hour is not null and v_hour = v_day.lunch_hour then
    return jsonb_build_object('ok', false, 'error', 'horario_de_almoco');
  end if;

  v_end := p_time + make_interval(mins => v_dur);
  if v_day.lunch_hour is not null
     and p_time < make_time(v_day.lunch_hour, 0, 0)
     and v_end > make_time(v_day.lunch_hour, 0, 0) then
    return jsonb_build_object('ok', false, 'error', 'passa_do_almoco');
  end if;
  if v_end > make_time(v_day.close_hour, 0, 0) then
    return jsonb_build_object('ok', false, 'error', 'passa_do_fechamento');
  end if;

  if (p_date + p_time) at time zone public.store_tz() <= now() then
    return jsonb_build_object('ok', false, 'error', 'horario_passado');
  end if;

  if coalesce(v_set.max_active_per_wa, 0) > 0 then
    perform pg_advisory_xact_lock(hashtext(right(regexp_replace(p_wa, '\D', '', 'g'), 10)));
    if (
      select count(*)
      from public.bookings b
      where b.status <> 'cancelado'
        and right(regexp_replace(b.client_wa, '\D', '', 'g'), 10)
          = right(regexp_replace(p_wa, '\D', '', 'g'), 10)
        and (b.date + b.time) at time zone public.store_tz() > now()
    ) >= v_set.max_active_per_wa then
      return jsonb_build_object('ok', false, 'error', 'limite_reservas', 'max', v_set.max_active_per_wa);
    end if;
  end if;

  begin
    insert into bookings (
      date, time, service_id, service_name, service_ids, service_names,
      duration_min, base, coupon, coupon_pct, total,
      client_name, client_wa, client_email, pay_method, pay_last4, status,
      deposit_pct, deposit
    ) values (
      p_date, p_time,
      v_ids[1], coalesce(v_names, ''),
      v_ids, v_names, v_dur,
      (v_q ->> 'base')::numeric,
      v_q ->> 'coupon', (v_q ->> 'coupon_pct')::int, (v_q ->> 'total')::numeric,
      trim(p_name), trim(p_wa),
      nullif(trim(coalesce(p_email, '')), ''),
      p_method, nullif(trim(coalesce(p_last4, '')), ''),
      'pendente',
      (v_q ->> 'deposit_pct')::int, (v_q ->> 'deposit')::numeric
    )
    returning * into v_row;
  exception
    when exclusion_violation then
      return jsonb_build_object('ok', false, 'error', 'horario_ocupado');
    when unique_violation then
      return jsonb_build_object('ok', false, 'error', 'horario_ocupado');
  end;

  return jsonb_build_object('ok', true, 'booking', to_jsonb(v_row));
end;
$fn$;

grant execute on function public.book_slot(text[], date, time, text, text, text, text, text, text)
  to anon, authenticated;

create or replace function public.activate_plan(
  p_subscription uuid,
  p_payment      uuid default null,
  p_paid_cents   int default null
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_sub  subscriptions;
  v_cfg  club_config;
  v_plan plans;
  v_start timestamptz;
begin
  select * into v_cfg from club_config where id = 1;
  select * into v_sub from subscriptions where id = p_subscription;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'assinatura_inexistente');
  end if;

  -- BUG QUE ISSO EVITA: se o ciclo ainda está vigente e a gente reinicia
  -- cycle_start = now(), os atendimentos já usados saem da contagem e o
  -- cliente ganha 4 créditos novos sem pagar. Então: ciclo vigente NÃO
  -- ativa de novo. Só renova quando venceu (ou está na tolerância).
  if v_sub.status = 'ativo' and v_sub.cycle_end > now() then
    return jsonb_build_object(
      'ok', false,
      'error', 'ciclo_ainda_vigente',
      'cycle_end', v_sub.cycle_end
    );
  end if;

  v_start := now();

  -- BUG QUE ISSO EVITA: a assinatura pode ter sido criada sem credits_total
  -- (insert manual, versao antiga do fluxo). Sem isto o cliente ativava o
  -- plano e ficava com 0 créditos. O número de créditos vem SEMPRE do plano.
  select * into v_plan from plans where id = v_sub.plan_id;

  begin
    update subscriptions
       set status = 'ativo',
           cycle_start = v_start,
           cycle_end   = v_start + make_interval(days => coalesce(v_cfg.cycle_days, 30)),
           credits_total = coalesce(v_plan.credits, nullif(v_sub.credits_total, 0), 4),
           updated_at  = now()
     where id = p_subscription
    returning * into v_sub;
  exception when unique_violation then
    return jsonb_build_object('ok', false, 'error', 'ja_tem_plano_ativo');
  end;

  if p_payment is not null then
    update payments
       set status = 'pago',
           paid_at = now(),
           raw = coalesce(raw, '{}'::jsonb) || jsonb_build_object('paid_cents', p_paid_cents)
     where id = p_payment;
  end if;

  return jsonb_build_object(
    'ok', true,
    'cycle_start', v_sub.cycle_start,
    'cycle_end', v_sub.cycle_end,
    'credits_total', v_sub.credits_total
  );
end;
$$;

create or replace function public.owner_checkout(
  p_customer    uuid,
  p_service_ids text[],
  p_use_credit  boolean default null,   -- null = decide pela regra
  p_use_reward  uuid default null,      -- id do prêmio a usar
  p_price_cents int default null,       -- valor cobrado, no avulso
  p_booking_id  uuid default null,
  p_note        text default null
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg      club_config;
  v_has_cut  boolean;
  v_sub      subscriptions;
  v_usados   int;
  v_lp       loyalty_points;
  v_gives    boolean;
  v_visit    visits;
  v_reward   rewards;
  v_kind     text;
  v_used_cred boolean := false;
begin
  if not public.is_owner() then
    return jsonb_build_object('ok', false, 'error', 'sem_permissao');
  end if;
  if p_customer is null or coalesce(array_length(p_service_ids,1),0) = 0 then
    return jsonb_build_object('ok', false, 'error', 'dados_incompletos');
  end if;

  select * into v_cfg from club_config where id = 1;

  -- o atendimento tem corte dentro? é isso que define crédito e ponto
  select exists (
    select 1 from services s
     where s.id = any(p_service_ids) and s.is_cut
  ) into v_has_cut;

  -- ---------- usando prêmio ----------
  if p_use_reward is not null then
    select * into v_reward from rewards
     where id = p_use_reward and customer = p_customer and status = 'disponivel'
     for update;
    if not found then
      return jsonb_build_object('ok', false, 'error', 'premio_indisponivel');
    end if;
    v_kind := 'premio';
    v_used_cred := false;
    v_gives := false;   -- prêmio não gera ponto
  else
    -- ---------- decidindo crédito ----------
    select * into v_sub from subscriptions
     where customer = p_customer and status = 'ativo'
       and cycle_end + make_interval(days => coalesce(v_cfg.grace_days,0)) > now()
     limit 1;

    if p_use_credit is true and v_sub.id is null then
      return jsonb_build_object('ok', false, 'error', 'sem_plano_ativo');
    end if;

    -- REGRA DE PRODUTO: os créditos acabaram, o cliente PODE continuar sendo
    -- atendido pagando avulso. Devolver erro aqui travaria o Igor no balcão,
    -- com o cliente na cadeira. Só o pedido EXPLÍCITO de crédito (p_use_credit
    -- = true) é recusado quando não há saldo.
    if v_sub.id is not null and v_has_cut
       and (not v_cfg.credit_requires_cut or v_has_cut) then
      select count(*)::int into v_usados from visits
       where customer = p_customer and used_credit
         and created_at >= v_sub.cycle_start;

      if v_usados < v_sub.credits_total then
        v_used_cred := true;
      elsif p_use_credit is true then
        return jsonb_build_object('ok', false, 'error', 'sem_credito');
      end if;
    end if;

    v_kind := case when v_used_cred then 'credito' else 'avulso' end;
    v_gives := v_has_cut;   -- ponto só se teve corte
  end if;

  -- ---------- grava o atendimento ----------
  insert into visits (
    customer, booking_id, service_ids, has_cut, kind,
    price_cents, used_credit, gave_point, note, created_by
  ) values (
    p_customer, p_booking_id, p_service_ids, v_has_cut, v_kind,
    coalesce(p_price_cents, 0), v_used_cred, v_gives, p_note, auth.uid()
  ) returning * into v_visit;

  -- ---------- fidelidade ----------
  insert into loyalty_points (customer, points, lifetime)
  values (p_customer, 0, 0)
  on conflict (customer) do nothing;

  if v_gives then
    select * into v_lp from loyalty_points where customer = p_customer for update;

    if v_lp.points + 1 >= v_cfg.loyalty_target then
      -- fechou a meta: zera o contador e emite o prêmio
      update loyalty_points
         set points = 0,
             lifetime = lifetime + 1,
             updated_at = now()
       where customer = p_customer;

      insert into rewards (customer, service_id, label)
      values (
        p_customer,
        v_cfg.reward_service_id,
        coalesce((select name from services where id = v_cfg.reward_service_id), 'Corte simples')
      );
    else
      update loyalty_points
         set points = points + 1,
             lifetime = lifetime + 1,
             updated_at = now()
       where customer = p_customer;
    end if;
  end if;

  -- ---------- consome o prêmio usado ----------
  if p_use_reward is not null then
    update rewards
       set status = 'usado', used_at = now(), used_visit = v_visit.id
     where id = p_use_reward;
  end if;

  return jsonb_build_object(
    'ok', true,
    'visit', v_visit.id,
    'kind', v_kind,
    'used_credit', v_used_cred,
    'gave_point', v_gives
  );
end;
$$;

grant execute on function public.owner_checkout(uuid, text[], boolean, uuid, int, uuid, text)
  to authenticated;

create or replace function public.owner_customers(p_search text default null)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select coalesce(jsonb_agg(x order by x->>'name'), '[]'::jsonb)
  from (
    select jsonb_build_object(
      'id', p.id,
      'name', p.name,
      'wa', p.wa,
      'email', p.email,
      'created_at', p.created_at,
      'plan', (select s.plan_id from subscriptions s
                where s.customer = p.id and s.status='ativo' limit 1),
      'sub_id', (select s.id from subscriptions s
                  where s.customer = p.id and s.status in ('ativo','pendente')
                  order by (s.status='ativo') desc, s.created_at desc limit 1),
      'sub_status', (select s.status from subscriptions s
                  where s.customer = p.id and s.status in ('ativo','pendente')
                  order by (s.status='ativo') desc, s.created_at desc limit 1),
      'sub_plan_name', (select pl.name from subscriptions s
                  join plans pl on pl.id = s.plan_id
                  where s.customer = p.id and s.status='pendente'
                  order by s.created_at desc limit 1),
      'sub_price', (select pl.price_cents from subscriptions s
                  join plans pl on pl.id = s.plan_id
                  where s.customer = p.id and s.status='pendente'
                  order by s.created_at desc limit 1),
      'plan_name', (select pl.name from subscriptions s
                     join plans pl on pl.id = s.plan_id
                    where s.customer = p.id and s.status='ativo' limit 1),
      'cycle_end', (select s.cycle_end from subscriptions s
                     where s.customer = p.id and s.status='ativo' limit 1),
      'credits_left', (
        select greatest(0, s.credits_total - (
          select count(*) from visits v where v.customer = p.id
             and v.used_credit and v.created_at >= s.cycle_start))
          from subscriptions s where s.customer = p.id and s.status='ativo' limit 1),
      'points', coalesce((select points from loyalty_points where customer = p.id), 0),
      'lifetime', coalesce((select lifetime from loyalty_points where customer = p.id), 0),
      'rewards', coalesce((
        select count(*) from rewards r where r.customer = p.id and r.status='disponivel'), 0),
      'visits', (select count(*) from visits v where v.customer = p.id)
    ) as x
    from profiles p
    where public.is_owner()
      and (p_search is null or p_search = ''
           or p.name ilike '%'||p_search||'%'
           or coalesce(p.wa,'') ilike '%'||p_search||'%'
           or coalesce(p.email,'') ilike '%'||p_search||'%')
  ) t;
$$;

grant execute on function public.owner_customers(text) to authenticated;

create or replace function public.owner_customer_card(p_customer uuid)
returns jsonb
language sql stable security definer set search_path = public
as $$
  with cfg as (select * from public.club_config where id = 1),
  sub as (
    select s.*, p.name as plan_name, p.includes
      from public.subscriptions s
      join public.plans p on p.id = s.plan_id
     where s.customer = p_customer and s.status = 'ativo'
     limit 1
  ),
  usados as (
    select count(*)::int as n from public.visits v
     where v.customer = p_customer and v.used_credit
       and v.created_at >= coalesce((select cycle_start from sub), now())
  ),
  lp as (select * from public.loyalty_points where customer = p_customer)
  select case when not public.is_owner() then
           jsonb_build_object('ok', false, 'error', 'sem_permissao')
         else jsonb_build_object(
    'ok', true,
    'profile', (select jsonb_build_object('name', p.name, 'wa', p.wa, 'email', p.email)
                  from public.profiles p where p.id = p_customer),
    'plan', (select jsonb_build_object(
               'name', s.plan_name, 'includes', s.includes,
               'credits_total', s.credits_total,
               'credits_used', (select n from usados),
               'credits_left', greatest(0, s.credits_total - (select n from usados)),
               'cycle_end', s.cycle_end)
             from sub s),
    'loyalty', jsonb_build_object(
      'points', coalesce((select points from lp), 0),
      'target', (select loyalty_target from cfg),
      'lifetime', coalesce((select lifetime from lp), 0),
      'to_next', greatest(0, (select loyalty_target from cfg) - coalesce((select points from lp), 0))),
    'rewards', coalesce((
      select jsonb_agg(jsonb_build_object('id', r.id, 'label', r.label)
             order by r.earned_at desc)
        from public.rewards r
       where r.customer = p_customer and r.status = 'disponivel'), '[]'::jsonb)
  ) end;
$$;

revoke all on function public.owner_customer_card(uuid) from public, anon;

grant execute on function public.owner_customer_card(uuid) to authenticated;

revoke all on function public.owner_checkout(uuid, text[], boolean, uuid, int, uuid, text)
  from public, anon;

revoke all on function public.owner_customers(text) from public, anon;

grant execute on function public.owner_checkout(uuid, text[], boolean, uuid, int, uuid, text) to authenticated;

grant execute on function public.owner_customers(text) to authenticated;

grant execute on function public.confirm_plan_payment(uuid, int, text) to service_role;

grant usage on schema public to service_role;

grant select, insert, update, delete on all tables in schema public to service_role;

grant usage, select on all sequences in schema public to service_role;

alter default privileges in schema public
  grant select, insert, update, delete on tables to service_role;

alter default privileges in schema public
  grant usage, select on sequences to service_role;

-- fim
