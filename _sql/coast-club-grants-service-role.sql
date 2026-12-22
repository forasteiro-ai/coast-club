-- =====================================================================
--  COAST CLUB · GRANTS DE TABELA PARA service_role
--  Aplicar no SQL Editor do Supabase. Idempotente.
--
--  Sintoma: a Edge Function plan-create responde
--    {"ok":false,"error":"erro_interno","detalhe":"permission denied for table payments"}
--  mesmo usando a chave secreta (SUPABASE_SECRET_KEYS['default']).
--
--  Motivo: neste projeto os grants de tabela do schema public foram
--  dados explicitamente (tabela por tabela) para anon/authenticated,
--  e o service_role ficou de fora. O Postgres checa o GRANT antes do
--  RLS: sem o grant, nem a chave secreta lê a tabela. As RPCs
--  (confirm_payment, activate_plan, ...) funcionam porque têm
--  "grant execute ... to service_role" e são security definer.
--
--  Isto NÃO abre nada para o site: anon e authenticated continuam como
--  estão. O service_role só é usado dentro das Edge Functions.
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
