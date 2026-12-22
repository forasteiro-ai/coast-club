-- =====================================================================
--  COAST CLUB & BARBER SHOP · BANCO COMPLETO (SUPABASE)
--  ARQUIVO ÚNICO. Cole inteiro no SQL Editor do Supabase e rode.
--
--  É IDEMPOTENTE: pode rodar quantas vezes quiser, não apaga dados.
--  Substitui todos os SQLs anteriores do projeto:
--    schema completo · migração 30 min/multisserviço · horário especial
--    fechar dia pelo painel · mensalidade e fidelidade · pagamento do
--    plano pela InfinitePay · grants do service_role
--
--  Ordem das seções (cada uma depende da anterior):
--    1. Tabelas base, RLS, RPCs de reserva, seed de serviços e cupom
--    2. Horários curtos e vários serviços (grade 30 min, exclusion)
--    3. Horário especial por data (business_hours) e day_hours()
--    4. Fechar/reabrir um dia pelo painel (owner_close_day)
--    5. book_slot: a ÚNICA versão que vale (dia especial + dia fechado)
--    6. Mensalidade, créditos, fidelidade (plans, payments, visits...)
--    7. Confirmação do pagamento do plano (confirm_plan_payment)
--    8. Grants de tabela para service_role (Edge Functions)
-- =====================================================================
-- =====================================================================
--  SEÇÃO 1 · SCHEMA BASE: tabelas, RLS, RPCs de reserva
-- =====================================================================

create extension if not exists pgcrypto;

-- ============================================================
--  FUSO HORÁRIO — leia antes de mexer
--  O Postgres do Supabase roda em UTC. Comparar (date + time)
--  com now() sem fuso faz um horário de Brasília que ainda não
--  chegou ser recusado como "já passou" (UTC está 3h à frente).
--  Por isso as comparações abaixo usam explicitamente o fuso da
--  loja via store_tz(). NÃO volte a comparar com now() direto.
-- ============================================================
create or replace function public.store_tz()
returns text language sql immutable as $$ select 'America/Sao_Paulo'::text $$;

-- ---------- donos (quem enxerga os agendamentos) ----------
create table if not exists public.owners (
  email text primary key,
  created_at timestamptz not null default now()
);

-- ---------- configurações (linha única) ----------
create table if not exists public.settings (
  id          int primary key default 1 check (id = 1),
  shop        text not null default 'Coast Club & Barber Shop',
  handle      text not null default '@coastclub_barbershop',
  owner_name  text not null default 'Igor',
  owner_whats text not null default '(11) 99560-6334',
  open_hour   int  not null default 9,
  close_hour  int  not null default 19,
  lunch_hour  int  not null default 12,
  pin         text not null default '1234',
  updated_at  timestamptz not null default now()
);

-- para bancos que já existiam antes da coluna owner_name
alter table public.settings add column if not exists owner_name text not null default 'Igor';

-- percentual do sinal cobrado para segurar o horário (0 = não cobra sinal)
alter table public.settings add column if not exists deposit_pct int not null default 100;
alter table public.settings drop constraint if exists settings_deposit_pct_chk;
alter table public.settings add constraint settings_deposit_pct_chk
  check (deposit_pct between 0 and 100);

-- passo da grade de horários, em minutos (30 em 30)
alter table public.settings add column if not exists slot_minutes int not null default 30;
alter table public.settings drop constraint if exists settings_slot_minutes_chk;
alter table public.settings add constraint settings_slot_minutes_chk
  check (slot_minutes between 15 and 60);

-- quantas reservas ATIVAS o mesmo WhatsApp pode ter (0 = sem limite)
alter table public.settings add column if not exists max_active_per_wa int not null default 1;
alter table public.settings drop constraint if exists settings_max_wa_chk;
alter table public.settings add constraint settings_max_wa_chk
  check (max_active_per_wa between 0 and 10);

-- quantos minutos um horario fica reservado esperando o pagamento
alter table public.settings add column if not exists hold_minutes int not null default 15;
alter table public.settings drop constraint if exists settings_hold_chk;
alter table public.settings add constraint settings_hold_chk
  check (hold_minutes between 5 and 120);

-- ---------- serviços ----------
create table if not exists public.services (
  id     text primary key,
  name   text not null,
  price  numeric(10,2) not null default 0 check (price >= 0),
  ico    text not null default '✂️',
  sort   int  not null default 0,
  active boolean not null default true
);

-- cada serviço tem sua duração. Sobrancelha é 15 min; o resto 30.
alter table public.services add column if not exists duration_min int not null default 30;
alter table public.services drop constraint if exists services_duration_chk;
alter table public.services add constraint services_duration_chk
  check (duration_min between 5 and 240);
update public.services set duration_min = 15 where id = 'sobrancelha';

-- ---------- cupons ----------
create table if not exists public.coupons (
  code   text primary key,
  pct    int not null check (pct between 0 and 100),
  active boolean not null default true
);

-- ---------- agendamentos ----------
create sequence if not exists public.booking_seq;

create table if not exists public.bookings (
  id           uuid primary key default gen_random_uuid(),
  code         text not null unique
               default ('CC' || to_char(now(), 'YYMM') || '-' || lpad(nextval('public.booking_seq')::text, 3, '0')),
  date         date not null,
  time         time not null,
  service_id   text not null references public.services(id),
  service_name text not null,
  base         numeric(10,2) not null,
  coupon       text,
  coupon_pct   int not null default 0,
  total        numeric(10,2) not null,
  client_name  text not null,
  client_wa    text not null,
  client_email text,
  pay_method   text not null check (pay_method in ('pix','card')),
  pay_last4    text,
  status       text not null default 'pendente' check (status in ('pendente','pago','cancelado')),
  deposit_pct  int not null default 0,
  deposit      numeric(10,2) not null default 0,
  created_at   timestamptz not null default now()
);

-- para bancos que já existiam antes do sinal
alter table public.bookings add column if not exists deposit_pct int     not null default 0;
alter table public.bookings add column if not exists deposit     numeric(10,2) not null default 0;

-- gateway de pagamento: o que o provedor precisa para conciliar
alter table public.bookings add column if not exists pay_ref    text;
alter table public.bookings add column if not exists pay_url    text;
alter table public.bookings add column if not exists paid_at    timestamptz;

-- duração da reserva e lista dos serviços escolhidos
-- (uma reserva pode ter vários: corte + barba + nevou)
alter table public.bookings add column if not exists duration_min  int    not null default 60;
alter table public.bookings add column if not exists service_ids   text[] not null default '{}';
alter table public.bookings add column if not exists service_names text;

update public.bookings set duration_min = 60 where duration_min is null or duration_min = 0;
update public.bookings set service_ids = array[service_id]
 where (service_ids is null or cardinality(service_ids) = 0) and service_id is not null;
update public.bookings set service_names = service_name
 where service_names is null and service_name is not null;

-- o coração da coisa: um horário só pode ter UM agendamento ativo.
-- Se dois clientes tentarem ao mesmo tempo, o banco recusa o segundo.
create unique index if not exists bookings_slot_uniq
  on public.bookings (date, time) where status <> 'cancelado';

create index if not exists bookings_date_idx on public.bookings (date);

-- ============================================================
--  Quem é dono?
-- ============================================================
create or replace function public.is_owner()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.owners
    where lower(email) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );
$$;

-- ============================================================
--  Um horário está realmente preso?
--  Reserva pendente com o prazo de pagamento vencido NÃO segura o horário.
--  Sem isso, quem abre o checkout e desiste trava o horário para sempre.
-- ============================================================
create or replace function public.booking_holds_slot(
  p_status       text,
  p_created_at   timestamptz,
  p_hold_minutes int,
  p_now          timestamptz default now()
) returns boolean
language sql stable
as $$
  -- recebe "agora" por parâmetro para poder ser testável e determinística
  select case
    when p_status = 'cancelado' then false
    when p_status = 'pendente'
         and p_created_at < p_now - make_interval(mins => coalesce(p_hold_minutes, 15)) then false
    else true
  end;
$$;

-- ============================================================
--  Horários ocupados (público) — só data e hora, sem dados de cliente
-- ============================================================
create or replace view public.busy_slots as
  select b.date, b.time, greatest(coalesce(b.duration_min, 60), 1) as duration_min
  from public.bookings b
  join public.settings s on s.id = 1
  where public.booking_holds_slot(b.status, b.created_at, s.hold_minutes, now())
    and b.date >= (now() at time zone public.store_tz())::date;

-- ============================================================
--  RLS
-- ============================================================
alter table public.owners   enable row level security;
alter table public.settings enable row level security;
alter table public.services enable row level security;
alter table public.coupons  enable row level security;
alter table public.bookings enable row level security;

-- owners: cada um só vê o próprio registro
drop policy if exists owners_self on public.owners;
create policy owners_self on public.owners
  for select to authenticated using (lower(email) = lower(auth.jwt() ->> 'email'));

-- settings: a tabela (que tem o PIN) só o dono lê. O cliente usa settings_public.
drop policy if exists settings_read  on public.settings;
drop policy if exists settings_write on public.settings;
create policy settings_read  on public.settings for select to authenticated
  using (public.is_owner());
create policy settings_write on public.settings for update to authenticated
  using (public.is_owner()) with check (public.is_owner());

-- services: leitura pública, escrita do dono
drop policy if exists services_read  on public.services;
drop policy if exists services_write on public.services;
create policy services_read  on public.services for select to anon, authenticated using (active);
create policy services_write on public.services for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

-- cupons: só o dono lê a tabela; o cliente usa via quote()/book_slot()
drop policy if exists coupons_owner on public.coupons;
create policy coupons_owner on public.coupons for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

-- bookings: ninguém lê direto pelo cliente. Dono lê e altera tudo.
drop policy if exists bookings_owner on public.bookings;
create policy bookings_owner on public.bookings for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

-- a view é pública
grant select on public.busy_slots to anon, authenticated;

-- Configuração pública: tudo o que o app do cliente precisa para montar a grade,
-- SEM o PIN (que é só fallback local e não deve trafegar para o cliente).
create or replace view public.settings_public as
  select id, shop, handle, owner_name, owner_whats, open_hour, close_hour, lunch_hour,
         deposit_pct, max_active_per_wa, hold_minutes, slot_minutes
  from public.settings;

grant select on public.settings_public to anon, authenticated;

-- =====================================================================
--  SEÇÃO 1b · Dados iniciais: configuração, serviços e cupom
-- =====================================================================

insert into public.settings (id) values (1) on conflict (id) do nothing;
update public.settings set owner_name = 'Igor', owner_whats = '(11) 99560-6334'
  where id = 1 and (owner_whats is null or owner_whats = '');

insert into public.services (id, name, price, ico, sort) values
  ('corte-adulto',   'Corte Adulto',        35, '✂️', 1),
  ('corte-infantil', 'Corte Infantil',      35, '🧒', 2),
  ('barba',          'Barba',               20, '🪒', 3),
  ('sobrancelha',    'Sobrancelha',         15, '👁️', 4),
  ('limpeza',        'Limpeza de Pele',     30, '🧖', 5),
  ('luzes',          'Luzes',               60, '💡', 6),
  ('nevou',          'Platinado / Nevou',   75, '🤍', 7),
  ('pezinho',        'Pézinho',             15, '🦶', 8),
  ('risquinho',      'Risquinho / Desenho', 15, '📐', 9)
on conflict (id) do nothing;

-- preços oficiais da tabela do Igor (sobrescreve a rodada anterior)
update public.services set price = 40, name = 'Corte Adulto'        where id = 'corte-adulto';
update public.services set price = 40, name = 'Corte Infantil'      where id = 'corte-infantil';
update public.services set price = 25, name = 'Barba'               where id = 'barba';
update public.services set price = 18, name = 'Sobrancelha'         where id = 'sobrancelha';
update public.services set price = 35, name = 'Limpeza de Pele'     where id = 'limpeza';
update public.services set price = 65, name = 'Luzes'               where id = 'luzes';
update public.services set price = 80, name = 'Platinado / Nevou'   where id = 'nevou';
update public.services set price = 15, name = 'Pézinho'             where id = 'pezinho';
update public.services set price = 20, name = 'Risquinho / Desenho' where id = 'risquinho';

-- o Pacote Mensal não está na tabela do Igor: sai de linha
update public.services set active = false where id = 'pacote';

insert into public.coupons (code, pct) values ('COAST10', 10)
on conflict (code) do nothing;

-- ============================================================
--  PAGAMENTO REAL (InfinitePay)
--  Nenhuma reserva nasce 'pago'. Quem confirma é o pagamento,
--  pela confirm_payment(), chamada só pelo servidor (service_role).
--  Incluído nesta versão final em 26/11/2026.
-- ============================================================

-- (book_slot de 1 serviço: substituída na seção final "HORÁRIOS CURTOS")

-- ── 2. valor a cobrar de uma reserva ───────────────────────
-- A Edge Function pergunta aqui quanto cobrar. Nunca confia no
-- valor que o navegador manda.
create or replace function public.amount_due(p_id uuid)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'ok',      true,
    'amount',  b.deposit,
    'total',   b.total,
    'status',  b.status,
    'code',    b.code,
    'service', b.service_name,
    'name',    b.client_name
  )
  from public.bookings b
  where b.id = p_id;
$$;

-- ── 3. grava o link de pagamento na reserva ────────────────
create or replace function public.set_payment_link(
  p_id  uuid,
  p_ref text,
  p_url text
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_row bookings;
begin
  update public.bookings
     set pay_ref = p_ref,
         pay_url = p_url
   where id = p_id
     and status = 'pendente'
  returning * into v_row;

  if not found then
    return jsonb_build_object('ok', false, 'error', 'nao_encontrado_ou_ja_pago');
  end if;
  return jsonb_build_object('ok', true);
end;
$$;

-- ── 4. CONFIRMA o pagamento (só o servidor chama) ──────────
-- É a única função que promove reserva para 'pago'.
-- O webhook da InfinitePay chega na Edge Function, que chama isto
-- com a chave de serviço. O anon não tem permissão.
create or replace function public.confirm_payment(
  p_id     uuid,
  p_ref    text default null,
  p_method text default null
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_row bookings;
begin
  if p_method is not null and p_method not in ('pix', 'card') then
    return jsonb_build_object('ok', false, 'error', 'metodo_invalido');
  end if;

  begin
    update public.bookings
       set status     = 'pago',
           paid_at    = now(),
           pay_ref    = coalesce(p_ref, pay_ref),
           pay_method = coalesce(p_method, pay_method)
     where id = p_id
       and status <> 'pago'
    returning * into v_row;
  exception
    when unique_violation then
      -- o prazo do link venceu e outro cliente pegou o horário
      return jsonb_build_object('ok', false, 'error', 'horario_ocupado');
  end;

  if not found then
    -- já estava pago (webhook repetido) ou não existe: responder ok
    -- para o provedor parar de reenviar
    return jsonb_build_object('ok', true, 'ja_pago', true);
  end if;

  return jsonb_build_object('ok', true, 'code', v_row.code, 'status', v_row.status);
end;
$$;

-- ── 5. libera o horário de reserva pendente vencida ────────
-- Chamável pelo webhook e por um job. Só toca em pendente velho.
create or replace function public.release_expired()
returns int
language plpgsql security definer set search_path = public
as $$
declare v_set settings; v_n int;
begin
  select * into v_set from public.settings where id = 1;
  with mortas as (
    update public.bookings
       set status = 'cancelado'
     where status = 'pendente'
       and created_at < now() - make_interval(mins => coalesce(v_set.hold_minutes, 15))
    returning 1
  )
  select count(*) into v_n from mortas;
  return v_n;
end;
$$;

-- ── 6. PERMISSÕES ──────────────────────────────────────────
-- O navegador pode criar reserva (pendente) e ver o valor a pagar.
-- NUNCA pode confirmar pagamento nem gravar link.
revoke all on function public.confirm_payment(uuid, text, text) from public, anon, authenticated;
revoke all on function public.set_payment_link(uuid, text, text) from public, anon, authenticated;
revoke all on function public.release_expired() from public, anon, authenticated;

grant execute on function public.confirm_payment(uuid, text, text) to service_role;
grant execute on function public.set_payment_link(uuid, text, text) to service_role;
grant execute on function public.release_expired() to service_role;

grant execute on function public.amount_due(uuid) to anon, authenticated;

-- ================================================================
--  HORÁRIOS CURTOS E VÁRIOS SERVIÇOS POR RESERVA
--  (incorporado em 27/11/2026 — é a ÚNICA definição de book_slot e
--   quote que vale; as versões de 1 serviço foram removidas acima)
-- ================================================================

-- ============================================================
--  Coast Club · horários de 30 min + vários serviços por reserva
--  Migração de 27/11/2026 (revisada: duração POR SERVIÇO)
--
--  REGRAS
--  · A grade de horários é de 30 em 30 minutos (settings.slot_minutes).
--  · Cada serviço tem sua própria duração (services.duration_min):
--      Sobrancelha ............. 15 min
--      todos os outros ......... 30 min
--  · O cliente escolhe VÁRIOS serviços numa reserva só. A reserva
--    ocupa a SOMA das durações:
--      Corte + Barba ........... 60 min  (1 hora)
--      Corte + Barba + Nevou ... 90 min  (1 hora e meia)
--      Só Sobrancelha .......... 15 min
--  · Um horário não pode ser vendido duas vezes. A garantia sai do
--    índice único (date,time) e passa a ser uma EXCLUSION CONSTRAINT
--    por FAIXA DE TEMPO: sem isso, marcar 09:00 com 1h e outro marcar
--    09:30 passaria pelas duas checagens e o Igor teria dois clientes
--    na mesma cadeira.
--
--  IDEMPOTENTE: pode rodar quantas vezes quiser.
-- ============================================================

-- ---------- 1. duração de cada serviço ----------
alter table public.services add column if not exists duration_min int not null default 30;
alter table public.services drop constraint if exists services_duration_chk;
alter table public.services add constraint services_duration_chk
  check (duration_min between 5 and 240);

-- Sobrancelha é o único serviço de 15 minutos (pedido do Igor).
update public.services set duration_min = 15 where id = 'sobrancelha';
update public.services set duration_min = 30
 where id <> 'sobrancelha' and (duration_min is null or duration_min <> 30);

-- ---------- 2. passo da grade ----------
alter table public.settings add column if not exists slot_minutes int not null default 30;
alter table public.settings drop constraint if exists settings_slot_minutes_chk;
alter table public.settings add constraint settings_slot_minutes_chk
  check (slot_minutes between 15 and 60);

-- ---------- 3. duração total da reserva ----------
alter table public.bookings add column if not exists duration_min int not null default 60;
alter table public.bookings add column if not exists service_ids   text[] not null default '{}';
alter table public.bookings add column if not exists service_names text;

-- reservas antigas: cada uma ocupava 1 hora
update public.bookings set duration_min = 60 where duration_min is null or duration_min = 0;

update public.bookings
   set service_ids = array[service_id]
 where (service_ids is null or cardinality(service_ids) = 0)
   and service_id is not null;

update public.bookings
   set service_names = service_name
 where service_names is null and service_name is not null;

-- ---------- 4. faixa de tempo que a reserva ocupa ----------
create or replace function public.slot_span(p_date date, p_time time, p_duration int)
returns tsrange
language sql immutable
as $$
  select tsrange(
    (p_date + p_time)::timestamp,
    (p_date + p_time)::timestamp + make_interval(mins => greatest(coalesce(p_duration, 30), 1)),
    '[)'
  );
$$;

drop index if exists public.bookings_slot_uniq;

-- ---------- 5. troca do índice único por exclusão de faixa ----------
do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'bookings_no_overlap'
      and conrelid = 'public.bookings'::regclass
  ) then
    alter table public.bookings
      add constraint bookings_no_overlap
      exclude using gist (public.slot_span(date, time, duration_min) with &&)
      where (status <> 'cancelado');
  end if;
end $$;

create index if not exists bookings_date_idx on public.bookings (date);

-- ---------- 6. cotação de VÁRIOS serviços ----------
create or replace function public.quote_multi(
  p_service_ids text[],
  p_coupon      text default null
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_ids     text[];
  v_base    numeric(10,2);
  v_dur     int;
  v_n       int;
  v_pct     int := 0;
  v_code    text := nullif(upper(trim(coalesce(p_coupon, ''))), '');
  v_dep_pct int;
  v_total   numeric(10,2);
  v_dep     numeric(10,2);
  v_names   text;
begin
  select array_agg(x order by ord)
    into v_ids
    from (select distinct on (x) x, ord
            from unnest(coalesce(p_service_ids, '{}')) with ordinality as t(x, ord)
           where x is not null and length(trim(x)) > 0
           order by x, ord) sub;

  if v_ids is null or array_length(v_ids, 1) is null then
    return jsonb_build_object('ok', false, 'error', 'nenhum_servico');
  end if;

  select sum(price), sum(duration_min), count(*), string_agg(name, ' + ' order by name)
    into v_base, v_dur, v_n, v_names
    from services
   where id = any(v_ids) and active;

  if v_n is null or v_n <> array_length(v_ids, 1) then
    return jsonb_build_object('ok', false, 'error', 'servico_indisponivel');
  end if;

  if v_code is not null then
    select pct into v_pct from coupons where code = v_code and active;
    if v_pct is null then
      v_pct := 0;
      v_code := null;
    end if;
  end if;

  v_dep_pct := (select deposit_pct from settings where id = 1);
  v_total   := round(v_base * (100 - v_pct) / 100.0, 2);
  v_dep     := round(v_total * coalesce(v_dep_pct, 0) / 100.0, 2);

  return jsonb_build_object(
    'ok',         true,
    'base',       v_base,
    'services',   v_n,
    'names',      v_names,
    'duration',   coalesce(v_dur, 30),
    'coupon',     v_code,
    'coupon_pct', v_pct,
    'off',        round(v_base * v_pct / 100.0, 2),
    'total',      v_total,
    'deposit_pct', coalesce(v_dep_pct, 0),
    'deposit',    v_dep,
    'rest',       round(v_total - v_dep, 2)
  );
end $$;

create or replace function public.quote(p_service_id text, p_coupon text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  return public.quote_multi(array[p_service_id], p_coupon);
end $$;

-- ---------- 8. permissões ----------
grant execute on function public.quote_multi(text[], text) to anon, authenticated;

-- ---------- 9. amount_due usa a lista de serviços e a duração ----------
create or replace function public.amount_due(p_id uuid)
returns jsonb
language sql stable security definer set search_path = public
as $$
  select jsonb_build_object(
    'ok',       true,
    'amount',   b.deposit,
    'total',    b.total,
    'status',   b.status,
    'code',     b.code,
    'service',  coalesce(b.service_names, b.service_name),
    'duration', b.duration_min,
    'name',     b.client_name
  )
  from public.bookings b
  where b.id = p_id;
$$;

-- ---------- 10. busy_slots informa a DURAÇÃO ocupada ----------
create or replace view public.busy_slots as
  select b.date, b.time, greatest(coalesce(b.duration_min, 60), 1) as duration_min
  from public.bookings b
  join public.settings s on s.id = 1
  where public.booking_holds_slot(b.status, b.created_at, s.hold_minutes, now())
    and b.date >= (now() at time zone public.store_tz())::date;

grant select on public.busy_slots to anon, authenticated;

-- ---------- 11. settings_public expõe o passo da grade ----------
create or replace view public.settings_public as
  select id, shop, handle, owner_name, owner_whats, open_hour, close_hour, lunch_hour,
         deposit_pct, max_active_per_wa, hold_minutes, slot_minutes
  from public.settings;

grant select on public.settings_public to anon, authenticated;


-- =====================================================================
--  SEÇÃO 3 · HORÁRIO ESPECIAL POR DATA (ex.: Natal abre 7h)
-- =====================================================================

-- ---------- 1. Tabela de exceções ----------
create table if not exists public.business_hours (
  date        date primary key,
  open_hour   int  not null check (open_hour between 0 and 23),
  close_hour  int  not null check (close_hour between 1 and 24),
  lunch_hour  int      null check (lunch_hour between 0 and 23),
  note        text,
  created_at  timestamptz not null default now()
);

comment on table public.business_hours is
  'Horário especial para UMA data. Sobrepõe settings.open_hour/close_hour/lunch_hour naquele dia.';

-- (RLS e policies de business_hours ficam na SEÇÃO 4)
drop policy if exists business_hours_owner  on public.business_hours;
drop policy if exists business_hours_public on public.business_hours;

-- ---------- Função que resolve o horário de um dia ----------
-- Se existe exceção para a data, ela manda. Senão, vale settings.
create or replace function public.day_hours(p_date date)
returns table(open_hour int, close_hour int, lunch_hour int, is_special boolean)
language sql stable security definer set search_path = public
as $$
  select b.open_hour, b.close_hour, b.lunch_hour, true
    from public.business_hours b
   where b.date = p_date
  union all
  select s.open_hour, s.close_hour, s.lunch_hour, false
    from public.settings s
   where s.id = 1
     and not exists (select 1 from public.business_hours b where b.date = p_date)
  limit 1
$$;

grant execute on function public.day_hours(date) to anon, authenticated;

-- ---------- 4. Colocar os horários de 21 a 24/12 ----------
-- 20/12/2026 é DOMINGO e ficou FORA de propósito: fecha como todo domingo.
-- 25/12 também não entra: volta ao horário normal.
insert into public.business_hours (date, open_hour, close_hour, lunch_hour, note)
values
  ('2026-12-21', 7, 19, 12, 'Natal'),
  ('2026-12-22', 7, 19, 12, 'Natal'),
  ('2026-12-23', 7, 19, 12, 'Natal'),
  ('2026-12-24', 7, 19, 12, 'Véspera de Natal')
on conflict (date) do update
  set open_hour = excluded.open_hour,
      close_hour = excluded.close_hour,
      lunch_hour = excluded.lunch_hour,
      note = excluded.note;

-- Se o dia 20 chegou a ser cadastrado antes, remove
delete from public.business_hours where date = '2026-12-20';

-- Conferência: mostra os dias especiais cadastrados
-- select date, open_hour, close_hour, lunch_hour, note from public.business_hours order by date;


-- =====================================================================
--  SEÇÃO 4 · FECHAR / REABRIR UM DIA PELO PAINEL
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. COLUNA "closed" NA TABELA DE HORÁRIOS ESPECIAIS
--    Hoje a tabela guarda open_hour/close_hour (ex.: 7h no Natal).
--    Com closed=true ela passa a significar "esse dia não abre".
-- ---------------------------------------------------------------------
alter table public.business_hours add column if not exists closed boolean not null default false;
alter table public.business_hours add column if not exists note text;

-- fecha o Natal como teste (25/12/2026). Só insere se ainda não existir.
-- usa as horas que já estão em settings (não número fixo), e se a data já
-- tinha horário especial preserva o horário dela
insert into public.business_hours (date, open_hour, close_hour, lunch_hour, note, closed)
select '2026-12-25', s.open_hour, s.close_hour, s.lunch_hour, 'Natal', true
  from public.settings s where s.id = 1
on conflict (date) do update
   set closed = true,
       note = coalesce(business_hours.note, excluded.note);

-- ---------------------------------------------------------------------
-- 2. RLS: o dono pode escrever; todo mundo lê
-- ---------------------------------------------------------------------
alter table public.business_hours enable row level security;

drop policy if exists bh_read on public.business_hours;
create policy bh_read on public.business_hours for select to anon, authenticated
  using (true);

drop policy if exists bh_write on public.business_hours;
create policy bh_write on public.business_hours for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

grant select on public.business_hours to anon, authenticated;
grant insert, update, delete on public.business_hours to authenticated;

create or replace function public.owner_close_day(p_date date, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_owner() then
    return jsonb_build_object('ok', false, 'error', 'sem_permissao');
  end if;
  if p_date is null then
    return jsonb_build_object('ok', false, 'error', 'data_invalida');
  end if;

  insert into public.business_hours (date, open_hour, close_hour, lunch_hour, note, closed)
  values (p_date, 9, 19, 12, nullif(trim(coalesce(p_note, '')), ''), true)
  on conflict (date) do update
     set closed = true,
         note = coalesce(nullif(trim(coalesce(p_note, '')), ''), business_hours.note);

  return jsonb_build_object('ok', true, 'date', p_date, 'closed', true);
end;
$$;

create or replace function public.owner_reopen_day(p_date date)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v_n int;
begin
  if not public.is_owner() then
    return jsonb_build_object('ok', false, 'error', 'sem_permissao');
  end if;
  -- se o dia tinha horário especial (7h no Natal), só reabre: mantém a hora
  update public.business_hours set closed = false where date = p_date;
  get diagnostics v_n = row_count;
  if v_n = 0 then
    -- não existia linha: o dia volta ao horário normal da semana
    delete from public.business_hours where date = p_date;
  end if;
  return jsonb_build_object('ok', true, 'date', p_date, 'closed', false);
end;
$$;

revoke all on function public.owner_close_day(date, text) from public, anon;
revoke all on function public.owner_reopen_day(date) from public, anon;
grant execute on function public.owner_close_day(date, text) to authenticated;
grant execute on function public.owner_reopen_day(date) to authenticated;

-- =====================================================================
--  SEÇÃO 5 · book_slot (versão única: horário especial + dia fechado)
-- =====================================================================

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

-- =====================================================================
--  SEÇÃO 6 · MENSALIDADE, CRÉDITOS E FIDELIDADE
-- =====================================================================

-- ---------------------------------------------------------------------
-- 1. QUEM É O DONO AGORA É POR ID DE USUÁRIO, NÃO POR E-MAIL
--    O is_owner() atual compara e-mail do JWT. Com cadastro público de
--    cliente, alguém poderia se cadastrar com o e-mail do dono e herdar
--    o painel. Aqui o vínculo passa a ser o uuid do usuário.
-- ---------------------------------------------------------------------
alter table public.owners add column if not exists user_id uuid;

create unique index if not exists owners_user_id_uniq
  on public.owners (user_id) where user_id is not null;

-- preenche o user_id a partir do e-mail, para a conta que já existe
update public.owners o
   set user_id = u.id
  from auth.users u
 where o.user_id is null
   and lower(u.email) = lower(o.email);

-- is_owner: por user_id quando houver, com o e-mail como reserva
-- (a reserva mantém o painel funcionando enquanto o backfill não roda)
create or replace function public.is_owner()
returns boolean
language sql stable security definer set search_path = public
as $$
  select exists (
    select 1 from public.owners o
     where (o.user_id is not null and o.user_id = auth.uid())
        or (o.user_id is null
            and lower(o.email) = lower(coalesce(auth.jwt() ->> 'email', '')))
  );
$$;

-- ---------------------------------------------------------------------
-- 2. CONFIGURAÇÃO COMERCIAL (linha única, editável no painel)
--    Todo número que o dono pode querer mudar vive aqui.
-- ---------------------------------------------------------------------
create table if not exists public.club_config (
  id                  int primary key default 1 check (id = 1),
  cycle_days          int not null default 30,      -- duração do ciclo do plano
  credits_per_cycle   int not null default 4,       -- créditos por ciclo
  loyalty_target      int not null default 10,      -- pontos para ganhar o prêmio
  credit_requires_cut boolean not null default true,-- crédito exige corte no atendimento
  reward_service_id   text references public.services(id) on delete set null,
  grace_days          int not null default 0,       -- dias de tolerância após o vencimento
  updated_at          timestamptz not null default now()
);

insert into public.club_config (id) values (1) on conflict (id) do nothing;

-- o prêmio padrão é o corte adulto, se ele existir
update public.club_config
   set reward_service_id = 'corte-adulto'
 where id = 1 and reward_service_id is null
   and exists (select 1 from public.services where id = 'corte-adulto');

-- quais serviços contam como "corte" (os que validam o crédito)
-- Um serviço pode ser marcado como corte direto na tabela services.
alter table public.services add column if not exists is_cut boolean not null default false;

update public.services set is_cut = true
 where id in ('corte-adulto', 'corte-infantil') and is_cut = false;

alter table public.club_config drop constraint if exists club_config_chk;
alter table public.club_config add constraint club_config_chk check (
      cycle_days between 1 and 365
  and credits_per_cycle between 1 and 60
  and loyalty_target between 2 and 100
  and grace_days between 0 and 90
);

alter table public.club_config enable row level security;

drop policy if exists club_config_read on public.club_config;
create policy club_config_read on public.club_config for select to anon, authenticated
  using (true);

drop policy if exists club_config_write on public.club_config;
create policy club_config_write on public.club_config for update to authenticated
  using (public.is_owner()) with check (public.is_owner());

grant select on public.club_config to anon, authenticated;
grant update on public.club_config to authenticated;

-- ---------------------------------------------------------------------
-- 3. CATÁLOGO DE PLANOS (editável no painel)
-- ---------------------------------------------------------------------
create table if not exists public.plans (
  id           text primary key,
  name         text not null,
  price_cents  int  not null check (price_cents > 0),
  credits      int  not null default 4 check (credits > 0),
  includes     text,                    -- descrição do que está incluído
  active       boolean not null default true,
  sort         int not null default 0,
  created_at   timestamptz not null default now()
);

insert into public.plans (id, name, price_cents, credits, includes, sort) values
  ('corte',     'Plano Corte',                  13000, 4, 'Corte',                          1),
  ('corte-barba','Plano Corte + Barba',         21000, 4, 'Corte + Barba',                  2),
  ('completo',  'Plano Corte + Barba + Sobrancelha', 26000, 4,
                'Corte + Barba + Sobrancelha',                            3)
on conflict (id) do nothing;

alter table public.plans enable row level security;

drop policy if exists plans_read on public.plans;
create policy plans_read on public.plans for select to anon, authenticated
  using (active or public.is_owner());

drop policy if exists plans_write on public.plans;
create policy plans_write on public.plans for all to authenticated
  using (public.is_owner()) with check (public.is_owner());

grant select on public.plans to anon, authenticated;
grant insert, update, delete on public.plans to authenticated;

-- ---------------------------------------------------------------------
-- 4. PERFIL DO CLIENTE (1 por usuário do Auth)
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id         uuid primary key references auth.users(id) on delete cascade,
  name       text not null default '',
  wa         text,
  email      text,
  notes      text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create unique index if not exists profiles_wa_uniq
  on public.profiles (regexp_replace(coalesce(wa,''), '\D', '', 'g'))
  where wa is not null and wa <> '';

alter table public.profiles enable row level security;

drop policy if exists profiles_self_read on public.profiles;
create policy profiles_self_read on public.profiles for select to authenticated
  using (id = auth.uid() or public.is_owner());

drop policy if exists profiles_self_write on public.profiles;
create policy profiles_self_write on public.profiles for update to authenticated
  using (id = auth.uid() or public.is_owner())
  with check (id = auth.uid() or public.is_owner());

grant select, update on public.profiles to authenticated;

-- cria o perfil automaticamente no cadastro
create or replace function public.handle_new_user()
returns trigger
language plpgsql security definer set search_path = public
as $$
begin
  insert into public.profiles (id, name, wa, email)
  values (
    new.id,
    coalesce(new.raw_user_meta_data ->> 'name', ''),
    new.raw_user_meta_data ->> 'wa',
    new.email
  )
  on conflict (id) do nothing;
  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------
-- 5. ASSINATURAS (mensalidade)
-- ---------------------------------------------------------------------
create table if not exists public.subscriptions (
  id           uuid primary key default gen_random_uuid(),
  customer     uuid not null references public.profiles(id) on delete cascade,
  plan_id      text not null references public.plans(id),
  status       text not null default 'pendente'
               check (status in ('pendente','ativo','expirado','cancelado')),
  cycle_start  timestamptz,
  cycle_end    timestamptz,
  credits_total int not null default 0,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now()
);

create index if not exists subscriptions_customer_idx
  on public.subscriptions (customer, status);

-- só pode existir UMA assinatura ativa por cliente
create unique index if not exists subscriptions_one_active
  on public.subscriptions (customer) where status = 'ativo';

alter table public.subscriptions enable row level security;

drop policy if exists subs_self_read on public.subscriptions;
create policy subs_self_read on public.subscriptions for select to authenticated
  using (customer = auth.uid() or public.is_owner());

grant select on public.subscriptions to authenticated;

-- ---------------------------------------------------------------------
-- 6. PAGAMENTOS (InfinitePay)
-- ---------------------------------------------------------------------
create table if not exists public.payments (
  id          uuid primary key default gen_random_uuid(),
  customer    uuid not null references public.profiles(id) on delete cascade,
  subscription uuid references public.subscriptions(id) on delete set null,
  plan_id     text references public.plans(id),
  amount_cents int not null,
  order_nsu   text unique,
  checkout_url text,
  status      text not null default 'pendente'
              check (status in ('pendente','pago','cancelado','reembolsado')),
  paid_at     timestamptz,
  raw         jsonb,
  created_at  timestamptz not null default now()
);

create index if not exists payments_customer_idx on public.payments (customer, created_at desc);

alter table public.payments enable row level security;

drop policy if exists payments_self_read on public.payments;
create policy payments_self_read on public.payments for select to authenticated
  using (customer = auth.uid() or public.is_owner());

grant select on public.payments to authenticated;

-- ---------------------------------------------------------------------
-- 7. ATENDIMENTOS (o livro-razão de tudo)
--    É a ÚNICA fonte de verdade de crédito e de ponto.
-- ---------------------------------------------------------------------
create table if not exists public.visits (
  id          uuid primary key default gen_random_uuid(),
  customer    uuid references public.profiles(id) on delete set null,
  booking_id  uuid references public.bookings(id) on delete set null,
  service_ids text[] not null default '{}',
  has_cut     boolean not null default false,
  kind        text not null check (kind in ('credito','avulso','premio')),
  price_cents int not null default 0,     -- quanto o cliente pagou na hora (avulso)
  used_credit boolean not null default false,
  gave_point  boolean not null default false,
  note        text,
  created_by  uuid,                        -- quem deu baixa (dono)
  created_at  timestamptz not null default now()
);

create index if not exists visits_customer_idx on public.visits (customer, created_at desc);

alter table public.visits enable row level security;

drop policy if exists visits_read on public.visits;
create policy visits_read on public.visits for select to authenticated
  using (customer = auth.uid() or public.is_owner());

grant select on public.visits to authenticated;

-- ---------------------------------------------------------------------
-- 8. FIDELIDADE (contador corrente + histórico de prêmios)
--    loyalty_points guarda o contador de 0 a (target-1).
--    rewards guarda cada prêmio ganho e se já foi usado.
-- ---------------------------------------------------------------------
create table if not exists public.loyalty_points (
  customer   uuid primary key references public.profiles(id) on delete cascade,
  points     int not null default 0 check (points >= 0),
  lifetime   int not null default 0,       -- total histórico, nunca zera
  updated_at timestamptz not null default now()
);

alter table public.loyalty_points enable row level security;

drop policy if exists loyalty_self_read on public.loyalty_points;
create policy loyalty_self_read on public.loyalty_points for select to authenticated
  using (customer = auth.uid() or public.is_owner());

grant select on public.loyalty_points to authenticated;

create table if not exists public.rewards (
  id          uuid primary key default gen_random_uuid(),
  customer    uuid not null references public.profiles(id) on delete cascade,
  service_id  text references public.services(id) on delete set null,
  label       text not null default 'Corte simples',
  status      text not null default 'disponivel'
              check (status in ('disponivel','usado','cancelado')),
  earned_at   timestamptz not null default now(),
  used_at     timestamptz,
  used_visit  uuid references public.visits(id) on delete set null
);

create index if not exists rewards_customer_idx
  on public.rewards (customer, status);

alter table public.rewards enable row level security;

drop policy if exists rewards_self_read on public.rewards;
create policy rewards_self_read on public.rewards for select to authenticated
  using (customer = auth.uid() or public.is_owner());

grant select on public.rewards to authenticated;

-- ---------------------------------------------------------------------
-- 9. CARTAO DO CLIENTE: tudo o que a área do cliente mostra, numa RPC
--    Devolve plano, créditos, vencimento, pontos e prêmios.
-- ---------------------------------------------------------------------
create or replace function public.my_card()
returns jsonb
language sql stable security definer set search_path = public
as $$
  with cfg as (select * from public.club_config where id = 1),
  sub as (
    select s.*, p.name as plan_name, p.includes
      from public.subscriptions s
      join public.plans p on p.id = s.plan_id
     where s.customer = auth.uid() and s.status = 'ativo'
     limit 1
  ),
  usados as (
    select count(*)::int as n
      from public.visits v
     where v.customer = auth.uid()
       and v.used_credit
       and v.created_at >= coalesce((select cycle_start from sub), now())
  ),
  lp as (select * from public.loyalty_points where customer = auth.uid())
  select jsonb_build_object(
    'profile', (
      select jsonb_build_object('name', p.name, 'wa', p.wa, 'email', p.email)
        from public.profiles p where p.id = auth.uid()
    ),
    'plan', (
      select jsonb_build_object(
        'name', s.plan_name, 'includes', s.includes,
        'status', s.status,
        'cycle_start', s.cycle_start,
        'cycle_end', s.cycle_end,
        'days_left', greatest(0, ceil(extract(epoch from (s.cycle_end - now()))/86400))::int,
        'credits_total', s.credits_total,
        'credits_used', (select n from usados),
        'credits_left', greatest(0, s.credits_total - (select n from usados))
      ) from sub s
    ),
    'loyalty', jsonb_build_object(
      'points', coalesce((select points from lp), 0),
      'target', (select loyalty_target from cfg),
      'lifetime', coalesce((select lifetime from lp), 0),
      'to_next', greatest(0, (select loyalty_target from cfg) - coalesce((select points from lp), 0))
    ),
    'rewards', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id', r.id, 'label', r.label, 'service_id', r.service_id,
               'earned_at', r.earned_at)
             order by r.earned_at desc)
        from public.rewards r
       where r.customer = auth.uid() and r.status = 'disponivel'
    ), '[]'::jsonb),
    'history', coalesce((
      select jsonb_agg(jsonb_build_object(
               'at', v.created_at, 'kind', v.kind,
               'services', v.service_ids, 'used_credit', v.used_credit,
               'gave_point', v.gave_point)
             order by v.created_at desc)
        from (select * from public.visits
               where customer = auth.uid()
               order by created_at desc limit 20) v
    ), '[]'::jsonb)
  );
$$;

grant execute on function public.my_card() to authenticated;

-- ---------------------------------------------------------------------
-- 10. O CLIENTE PEDE O PLANO (cria assinatura pendente + cobrança)
--     O plano NÃO fica ativo aqui. Só ativa quando o pagamento confirma.
-- ---------------------------------------------------------------------
create or replace function public.request_plan(p_plan_id text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_plan plans;
  v_sub  subscriptions;
  v_pay  payments;
begin
  if auth.uid() is null then
    return jsonb_build_object('ok', false, 'error', 'nao_autenticado');
  end if;

  select * into v_plan from plans where id = p_plan_id and active;
  if not found then
    return jsonb_build_object('ok', false, 'error', 'plano_inexistente');
  end if;

  -- já tem plano ativo? não deixa assinar de novo por cima
  if exists (select 1 from subscriptions where customer = auth.uid() and status = 'ativo') then
    return jsonb_build_object('ok', false, 'error', 'ja_tem_plano_ativo');
  end if;

  -- reaproveita uma pendente do mesmo plano, se houver
  select * into v_sub from subscriptions
   where customer = auth.uid() and status = 'pendente' and plan_id = p_plan_id
   order by created_at desc limit 1;

  if not found then
    insert into subscriptions (customer, plan_id, status, credits_total)
    values (auth.uid(), p_plan_id, 'pendente', v_plan.credits)
    returning * into v_sub;
  end if;

  insert into payments (customer, subscription, plan_id, amount_cents, status)
  values (auth.uid(), v_sub.id, p_plan_id, v_plan.price_cents, 'pendente')
  returning * into v_pay;

  return jsonb_build_object(
    'ok', true,
    'subscription', v_sub.id,
    'payment', v_pay.id,
    'amount_cents', v_plan.price_cents,
    'plan_name', v_plan.name
  );
end;
$$;

grant execute on function public.request_plan(text) to authenticated;

-- ---------------------------------------------------------------------
-- 11. CONFIRMA O PAGAMENTO E ATIVA O CICLO
--     Chamada pela Edge Function (chave de serviço) e pelo dono no painel.
--     NUNCA pelo cliente.
-- ---------------------------------------------------------------------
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

-- o cliente NÃO executa isso; só o dono (checado dentro) e o serviço
create or replace function public.owner_activate_plan(p_subscription uuid, p_payment uuid default null)
returns jsonb
language plpgsql security definer set search_path = public
as $$
begin
  if not public.is_owner() then
    return jsonb_build_object('ok', false, 'error', 'sem_permissao');
  end if;
  return public.activate_plan(p_subscription, p_payment, null);
end;
$$;

grant execute on function public.owner_activate_plan(uuid, uuid) to authenticated;
-- activate_plan é INTERNA: só owner_activate_plan e a Edge Function chamam
revoke all on function public.activate_plan(uuid, uuid, int) from public;
revoke all on function public.activate_plan(uuid, uuid, int) from anon, authenticated;
revoke all on function public.handle_new_user() from public, anon, authenticated;

-- ---------------------------------------------------------------------
-- 12. DAR BAIXA NO ATENDIMENTO — o coração do sistema
--     É isto que (a) desconta crédito, (b) soma ponto, (c) entrega prêmio
--     e (d) consome um prêmio. Só o dono executa.
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 13. O DONO VÊ A LISTA DE CLIENTES COM TUDO
-- ---------------------------------------------------------------------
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


-- ---------------------------------------------------------------------
-- 13b. O DONO VE O CARTAO DE UM CLIENTE ESPECIFICO
--      Usado na tela de dar baixa: mostra créditos e prêmios daquele
--      cliente antes de confirmar o atendimento.
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 14. EXPIRAÇÃO AUTOMÁTICA DO CICLO
--     Não apaga nada: só marca 'expirado' quando o ciclo venceu.
--     Agende no painel do Supabase (Cron) ou rode manualmente.
-- ---------------------------------------------------------------------
create or replace function public.expire_plans()
returns int
language plpgsql security definer set search_path = public
as $$
declare
  v_cfg club_config;
  v_n int;
begin
  select * into v_cfg from club_config where id = 1;
  with vencidos as (
    update subscriptions
       set status = 'expirado', updated_at = now()
     where status = 'ativo'
       and cycle_end + make_interval(days => coalesce(v_cfg.grace_days,0)) < now()
    returning 1
  )
  select count(*) into v_n from vencidos;
  return v_n;
end;
$$;

grant execute on function public.expire_plans() to authenticated;

-- =====================================================================
--  SEÇÃO 7 · PAGAMENTO DO PLANO PELA INFINITEPAY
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
--  SEÇÃO 8 · GRANTS DE TABELA PARA service_role
-- =====================================================================

grant usage on schema public to service_role;

-- todas as tabelas que já existem
grant select, insert, update, delete on all tables in schema public to service_role;

-- sequências (ids, contadores) para quem escreve
grant usage, select on all sequences in schema public to service_role;

-- e as tabelas que forem criadas depois
alter default privileges in schema public
  grant select, insert, update, delete on tables to service_role;
alter default privileges in schema public
  grant usage, select on sequences to service_role;

-- =====================================================================
-- FIM
-- =====================================================================
