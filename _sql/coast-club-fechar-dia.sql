-- =====================================================================
--  COAST CLUB · FECHAR UM DIA PELO PAINEL
--  Aplicar no SQL Editor do Supabase. Idempotente.
--
--  O dono fecha qualquer data (feriado, emergência, reforma) em 2 cliques
--  no painel. Com a data fechada:
--    · o site não oferece horário naquele dia;
--    · o servidor recusa reserva naquele dia (book_slot devolve dia_fechado);
--    · o painel mostra o dia como Fechado, com botão para reabrir.
--  Nada é apagado: os agendamentos que já existiam continuam lá.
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

-- ---------------------------------------------------------------------
-- 3. O DONO FECHA E REABRE UM DIA
-- ---------------------------------------------------------------------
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

-- ---------------------------------------------------------------------
-- 4. O SERVIDOR RECUSA RESERVA EM DIA FECHADO
--    A checagem entra no book_slot, logo depois da de domingo.
--    (a função inteira está abaixo, igual à de produção, com essa linha)
-- ---------------------------------------------------------------------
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
as $$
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

  if extract(dow from p_date) = 0 then
    return jsonb_build_object('ok', false, 'error', 'domingo_fechado');
  end if;

  -- dia fechado pelo dono (feriado, emergência): ninguém reserva
  if exists (select 1 from public.business_hours h
              where h.date = p_date and coalesce(h.closed, false)) then
    return jsonb_build_object('ok', false, 'error', 'dia_fechado');
  end if;

  v_hour := extract(hour from p_time);
  v_min  := extract(minute from p_time);
  if v_min % v_step <> 0 then
    return jsonb_build_object('ok', false, 'error', 'horario_fora_da_grade', 'slot', v_step);
  end if;

  if v_hour < v_set.open_hour or v_hour >= v_set.close_hour then
    return jsonb_build_object('ok', false, 'error', 'fora_do_horario');
  end if;
  if v_hour = v_set.lunch_hour then
    return jsonb_build_object('ok', false, 'error', 'horario_de_almoco');
  end if;

  v_end := p_time + make_interval(mins => v_dur);
  if p_time < make_time(v_set.lunch_hour, 0, 0)
     and v_end > make_time(v_set.lunch_hour, 0, 0) then
    return jsonb_build_object('ok', false, 'error', 'passa_do_almoco');
  end if;
  if v_end > make_time(v_set.close_hour, 0, 0) then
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
end $$;

grant execute on function public.book_slot(text[], date, time, text, text, text, text, text, text)
  to anon, authenticated;

-- ---------------------------------------------------------------------
-- 5. O SITE PRECISA SABER QUAIS DIAS ESTÃO FECHADOS
--    A tabela business_hours já é pública para leitura (anon), e o
--    front lê date + closed + note de lá.
-- ---------------------------------------------------------------------
-- (nada a fazer: a policy bh_read já libera select para anon)

-- =====================================================================
-- FIM
-- =====================================================================