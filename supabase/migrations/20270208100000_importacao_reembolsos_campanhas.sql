-- Conciliação de reembolsos integrais por plataforma e código da transação.
alter table public.vendas_historicas add column if not exists campanha_id uuid references public.campanhas(id) on delete set null;
alter table public.vendas_historicas add column if not exists reembolsada_em date;
create index if not exists vendas_historicas_campanha_idx on public.vendas_historicas(workspace_id, campanha_id);

create table if not exists public.importacao_reembolsos (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  origem text not null check (origem in ('vendas', 'historico')),
  venda_id uuid not null,
  plataforma text not null,
  id_externo text not null,
  status_anterior text not null,
  data_reembolso date not null,
  valor numeric(14,2) not null,
  criado_em timestamptz not null default now(),
  criado_por uuid default auth.uid(),
  unique(workspace_id, origem, venda_id)
);
alter table public.importacao_reembolsos enable row level security;
drop policy if exists importacao_reembolsos_leitura on public.importacao_reembolsos;
create policy importacao_reembolsos_leitura on public.importacao_reembolsos for select to authenticated
  using (pertence_ao_workspace(workspace_id) or sou_equipe_interna());
revoke all on public.importacao_reembolsos from anon, authenticated;
grant select on public.importacao_reembolsos to authenticated;

-- A carga histórica e a ligação à campanha são gravadas na mesma transação.
create or replace function public.importar_historico_campanha(
  p_ws uuid, p_plataforma text, p_arquivo text, p_hash text, p_linhas jsonb,
  p_simular boolean default true, p_campanha uuid default null
) returns jsonb language plpgsql security definer set search_path = public as $$
declare r jsonb;
begin
  if p_campanha is not null and not exists
    (select 1 from campanhas where id = p_campanha and workspace_id = p_ws) then
    raise exception 'Campanha inválida para este cliente';
  end if;
  r := importar_historico_vendas(p_ws, p_plataforma, p_arquivo, p_hash, p_linhas, p_simular);
  if not p_simular and coalesce((r->>'ok')::boolean, false) and p_campanha is not null then
    update vendas_historicas set campanha_id = p_campanha
      where workspace_id = p_ws and lote_id = (r->>'lote_id')::uuid;
  end if;
  return r;
end $$;
revoke all on function public.importar_historico_campanha(uuid,text,text,text,jsonb,boolean,uuid) from public, anon;
grant execute on function public.importar_historico_campanha(uuid,text,text,text,jsonb,boolean,uuid) to authenticated;

create or replace function public.vincular_lote_historico(p_lote uuid, p_campanha uuid)
returns integer language plpgsql security definer set search_path = public as $$
declare w uuid; n integer;
begin
  select workspace_id into w from importacoes_historico where id = p_lote and desfeito_em is null for update;
  if w is null or pode_editar(w, '{adm,vendas}'::text[]) is not true then raise exception 'Carga indisponível ou sem permissão'; end if;
  if not exists (select 1 from campanhas where id = p_campanha and workspace_id = w) then raise exception 'Campanha inválida'; end if;
  if exists (select 1 from vendas_historicas where lote_id = p_lote and campanha_id is not null and campanha_id <> p_campanha) then
    raise exception 'A carga já possui vendas vinculadas a outra campanha';
  end if;
  update vendas_historicas set campanha_id = p_campanha where lote_id = p_lote and workspace_id = w and campanha_id is null;
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.vincular_lote_historico(uuid,uuid) from public, anon;
grant execute on function public.vincular_lote_historico(uuid,uuid) to authenticated;

create or replace function public.importar_reembolsos(
  p_ws uuid, p_plataforma text, p_linhas jsonb, p_simular boolean default true
) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  l jsonb; i int := 0; ext text; d date; valor numeric; total numeric;
  n int; origem text; vid uuid; st text; candidatos uuid[]; origens text[];
  vistos text[] := '{}'; resultado jsonb := '[]'; aplicados int := 0; ignorados int := 0;
  motivo text; soma numeric := 0;
begin
  if pode_editar(p_ws, '{adm,vendas}'::text[]) is not true then raise exception 'Sem permissão para importar reembolsos'; end if;
  if nullif(trim(p_plataforma), '') is null then raise exception 'Informe a plataforma'; end if;
  if jsonb_typeof(p_linhas) is distinct from 'array' then raise exception 'Arquivo inválido'; end if;
  if jsonb_array_length(p_linhas) not between 1 and 5000 then raise exception 'Importe entre 1 e 5.000 linhas'; end if;
  for l in select * from jsonb_array_elements(p_linhas) loop
    i := i + 1; motivo := null; vid := null; origem := null; total := null; st := null;
    ext := nullif(trim(l->>'id_externo'), '');
    begin d := nullif(l->>'data', '')::date; exception when others then d := null; end;
    begin valor := nullif(l->>'valor', '')::numeric; exception when others then valor := -1; end;
    if ext is null then motivo := 'Código da transação ausente';
    elsif d is null or d > (now() at time zone 'America/Sao_Paulo')::date then motivo := 'Data do reembolso inválida';
    elsif ext = any(vistos) then motivo := 'Código repetido no arquivo';
    else
      vistos := array_append(vistos, ext);
      -- O código só identifica uma venda dentro da plataforma e do workspace.
      select count(*), array_agg(x.id), array_agg(x.origem)
        into n, candidatos, origens from (
        select v.id, 'vendas'::text origem from vendas v join plataformas_venda p on p.id = v.plataforma_id
          where v.workspace_id = p_ws and lower(trim(p.nome)) = lower(trim(p_plataforma)) and v.id_externo = ext
        union all
        select h.id, 'historico'::text from vendas_historicas h
          where h.workspace_id = p_ws and lower(trim(h.plataforma)) = lower(trim(p_plataforma)) and h.id_externo = ext
      ) x;
      if n = 0 then motivo := 'Venda não encontrada nesta plataforma';
      elsif n > 1 then motivo := 'Código ambíguo; confira os registros';
      else
        vid := candidatos[1]; origem := origens[1];
        if origem = 'vendas' then
          if not p_simular then perform 1 from vendas where id = vid and workspace_id = p_ws for update; end if;
          select status, valor_bruto into st, total from vendas where id = vid and workspace_id = p_ws;
        else
          if not p_simular then perform 1 from vendas_historicas where id = vid and workspace_id = p_ws for update; end if;
          select h.status, h.valor into st, total from vendas_historicas h where h.id = vid and h.workspace_id = p_ws;
        end if;
        if valor is not null and (valor <= 0 or valor <> total) then motivo := 'Valor diferente do total; reembolso parcial requer revisão';
        elsif st in ('reembolsada', 'chargeback') then motivo := 'Já reembolsada ou em chargeback';
        elsif st <> 'aprovada' then motivo := 'Somente vendas aprovadas podem ser reembolsadas';
        else
          if not p_simular then
            if origem = 'vendas' then
              update vendas set status = 'reembolsada', reembolsada_em = (d::timestamp + time '12:00') at time zone 'America/Sao_Paulo'
                where id = vid and workspace_id = p_ws;
            else
              update vendas_historicas set status = 'reembolsada', reembolsada_em = d where id = vid and workspace_id = p_ws;
            end if;
            insert into importacao_reembolsos(workspace_id,origem,venda_id,plataforma,id_externo,status_anterior,data_reembolso,valor)
              values(p_ws,origem,vid,p_plataforma,ext,st,d,total);
          end if;
          aplicados := aplicados + 1; soma := soma + total;
        end if;
      end if;
    end if;
    if motivo is not null then ignorados := ignorados + 1; end if;
    resultado := resultado || jsonb_build_array(jsonb_build_object('linha',i + 1,'id_externo',ext,'motivo',motivo));
  end loop;
  return jsonb_build_object('ok',aplicados > 0,'aplicados',aplicados,'ignorados',ignorados,'valor',soma,'linhas',resultado);
end $$;
revoke all on function public.importar_reembolsos(uuid,text,jsonb,boolean) from public, anon;
grant execute on function public.importar_reembolsos(uuid,text,jsonb,boolean) to authenticated;

-- Mantém as colunas existentes e acrescenta os indicadores de reembolso.
-- O período da campanha usa a data da venda, inclusive para a coorte reembolsada.
create or replace view public.v_marketing_campanha with (security_invoker = true) as
 with ads as (
   select cc.campanha_id, sum(m.custo) v from metricas_anuncio_dia m join anuncios a on a.id = m.anuncio_id
   join campanha_canais cc on cc.id = a.campanha_canal_id group by cc.campanha_id having sum(m.custo) > 0
 ), lan as (
   select x.campanha_id, sum(x.valor) v from (
     select campanha_id, valor from contas_pagar where status <> 'cancelado' and campanha_id is not null
     union all select campanha_id, valor from custos_cac where campanha_id is not null
   ) x group by x.campanha_id
 ), ld as (
   select campanha_id, count(*) leads, count(*) filter (where qualificacao = 'qualificado') qualificados
   from pessoas where campanha_id is not null group by campanha_id
 ), fatos as (
   select campanha_id, pessoa_id, status, valor_bruto bruto, liquido - comissao liquido, saiu
   from v_vendas_mkt where campanha_id is not null
   union all
   select h.campanha_id, h.pessoa_id, h.status, h.valor, h.valor, s.pessoa_id is not null
   from vendas_historicas h left join v_pessoas_saiu s on s.pessoa_id = h.pessoa_id
   where h.campanha_id is not null
 ), vd as (
   select campanha_id, count(*) filter (where status = 'aprovada') vendas,
     coalesce(sum(bruto) filter (where status in ('aprovada','reembolsada')), 0) receita_bruta,
     count(distinct pessoa_id) filter (where status = 'aprovada') clientes,
     coalesce(sum(liquido) filter (where status = 'aprovada' and not saiu), 0) receita,
     coalesce(sum(liquido) filter (where status = 'aprovada' and saiu), 0) receita_saiu,
     coalesce(sum(liquido) filter (where status = 'aprovada'), 0) receita_antes_churn,
     count(distinct pessoa_id) filter (where status = 'aprovada' and saiu) pessoas_saiu,
     coalesce(sum(bruto) filter (where status = 'aprovada' and not saiu), 0) faturamento,
     coalesce(sum(bruto) filter (where status = 'aprovada' and saiu), 0) faturamento_saiu,
     count(*) filter (where status = 'reembolsada') reembolsos,
     coalesce(sum(bruto) filter (where status = 'reembolsada'), 0) valor_reembolsado,
     coalesce(sum(bruto) filter (where status = 'aprovada'), 0) apos_reembolsos
   from fatos group by campanha_id
 ), i as (
   select c.id, coalesce(ads.v, lan.v, 0) v from campanhas c left join ads on ads.campanha_id = c.id left join lan on lan.campanha_id = c.id
 )
 select c.id campanha_id, c.workspace_id, c.nome, c.status, c.orcamento_total, c.meta_leads, c.meta_vendas, c.meta_receita, c.meta_cac,
   i.v investimento, coalesce(ld.leads, 0::bigint) leads, coalesce(ld.qualificados, 0::bigint) qualificados,
   coalesce(vd.vendas, 0::bigint) vendas, coalesce(vd.clientes, 0::bigint) clientes, coalesce(vd.receita_bruta, 0::numeric) receita_bruta,
   round(i.v / nullif(ld.leads, 0)::numeric, 2) cpl, round(i.v / nullif(vd.vendas, 0)::numeric, 2) cac,
   round(vd.faturamento / nullif(i.v, 0::numeric), 2) roas,
   round(vd.vendas::numeric * 100 / nullif(ld.leads, 0)::numeric, 2) taxa_lead_venda,
   coalesce(vd.receita, 0::numeric) receita, coalesce(vd.receita_saiu, 0::numeric) receita_saiu,
   coalesce(vd.receita_antes_churn, 0::numeric) receita_antes_churn, coalesce(vd.pessoas_saiu, 0::bigint) pessoas_saiu,
   coalesce(vd.faturamento, 0::numeric) faturamento, coalesce(vd.faturamento_saiu, 0::numeric) faturamento_saiu,
   coalesce((select sum(v.comissao) from v_vendas_mkt v where v.campanha_id = c.id and v.status = 'aprovada'), 0::numeric) comissoes,
   coalesce(vd.reembolsos, 0::bigint) reembolsos, coalesce(vd.valor_reembolsado, 0::numeric) valor_reembolsado,
   coalesce(vd.apos_reembolsos, 0::numeric) receita_apos_reembolsos,
   round(100 * vd.valor_reembolsado / nullif(vd.receita_bruta, 0), 2) taxa_reembolso_valor
 from campanhas c join i on i.id = c.id left join ld on ld.campanha_id = c.id left join vd on vd.campanha_id = c.id;
grant select on public.v_marketing_campanha to authenticated;

-- O detalhe diário usa a mesma base de vendas aprovadas vinculadas.
-- Preserva as regras de faturamento e saída já instaladas na função.
do $$
declare codigo text; trecho text := $trecho$from vendas v where v.campanha_id = c.id and v.status = 'aprovada'$trecho$;
  novo text := $trecho$from (
    select id, pessoa_id, valor_bruto, valor_liquido, produto_id, data_venda, campanha_id, status from vendas
    union all
    select id, pessoa_id, valor, valor, null::uuid,
      (data_venda::timestamp + time '12:00') at time zone 'America/Sao_Paulo', campanha_id, status
    from vendas_historicas
  ) v where v.campanha_id = c.id and v.status = 'aprovada'$trecho$;
begin
  codigo := pg_get_functiondef('public.campanha_detalhe(uuid,date)'::regprocedure);
  if position(novo in codigo) = 0 then
    if position(trecho in codigo) = 0 then raise exception 'Definição de campanha_detalhe incompatível; revise antes de aplicar'; end if;
    execute replace(codigo, trecho, novo);
  end if;
end $$;
