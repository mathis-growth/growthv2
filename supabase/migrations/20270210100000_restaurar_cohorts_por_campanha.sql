-- Restaura o agrupamento por campanha nos cohorts e mantém a data de entrada
-- da participação quando a análise tem escopo de campanha.
create or replace function public.funil_cohorts(p_ws uuid, p_ini date, p_fim date, p_campanha uuid default null, p_gran text default 'semana') returns jsonb
language plpgsql stable set search_path = public as $$
declare r jsonb; v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if p_ini is null or p_fim is null or p_fim < p_ini then raise exception 'Período inválido'; end if;
  if p_fim - p_ini > 800 then raise exception 'O período máximo é de 800 dias'; end if;
  if p_gran not in ('semana', 'mes', 'campanha') then raise exception 'Granularidade inválida'; end if;
  with base as (
    select p.id, p.qualificacao, p.pesquisa_respondida_em, p.campanha_id,
      case when p_campanha is not null or p_gran = 'campanha' then coalesce(cp.entrou_em, p.criado_em) else p.criado_em end as entrada_em
    from pessoas p
    left join campanha_participacoes cp on cp.workspace_id = p.workspace_id and cp.pessoa_id = p.id
      and cp.campanha_id = case when p_gran = 'campanha' then p.campanha_id else p_campanha end
    where p.workspace_id = p_ws and (p_campanha is null or p.campanha_id = p_campanha)
      and (case when p_campanha is not null or p_gran = 'campanha' then coalesce(cp.entrou_em, p.criado_em) else p.criado_em end) >= (p_ini::timestamp at time zone 'America/Sao_Paulo')
      and (case when p_campanha is not null or p_gran = 'campanha' then coalesce(cp.entrou_em, p.criado_em) else p.criado_em end) < ((p_fim + 1)::timestamp at time zone 'America/Sao_Paulo')
  ), co as (
    select b.id, b.qualificacao, b.pesquisa_respondida_em, b.campanha_id,
      (b.entrada_em at time zone 'America/Sao_Paulo') as ts,
      case when p_gran = 'campanha' then coalesce(b.campanha_id::text, '')
        else date_trunc(case when p_gran = 'mes' then 'month' else 'week' end, b.entrada_em at time zone 'America/Sao_Paulo')::date::text end as k
    from base b
  ),
  pv as (
    select v.pessoa_id, min(v.data_venda at time zone 'America/Sao_Paulo') as primeira, sum(v.valor_liquido) as receita
    from vendas v where v.workspace_id = p_ws and v.status = 'aprovada' group by v.pessoa_id
  ),
  al as (
    select a.pessoa_id, min(a.entrou_em) as entrou, bool_or(a.saiu_em is null) as ativo, max(a.saiu_em) as saiu_em
    from alunos a where a.workspace_id = p_ws and a.pessoa_id in (select id from co) group by a.pessoa_id
  ),
  vn as (
    select v.pessoa_id, pr.nivel_escada as nivel,
      max(pr.nivel_escada) over (partition by v.pessoa_id order by v.data_venda, v.id rows between unbounded preceding and 1 preceding) as ant,
      count(*) over (partition by v.pessoa_id) as n_compras
    from vendas v join produtos pr on pr.id = v.produto_id
    where v.workspace_id = p_ws and v.status = 'aprovada' and v.pessoa_id in (select id from co)
  ),
  asc_p as (
    select pessoa_id, bool_or(nivel is not null and ant is not null and nivel > ant) as ascendeu,
      max(n_compras) >= 2 as recomprou from vn group by pessoa_id
  ),
  cu as (
    select case when p_gran = 'campanha' then coalesce(cc.campanha_id::text, '')
      else date_trunc(case when p_gran = 'mes' then 'month' else 'week' end, m.data::timestamp)::date::text end as k,
      sum(m.custo) as custo
    from metricas_anuncio_dia m join anuncios a on a.id = m.anuncio_id join campanha_canais cc on cc.id = a.campanha_canal_id
    where m.workspace_id = p_ws and m.data between p_ini and p_fim and (p_campanha is null or cc.campanha_id = p_campanha) group by 1
  ),
  g as (
    select co.k, max(co.campanha_id::text) as camp_id, min(co.ts)::date as de, max(co.ts)::date as ate,
      count(*) as leads, count(*) filter (where co.qualificacao = 'qualificado') as qualificados,
      count(*) filter (where co.pesquisa_respondida_em is not null) as pesquisa,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '7 days') as c7,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '14 days') as c14,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '30 days') as c30,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '60 days') as c60,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '90 days') as c90,
      count(pv.pessoa_id) as clientes, coalesce(sum(pv.receita), 0) as receita,
      count(al.pessoa_id) as alunos, count(*) filter (where al.ativo) as ativos,
      count(*) filter (where al.pessoa_id is not null and not al.ativo) as saiu,
      count(*) filter (where ap.ascendeu) as ascensao, count(*) filter (where ap.recomprou) as recompra,
      count(*) filter (where al.entrou <= now() - interval '30 days') as r30_base,
      count(*) filter (where al.entrou <= now() - interval '30 days' and (al.ativo or al.saiu_em > al.entrou + interval '30 days')) as r30_ok,
      count(*) filter (where al.entrou <= now() - interval '60 days') as r60_base,
      count(*) filter (where al.entrou <= now() - interval '60 days' and (al.ativo or al.saiu_em > al.entrou + interval '60 days')) as r60_ok,
      count(*) filter (where al.entrou <= now() - interval '90 days') as r90_base,
      count(*) filter (where al.entrou <= now() - interval '90 days' and (al.ativo or al.saiu_em > al.entrou + interval '90 days')) as r90_ok,
      (v_hoje - max(co.ts::date)) as min_idade
    from co left join pv on pv.pessoa_id = co.id left join al on al.pessoa_id = co.id left join asc_p ap on ap.pessoa_id = co.id group by co.k
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'coorte', g.k,
      'rotulo', case when p_gran = 'campanha' then coalesce((select ca.nome from campanhas ca where ca.id::text = g.k), '(sem campanha)') end,
      'de', g.de, 'ate', g.ate,
      'leads', g.leads, 'qualificados', g.qualificados, 'pesquisa', g.pesquisa,
      'c7', g.c7, 'c14', g.c14, 'c30', g.c30, 'c60', g.c60, 'c90', g.c90,
      'clientes', g.clientes, 'receita', g.receita, 'min_idade', g.min_idade,
      'custo', coalesce(cu.custo, 0),
      'cpl', case when g.leads > 0 and coalesce(cu.custo, 0) > 0 then round(cu.custo / g.leads, 2) end,
      'cac', case when g.clientes > 0 and coalesce(cu.custo, 0) > 0 then round(cu.custo / g.clientes, 2) end,
      'ltv', case when g.clientes > 0 then round(g.receita / g.clientes, 2) end,
      'roas', case when coalesce(cu.custo, 0) > 0 then round(g.receita / cu.custo, 2) end,
      'roi', case when coalesce(cu.custo, 0) > 0 then round((g.receita - cu.custo) / cu.custo, 4) end,
      'ltv_cac', case when g.clientes > 0 and coalesce(cu.custo, 0) > 0 then round((g.receita / g.clientes) / (cu.custo / g.clientes), 2) end,
      'alunos', g.alunos, 'ativos', g.ativos, 'saiu', g.saiu,
      'churn', case when g.alunos > 0 then round(g.saiu::numeric / g.alunos, 4) end,
      'retencao', case when g.alunos > 0 then round(g.ativos::numeric / g.alunos, 4) end,
      'ascensao', g.ascensao, 'recompra', g.recompra,
      'r30_base', g.r30_base, 'r30_ok', g.r30_ok, 'r60_base', g.r60_base,
      'r60_ok', g.r60_ok, 'r90_base', g.r90_base, 'r90_ok', g.r90_ok
    ) order by case when p_gran = 'campanha' then null else g.k end, g.leads desc), '[]'::jsonb)
  into r from g left join cu on cu.k = g.k;
  return r;
end $$;

revoke execute on function public.funil_cohorts(uuid, date, date, uuid, text) from public, anon;
grant execute on function public.funil_cohorts(uuid, date, date, uuid, text) to authenticated;
notify pgrst, 'reload schema';
