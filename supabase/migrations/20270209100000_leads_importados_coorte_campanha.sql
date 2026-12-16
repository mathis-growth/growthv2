-- Dashboard de Marketing: ao filtrar uma campanha, usar a data de entrada nela.
-- A data original de cadastro da pessoa permanece intacta.

create or replace function public.importar_leads_vincular_campanha(p_campanha uuid, p_itens jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c campanhas%rowtype;
  p pessoas%rowtype;
  item jsonb;
  pid uuid;
  data_origem timestamptz;
  n_vinculados integer := 0;
  n_atualizados integer := 0;
begin
  if jsonb_typeof(p_itens) <> 'array' then raise exception 'A lista de Leads precisa ser um array.'; end if;
  select * into c from campanhas where id = p_campanha;
  if not found then raise exception 'Campanha não encontrada.'; end if;
  if not pode_editar(c.workspace_id, '{mkt}'::text[]) then raise exception 'Sem permissão para importar Leads nesta campanha.'; end if;

  for item in select value from jsonb_array_elements(p_itens) loop
    pid := nullif(item->>'pessoa_id', '')::uuid;
    data_origem := nullif(item->>'entrou_em', '')::timestamptz;
    if pid is null then continue; end if;

    update pessoas set campanha_id = c.id
      where id = pid and workspace_id = c.workspace_id and campanha_id is null;
    if found then n_vinculados := n_vinculados + 1; end if;

    select * into p from pessoas
      where id = pid and workspace_id = c.workspace_id and campanha_id = c.id;
    if not found then continue; end if;

    insert into campanha_participacoes (
      workspace_id, campanha_id, pessoa_id, entrou_em, era_aluno, era_cliente,
      canal, campanha_canal_id, utm_source, utm_medium, utm_campaign, utm_content,
      tentativas, ultima_tentativa_em
    ) values (
      p.workspace_id, c.id, p.id, coalesce(data_origem, p.criado_em),
      exists (select 1 from alunos a where a.pessoa_id = p.id and a.entrou_em <= coalesce(data_origem, p.criado_em)
        and (a.saiu_em is null or a.saiu_em > coalesce(data_origem, p.criado_em))),
      exists (select 1 from vendas v where v.pessoa_id = p.id and v.status = 'aprovada' and v.data_venda < coalesce(data_origem, p.criado_em)),
      p.canal_origem,
      (select cc.id from campanha_canais cc where cc.workspace_id = p.workspace_id and cc.campanha_id = c.id and cc.utm_campaign = p.utm_campaign limit 1),
      p.utm_source, p.utm_medium, p.utm_campaign, p.utm_content, 1, coalesce(data_origem, p.criado_em)
    )
    on conflict (campanha_id, pessoa_id) do update
      set entrou_em = case when data_origem is not null then excluded.entrou_em else campanha_participacoes.entrou_em end;

    if data_origem is not null then n_atualizados := n_atualizados + 1; end if;
  end loop;

  return jsonb_build_object('vinculados', n_vinculados, 'datas_atualizadas', n_atualizados);
end $$;
revoke all on function public.importar_leads_vincular_campanha(uuid, jsonb) from public, anon;
grant execute on function public.importar_leads_vincular_campanha(uuid, jsonb) to authenticated;

-- A coorte geral usa criado_em. Com uma campanha selecionada, usa entrou_em da participação.
create or replace function public.funil_membros(p_ws uuid, p_ini date, p_fim date, p_camp uuid, p_funil uuid)
returns table(pessoa_id uuid, chave text)
language sql stable set search_path = public as $$
  with co as (
    select p.id, p.qualificacao, p.pesquisa_respondida_em,
      case when p_camp is null then p.criado_em else coalesce(cp.entrou_em, p.criado_em) end as entrou_em
    from pessoas p
    left join campanha_participacoes cp on cp.workspace_id = p.workspace_id and cp.campanha_id = p_camp and cp.pessoa_id = p.id
    where p.workspace_id = p_ws and (p_camp is null or p.campanha_id = p_camp)
      and (case when p_camp is null then p.criado_em else coalesce(cp.entrou_em, p.criado_em) end) >= (p_ini::timestamp at time zone 'America/Sao_Paulo')
      and (case when p_camp is null then p.criado_em else coalesce(cp.entrou_em, p.criado_em) end) < ((p_fim + 1)::timestamp at time zone 'America/Sao_Paulo'))
  select co.id, 'leads'::text from co
  union all select co.id, 'qualificados'::text from co where co.qualificacao = 'qualificado'
  union all select co.id, 'pesquisa'::text from co where co.pesquisa_respondida_em is not null
  union all select distinct h.pessoa_id, 'e:' || e.id::text
    from funil_etapas e
    join pessoa_funil_historico h on h.workspace_id = p_ws and h.funil_id = e.funil_id and h.tipo = 'etapa' and h.para = e.nome
    where e.workspace_id = p_ws and e.funil_id = p_funil and e.tipo <> 'entrada' and h.pessoa_id in (select id from co)
  union all select distinct v.pessoa_id, 'clientes'::text
    from vendas v where v.workspace_id = p_ws and v.status = 'aprovada' and v.pessoa_id in (select id from co)
$$;

create or replace function public.funil_cohorts(p_ws uuid, p_ini date, p_fim date, p_campanha uuid default null, p_gran text default 'semana')
returns jsonb
language plpgsql stable set search_path = public as $$
declare r jsonb; v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if p_ini is null or p_fim is null or p_fim < p_ini then raise exception 'Período inválido'; end if;
  if p_fim - p_ini > 800 then raise exception 'O período máximo é de 800 dias'; end if;
  if p_gran not in ('semana', 'mes') then raise exception 'Granularidade inválida'; end if;
  with co as (
    select p.id, p.qualificacao, p.pesquisa_respondida_em,
      (case when p_campanha is null then p.criado_em else coalesce(cp.entrou_em, p.criado_em) end at time zone 'America/Sao_Paulo') as ts,
      date_trunc(case when p_gran = 'mes' then 'month' else 'week' end,
        case when p_campanha is null then p.criado_em else coalesce(cp.entrou_em, p.criado_em) end at time zone 'America/Sao_Paulo')::date as coorte
    from pessoas p
    left join campanha_participacoes cp on cp.workspace_id = p.workspace_id and cp.campanha_id = p_campanha and cp.pessoa_id = p.id
    where p.workspace_id = p_ws and (p_campanha is null or p.campanha_id = p_campanha)
      and (case when p_campanha is null then p.criado_em else coalesce(cp.entrou_em, p.criado_em) end) >= (p_ini::timestamp at time zone 'America/Sao_Paulo')
      and (case when p_campanha is null then p.criado_em else coalesce(cp.entrou_em, p.criado_em) end) < ((p_fim + 1)::timestamp at time zone 'America/Sao_Paulo')),
  pv as (
    select v.pessoa_id, min(v.data_venda at time zone 'America/Sao_Paulo') as primeira, sum(v.valor_liquido) as receita
    from vendas v where v.workspace_id = p_ws and v.status = 'aprovada' group by v.pessoa_id
  )
  select coalesce(jsonb_agg(jsonb_build_object('coorte', coorte, 'leads', leads, 'qualificados', qualificados, 'pesquisa', pesquisa,
      'c7', c7, 'c14', c14, 'c30', c30, 'c60', c60, 'c90', c90, 'clientes', clientes, 'receita', receita, 'min_idade', min_idade) order by coorte), '[]'::jsonb)
  into r
  from (
    select co.coorte, count(*) as leads, count(*) filter (where co.qualificacao = 'qualificado') as qualificados,
      count(*) filter (where co.pesquisa_respondida_em is not null) as pesquisa,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '7 days') as c7,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '14 days') as c14,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '30 days') as c30,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '60 days') as c60,
      count(*) filter (where pv.primeira is not null and pv.primeira <= co.ts + interval '90 days') as c90,
      count(pv.pessoa_id) as clientes, coalesce(sum(pv.receita), 0) as receita,
      (v_hoje - max(co.ts::date)) as min_idade
    from co left join pv on pv.pessoa_id = co.id group by co.coorte
  ) t;
  return r;
end $$;

notify pgrst, 'reload schema';
