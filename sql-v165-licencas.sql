-- PsicoEscala v165 — migracao do esquema REAL de public.licencas
-- NAO EXECUTADO. Preparado para revisao e execucao consciente.
--
-- Esquema real confirmado (antes desta migracao):
--   id, email, chave, plano (default 'trial'), status (default 'ativa'),
--   criado_em, expira_em, ultimo_acesso, dispositivo_id, nome, notas,
--   atualizado_em, ultimo_erro, ultimo_erro_em, versao_app
-- NAO existem: situacao, vence_em, codigo_hash, ativado_em,
-- convite_vence_em, ativacao_pendente, ultimo_estado,
-- ultimo_estado_em nem colunas plano_*.
--
-- Esta migracao NAO apaga nem renomeia coluna real. Ela:
--  1) cria as colunas que o convite v160 e os planos v165 usam;
--  2) deriva codigo_hash de chave, vence_em de expira_em e
--     situacao de status/plano, sem reabrir prazo de ninguem:
--     convite antigo NAO ganha janela de 30 dias nem teste novo
--     (ativacao_pendente nasce false; so convite novo, criado pelo
--     app ja com ativacao_pendente=true, tem janela separada e
--     teste de 7 dias a partir da ativacao);
--  3) normaliza plano 'trial' -> 'teste' (mensal/anual ficam;
--     valor desconhecido vira null, sem inventar plano pago);
--  4) mantem as colunas reais sincronizadas por trigger
--     (status<->situacao, expira_em<->vence_em, chave->codigo_hash),
--     para codigo antigo e novo enxergarem o mesmo vencimento;
--  5) recria consultar_licenca / ativar_licenca160 /
--     registrar_evento_convite160 com o retorno do v160 acrescido
--     dos campos de plano v165 (superset: nao quebra o convite).
-- Pagamento manual por Pix, sem cobranca automatica:
-- cobranca_automatica e sempre false. Nenhuma chave Pix aqui.
-- Uma unica transacao: ou entra tudo, ou nao entra nada.
begin;

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

-- 1) Colunas do convite v160 + planos v165 (plano ja existe).
alter table public.licencas
  add column if not exists codigo_hash text,
  add column if not exists situacao text,
  add column if not exists vence_em timestamptz,
  add column if not exists ativado_em timestamptz,
  add column if not exists convite_vence_em timestamptz,
  add column if not exists ativacao_pendente boolean not null default false,
  add column if not exists ultimo_estado text,
  add column if not exists ultimo_estado_em timestamptz,
  add column if not exists plano_preco numeric(10,2),
  add column if not exists plano_parcelas integer,
  add column if not exists plano_parcela_valor numeric(10,2),
  add column if not exists plano_parcelas_pagas integer not null default 0,
  add column if not exists plano_inicio timestamptz,
  add column if not exists plano_parcelas_detalhe jsonb,
  add column if not exists cobranca_automatica boolean not null default false;

-- 2) Backfill a partir das colunas reais, sem reabrir prazo.
update public.licencas l
set
  codigo_hash = coalesce(l.codigo_hash,
    case when nullif(trim(coalesce(l.chave, '')), '') is not null
      then encode(extensions.digest(
        regexp_replace(upper(l.chave), '\s+', '', 'g'), 'sha256'), 'hex')
    end),
  vence_em = coalesce(l.vence_em, l.expira_em),
  plano = case lower(trim(coalesce(l.plano, '')))
    when 'trial' then 'teste'
    when 'teste' then 'teste'
    when 'free' then 'teste'
    when 'mensal' then 'mensal'
    when 'monthly' then 'mensal'
    when 'anual' then 'anual'
    when 'annual' then 'anual'
    else null
  end,
  situacao = coalesce(l.situacao,
    case
      when lower(trim(coalesce(l.status, '')))
           in ('cancelada', 'cancelado', 'inativa', 'inativo', 'suspensa', 'suspenso')
        then 'cancelado'
      when lower(trim(coalesce(l.plano, ''))) in ('trial', 'teste', 'free')
        then 'teste'
      else 'ativo'
    end),
  -- Ativo legado: ativacao na criacao so para impedir reinicio.
  -- Teste legado: ativado_em nulo e pendencia false (sem prazo novo).
  ativado_em = case
    when coalesce(l.situacao,
           case when lower(trim(coalesce(l.plano, '')))
                     in ('trial', 'teste', 'free') then 'teste' else 'ativo' end)
         = 'ativo'
      then coalesce(l.ativado_em, l.criado_em)
    else l.ativado_em
  end,
  convite_vence_em = coalesce(l.convite_vence_em, l.vence_em, l.expira_em),
  ativacao_pendente = case
    when l.ativacao_pendente is true
     and coalesce(l.situacao, 'teste') = 'teste'
     and l.ativado_em is null
     and l.convite_vence_em is not null
     and l.convite_vence_em > l.criado_em
    then true
    else false
  end;

-- Precos canonicos so onde o plano ja e conhecido; nao inventa
-- mensal/anual para quem estava em trial.
update public.licencas
set plano_preco = coalesce(plano_preco, 0),
    plano_parcelas = coalesce(plano_parcelas, 0),
    plano_parcela_valor = coalesce(plano_parcela_valor, 0)
where plano = 'teste';
update public.licencas
set plano_preco = coalesce(plano_preco, 74.90),
    plano_parcelas = coalesce(plano_parcelas, 1),
    plano_parcela_valor = coalesce(plano_parcela_valor, 74.90)
where plano = 'mensal';
update public.licencas
set plano_preco = coalesce(plano_preco, 720),
    plano_parcelas = coalesce(plano_parcelas, 12),
    plano_parcela_valor = coalesce(plano_parcela_valor, 60)
where plano = 'anual';

-- Default novo do plano; status continua com default 'ativa'.
alter table public.licencas alter column plano set default 'teste';

-- 3) Constraints (depois da normalizacao).
alter table public.licencas
  drop constraint if exists licencas_situacao_v165_check;
alter table public.licencas
  add constraint licencas_situacao_v165_check
  check (situacao is null or situacao in ('teste', 'ativo', 'cancelado'));

alter table public.licencas
  drop constraint if exists licencas_plano_v165_check;
alter table public.licencas
  add constraint licencas_plano_v165_check
  check (plano is null or plano in ('teste', 'mensal', 'anual'));

alter table public.licencas
  drop constraint if exists licencas_plano_preco_v165_check;
alter table public.licencas
  add constraint licencas_plano_preco_v165_check
  check (
    (plano is null)
    or (plano = 'teste'  and plano_preco = 0     and plano_parcelas = 0)
    or (plano = 'mensal' and plano_preco = 74.90 and plano_parcelas = 1
        and plano_parcela_valor = 74.90)
    or (plano = 'anual'  and plano_preco = 720   and plano_parcelas = 12
        and plano_parcela_valor = 60)
  );

alter table public.licencas
  drop constraint if exists licencas_plano_pagas_v165_check;
alter table public.licencas
  add constraint licencas_plano_pagas_v165_check
  check (plano_parcelas_pagas between 0 and 12);

alter table public.licencas
  drop constraint if exists licencas_sem_cobranca_automatica_v165_check;
alter table public.licencas
  add constraint licencas_sem_cobranca_automatica_v165_check
  check (cobranca_automatica is false);

alter table public.licencas
  drop constraint if exists licencas_ultimo_estado_v160_check;
alter table public.licencas
  add constraint licencas_ultimo_estado_v160_check
  check (
    ultimo_estado is null
    or ultimo_estado in (
      'gerado', 'aberto', 'codigo_reconhecido', 'termo_aceito',
      'login_criado', 'email_confirmado', 'painel_aberto'
    )
  );

alter table public.licencas
  drop constraint if exists licencas_ultimo_erro_v160_check;
alter table public.licencas
  add constraint licencas_ultimo_erro_v160_check
  check (ultimo_erro is null or ultimo_erro ~ '^CONV-[0-9]{2}$');

alter table public.licencas
  drop constraint if exists licencas_ativacao_pendente_v160_check;
alter table public.licencas
  add constraint licencas_ativacao_pendente_v160_check
  check (
    ativacao_pendente is false
    or (
      situacao = 'teste'
      and ativado_em is null
      and convite_vence_em is not null
    )
  );

create index if not exists licencas_codigo_hash_v165_idx
  on public.licencas (codigo_hash)
  where codigo_hash is not null;

-- 4) Sincronia real <-> v160/v165 + limpar pendencia.
-- Quem grava situacao/vence_em (app novo) atualiza status/expira_em;
-- quem grava so status/expira_em/chave/plano trial (legado) deriva
-- situacao/vence_em/codigo_hash/plano teste. Cancelar ou ativar
-- limpa ativacao_pendente no banco, como no v160.
create or replace function public.licencas_sincronizar165()
returns trigger
language plpgsql
set search_path = public, extensions, pg_temp
as $$
begin
  if new.plano is not null then
    new.plano := case lower(trim(new.plano))
      when 'trial' then 'teste'
      when 'free' then 'teste'
      when 'monthly' then 'mensal'
      when 'annual' then 'anual'
      else lower(trim(new.plano))
    end;
  end if;

  if tg_op = 'INSERT' then
    if new.situacao is null then
      new.situacao := case
        when lower(trim(coalesce(new.status, '')))
             in ('cancelada', 'cancelado', 'inativa', 'inativo', 'suspensa', 'suspenso')
          then 'cancelado'
        when coalesce(new.plano, 'teste') = 'teste' then 'teste'
        else 'ativo'
      end;
    end if;
    new.vence_em := coalesce(new.vence_em, new.expira_em);
  else
    if new.situacao is not distinct from old.situacao
       and new.status is distinct from old.status then
      new.situacao := case
        when lower(trim(coalesce(new.status, '')))
             in ('cancelada', 'cancelado', 'inativa', 'inativo', 'suspensa', 'suspenso')
          then 'cancelado'
        when coalesce(new.plano, 'teste') = 'teste' then 'teste'
        else 'ativo'
      end;
    end if;
    if new.vence_em is not distinct from old.vence_em
       and new.expira_em is distinct from old.expira_em then
      new.vence_em := new.expira_em;
    end if;
  end if;

  new.status := case new.situacao
    when 'cancelado' then 'cancelada'
    else 'ativa'
  end;
  new.expira_em := coalesce(new.vence_em, new.expira_em);
  new.vence_em := coalesce(new.vence_em, new.expira_em);

  if new.codigo_hash is null
     and nullif(trim(coalesce(new.chave, '')), '') is not null then
    new.codigo_hash := encode(extensions.digest(
      regexp_replace(upper(new.chave), '\s+', '', 'g'), 'sha256'), 'hex');
  end if;

  if new.situacao is distinct from 'teste' or new.ativado_em is not null then
    new.ativacao_pendente := false;
  end if;
  new.cobranca_automatica := false;
  new.atualizado_em := coalesce(new.atualizado_em, now());
  if tg_op = 'UPDATE' then
    new.atualizado_em := now();
  end if;
  return new;
end;
$$;

drop trigger if exists licencas_limpar_pendencia160 on public.licencas;
drop trigger if exists licencas_sincronizar165 on public.licencas;
create trigger licencas_sincronizar165
  before insert or update on public.licencas
  for each row
  execute function public.licencas_sincronizar165();

-- 5) RPCs do convite v160 + campos de plano v165.
drop function if exists public.consultar_licenca(text);
drop function if exists public.ativar_licenca160(text);
drop function if exists public.registrar_evento_convite160(text, text, text, text);

create function public.consultar_licenca(p_codigo text)
returns table (
  nome text,
  situacao text,
  vence_em timestamptz,
  ativado_em timestamptz,
  convite_vence_em timestamptz,
  ativacao_pendente boolean,
  prazo_tipo text,
  plano text,
  plano_preco numeric,
  plano_parcelas integer,
  plano_parcela_valor numeric,
  plano_parcelas_pagas integer,
  plano_inicio timestamptz,
  plano_parcelas_detalhe jsonb,
  cobranca_automatica boolean
)
language sql
stable
security definer
set search_path = public, extensions, pg_temp
as $$
  select
    l.nome,
    l.situacao,
    l.vence_em,
    l.ativado_em,
    l.convite_vence_em,
    case
      when l.situacao = 'teste' and l.ativado_em is null
      then l.ativacao_pendente
      else false
    end as ativacao_pendente,
    case
      when l.situacao = 'teste'
        and l.ativacao_pendente is true
        and l.ativado_em is null
      then 'janela_ativacao'
      else 'prazo_acesso'
    end as prazo_tipo,
    l.plano,
    l.plano_preco,
    l.plano_parcelas,
    l.plano_parcela_valor,
    l.plano_parcelas_pagas,
    l.plano_inicio,
    l.plano_parcelas_detalhe,
    false as cobranca_automatica
  from public.licencas l
  where l.codigo_hash = encode(
    extensions.digest(
      regexp_replace(upper(coalesce(p_codigo, '')), '\s+', '', 'g'),
      'sha256'
    ),
    'hex'
  )
  limit 1;
$$;

create function public.ativar_licenca160(p_codigo text)
returns table (
  resultado text,
  ativado_agora boolean,
  nome text,
  situacao text,
  vence_em timestamptz,
  ativado_em timestamptz,
  convite_vence_em timestamptz,
  ativacao_pendente boolean,
  prazo_tipo text,
  plano text,
  plano_preco numeric,
  plano_parcelas integer,
  plano_parcela_valor numeric,
  plano_parcelas_pagas integer,
  plano_inicio timestamptz,
  plano_parcelas_detalhe jsonb,
  cobranca_automatica boolean
)
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  r public.licencas%rowtype;
  v_id public.licencas.id%type;
  v_agora timestamptz := now();
begin
  select l.* into r
  from public.licencas l
  where l.codigo_hash = encode(
    extensions.digest(
      regexp_replace(upper(coalesce(p_codigo, '')), '\s+', '', 'g'),
      'sha256'
    ),
    'hex'
  )
  for update;

  v_id := r.id;
  if not found then
    return query select
      'nao_encontrado'::text, false, null::text, null::text,
      null::timestamptz, null::timestamptz, null::timestamptz,
      false, 'sem_prazo'::text, null::text, null::numeric,
      null::integer, null::numeric, null::integer,
      null::timestamptz, null::jsonb, false;
    return;
  end if;

  if r.situacao = 'cancelado' then
    return query select
      'cancelado'::text, false, r.nome, r.situacao, r.vence_em,
      r.ativado_em, r.convite_vence_em, false, 'prazo_acesso'::text,
      r.plano, r.plano_preco, r.plano_parcelas, r.plano_parcela_valor,
      r.plano_parcelas_pagas, r.plano_inicio, r.plano_parcelas_detalhe, false;
    return;
  end if;

  -- Unica situacao que inicia o teste: teste pendente, nunca
  -- ativado, dentro da janela explicita de ativacao (v160).
  if r.situacao = 'teste' and r.ativacao_pendente is true
     and r.ativado_em is null then
    if r.convite_vence_em is null or r.convite_vence_em < v_agora then
      return query select
        'convite_vencido'::text, false, r.nome, r.situacao,
        coalesce(r.convite_vence_em, r.vence_em), r.ativado_em,
        r.convite_vence_em, true, 'janela_ativacao'::text,
        r.plano, r.plano_preco, r.plano_parcelas, r.plano_parcela_valor,
        r.plano_parcelas_pagas, r.plano_inicio, r.plano_parcelas_detalhe, false;
      return;
    end if;

    update public.licencas l
    set ativado_em = v_agora,
        vence_em = v_agora + interval '7 days',
        expira_em = v_agora + interval '7 days',
        ativacao_pendente = false,
        plano = 'teste',
        plano_preco = 0, plano_parcelas = 0, plano_parcela_valor = 0,
        plano_parcelas_pagas = 0, plano_inicio = v_agora,
        plano_parcelas_detalhe = null,
        ultimo_estado = case
          when l.ultimo_estado in ('termo_aceito', 'login_criado',
               'email_confirmado', 'painel_aberto')
          then l.ultimo_estado else 'codigo_reconhecido' end,
        ultimo_estado_em = case
          when l.ultimo_estado in ('termo_aceito', 'login_criado',
               'email_confirmado', 'painel_aberto')
          then l.ultimo_estado_em else v_agora end,
        atualizado_em = v_agora
    where l.id = r.id
      and l.situacao = 'teste'
      and l.ativacao_pendente is true
      and l.ativado_em is null
      and l.convite_vence_em >= v_agora
    returning l.* into r;

    if not found then
      select l.* into r from public.licencas l where l.id = v_id;
      return query select
        'teste_ja_ativado'::text, false, r.nome, r.situacao, r.vence_em,
        r.ativado_em, r.convite_vence_em, coalesce(r.ativacao_pendente, false),
        'prazo_acesso'::text, r.plano, r.plano_preco, r.plano_parcelas,
        r.plano_parcela_valor, r.plano_parcelas_pagas, r.plano_inicio,
        r.plano_parcelas_detalhe, false;
      return;
    end if;

    return query select
      'teste_ativado_agora'::text, true, r.nome, r.situacao, r.vence_em,
      r.ativado_em, r.convite_vence_em, false, 'prazo_acesso'::text,
      r.plano, r.plano_preco, r.plano_parcelas, r.plano_parcela_valor,
      r.plano_parcelas_pagas, r.plano_inicio, r.plano_parcelas_detalhe, false;
    return;
  end if;

  if r.situacao = 'ativo' then
    return query select
      case when r.vence_em < v_agora then 'ativo_vencido' else 'ativo' end::text,
      false, r.nome, r.situacao, r.vence_em, r.ativado_em,
      r.convite_vence_em, false, 'prazo_acesso'::text,
      r.plano, r.plano_preco, r.plano_parcelas, r.plano_parcela_valor,
      r.plano_parcelas_pagas, r.plano_inicio, r.plano_parcelas_detalhe, false;
    return;
  end if;

  if r.situacao = 'teste' then
    return query select
      case
        when r.vence_em < v_agora then 'teste_vencido'
        when r.ativado_em is not null then 'teste_ja_ativado'
        else 'teste_legado'
      end::text,
      false, r.nome, r.situacao, r.vence_em, r.ativado_em,
      r.convite_vence_em, false, 'prazo_acesso'::text,
      r.plano, r.plano_preco, r.plano_parcelas, r.plano_parcela_valor,
      r.plano_parcelas_pagas, r.plano_inicio, r.plano_parcelas_detalhe, false;
    return;
  end if;

  return query select
    'situacao_invalida'::text, false, r.nome, r.situacao, r.vence_em,
    r.ativado_em, r.convite_vence_em, false, 'prazo_acesso'::text,
    r.plano, r.plano_preco, r.plano_parcelas, r.plano_parcela_valor,
    r.plano_parcelas_pagas, r.plano_inicio, r.plano_parcelas_detalhe, false;
end;
$$;

create function public.registrar_evento_convite160(
  p_codigo text,
  p_etapa text,
  p_erro text default null,
  p_versao text default null
)
returns boolean
language plpgsql
security definer
set search_path = public, extensions, pg_temp
as $$
declare
  v_etapa text := lower(trim(coalesce(p_etapa, '')));
  v_erro text := nullif(upper(trim(coalesce(p_erro, ''))), '');
  v_versao text := nullif(left(trim(coalesce(p_versao, '')), 32), '');
  v_rank_novo integer;
  v_atualizadas integer := 0;
begin
  v_rank_novo := case v_etapa
    when 'gerado' then 0
    when 'aberto' then 1
    when 'codigo_reconhecido' then 2
    when 'termo_aceito' then 3
    when 'login_criado' then 4
    when 'email_confirmado' then 5
    when 'painel_aberto' then 6
    when 'erro' then -1
    else null
  end;

  if v_rank_novo is null then
    return false;
  end if;
  if v_erro is not null and v_erro !~ '^CONV-[0-9]{2}$' then
    return false;
  end if;
  if v_etapa = 'erro' and v_erro is null then
    return false;
  end if;
  if v_rank_novo >= 4 and auth.uid() is null then
    return false;
  end if;

  update public.licencas l
  set
    ultimo_estado = case
      when v_etapa = 'erro' then l.ultimo_estado else v_etapa end,
    ultimo_estado_em = case
      when v_etapa = 'erro' then l.ultimo_estado_em else now() end,
    ultimo_erro = case
      when v_etapa = 'erro' then v_erro
      when v_rank_novo >= 2 then null
      else l.ultimo_erro end,
    ultimo_erro_em = case
      when v_etapa = 'erro' then now()
      when v_rank_novo >= 2 then null
      else l.ultimo_erro_em end,
    versao_app = coalesce(v_versao, l.versao_app),
    atualizado_em = now()
  where l.codigo_hash = encode(
      extensions.digest(
        regexp_replace(upper(coalesce(p_codigo, '')), '\s+', '', 'g'),
        'sha256'
      ),
      'hex'
    )
    and (
      (
        v_etapa = 'erro'
        and (
          l.ultimo_erro is distinct from v_erro
          or l.ultimo_erro_em is null
          or l.ultimo_erro_em < now() - interval '5 minutes'
        )
      )
      or (
        v_etapa <> 'erro'
        and v_rank_novo > case l.ultimo_estado
          when 'gerado' then 0
          when 'aberto' then 1
          when 'codigo_reconhecido' then 2
          when 'termo_aceito' then 3
          when 'login_criado' then 4
          when 'email_confirmado' then 5
          when 'painel_aberto' then 6
          else -1
        end
      )
    );

  get diagnostics v_atualizadas = row_count;
  return v_atualizadas > 0;
end;
$$;

revoke all on function public.licencas_sincronizar165() from public;
revoke all on function public.consultar_licenca(text) from public;
revoke all on function public.ativar_licenca160(text) from public;
revoke all on function public.registrar_evento_convite160(text, text, text, text) from public;

grant execute on function public.consultar_licenca(text) to anon, authenticated;
grant execute on function public.ativar_licenca160(text) to anon, authenticated;
grant execute on function public.registrar_evento_convite160(text, text, text, text) to anon, authenticated;

commit;

-- Verificacao somente leitura, para depois da execucao consciente:
-- select status, situacao, plano, count(*) from public.licencas
-- group by status, situacao, plano order by situacao, plano;
-- select count(*) as sem_hash from public.licencas
-- where chave is not null and codigo_hash is null;
-- select count(*) as divergentes from public.licencas
-- where vence_em is distinct from expira_em;
