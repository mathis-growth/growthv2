-- Registra cada evento de inscrição de forma auditável e mantém a origem de cada tentativa.
-- Campanha_participacoes continua sendo a relação única Lead ↔ campanha.

create table if not exists public.campanha_inscricoes (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  campanha_id uuid not null references public.campanhas(id) on delete cascade,
  pessoa_id uuid not null references public.pessoas(id) on delete cascade,
  evento_key text not null,
  inscrito_em timestamptz not null default now(),
  canal text,
  origem text,
  utm_source text,
  utm_medium text,
  utm_campaign text,
  utm_content text,
  ref_tabela text,
  ref_id uuid,
  unique (campanha_id, evento_key)
);

create index if not exists campanha_inscricoes_ws_camp_data
  on public.campanha_inscricoes (workspace_id, campanha_id, inscrito_em);
create index if not exists campanha_inscricoes_pessoa
  on public.campanha_inscricoes (campanha_id, pessoa_id, inscrito_em);

alter table public.campanha_inscricoes enable row level security;
drop policy if exists campanha_inscricoes_ler on public.campanha_inscricoes;
create policy campanha_inscricoes_ler on public.campanha_inscricoes
  for select to authenticated
  using (pertence_ao_workspace(workspace_id) and perm(workspace_id, 'ler', '{mkt,vendas,gro}'::text[]));
revoke all on public.campanha_inscricoes from anon, authenticated;
grant select on public.campanha_inscricoes to authenticated;

-- Toques de entrada/captura já guardam canal e UTMs; espelhamos cada um como inscrição.
create or replace function public.campanha_inscricao_toque_trg()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.campanha_id is null or new.tipo not in ('entrada', 'captura') then return new; end if;
  insert into public.campanha_inscricoes (
    workspace_id, campanha_id, pessoa_id, evento_key, inscrito_em, canal, origem,
    utm_source, utm_medium, utm_campaign, utm_content, ref_tabela, ref_id
  ) values (
    new.workspace_id, new.campanha_id, new.pessoa_id, 'toque:' || new.id::text, new.em, new.canal, new.origem,
    new.utm_source, new.utm_medium, new.utm_campaign, new.utm_content, 'pessoa_toques', new.id
  ) on conflict (campanha_id, evento_key) do nothing;
  return new;
end $$;
revoke all on function public.campanha_inscricao_toque_trg() from public, anon, authenticated;
drop trigger if exists campanha_inscricao_toque_t on public.pessoa_toques;
create trigger campanha_inscricao_toque_t after insert on public.pessoa_toques
  for each row execute function public.campanha_inscricao_toque_trg();

-- Linhas de importação são eventos idempotentes: a mesma linha/arquivo não duplica
-- no reprocessamento, enquanto linhas distintas da mesma pessoa contam como inscrições.
create or replace function public.importar_inscricoes_campanha(p_campanha uuid, p_itens jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  c public.campanhas%rowtype;
  item jsonb;
  candidatos uuid[];
  pid uuid;
  em_evento timestamptz;
  inseridas integer := 0;
  sem_match integer := 0;
  ambiguas integer := 0;
  ja_existiam integer := 0;
begin
  if jsonb_typeof(p_itens) <> 'array' then raise exception 'As inscrições precisam ser enviadas em uma lista.'; end if;
  select * into c from public.campanhas where id = p_campanha;
  if not found or not pode_editar(c.workspace_id, '{mkt}'::text[]) then raise exception 'Sem permissão para registrar inscrições nesta campanha.'; end if;

  for item in select value from jsonb_array_elements(p_itens) loop
    if nullif(item->>'evento_key', '') is null then continue; end if;
    select array_agg(x.id) into candidatos from (
      select distinct p.id from public.pessoas p
      where p.workspace_id = c.workspace_id and (
        (nullif(item->>'email', '') is not null and p.email_norm = norm_email(item->>'email')) or
        (nullif(item->>'telefone', '') is not null and p.telefone_norm = norm_fone(item->>'telefone'))
      ) limit 2
    ) x;
    if coalesce(cardinality(candidatos), 0) = 0 then sem_match := sem_match + 1; continue; end if;
    if cardinality(candidatos) > 1 then ambiguas := ambiguas + 1; continue; end if;
    pid := candidatos[1];
    em_evento := coalesce(nullif(item->>'inscrito_em', '')::timestamptz, now());

    update public.pessoas set campanha_id = c.id
      where id = pid and workspace_id = c.workspace_id and campanha_id is null;

    insert into public.campanha_participacoes (
      workspace_id, campanha_id, pessoa_id, entrou_em, era_aluno, era_cliente,
      canal, campanha_canal_id, utm_source, utm_medium, utm_campaign, utm_content,
      tentativas, ultima_tentativa_em
    ) select c.workspace_id, c.id, p.id, em_evento,
      exists (select 1 from public.alunos a where a.pessoa_id = p.id and a.entrou_em <= em_evento and (a.saiu_em is null or a.saiu_em > em_evento)),
      exists (select 1 from public.vendas v where v.pessoa_id = p.id and v.status = 'aprovada' and v.data_venda < em_evento),
      coalesce(nullif(item->>'canal', ''), nullif(item->>'utm_source', '')),
      (select cc.id from public.campanha_canais cc where cc.workspace_id = c.workspace_id and cc.campanha_id = c.id and cc.utm_campaign = nullif(item->>'utm_campaign', '') limit 1),
      nullif(item->>'utm_source', ''), nullif(item->>'utm_medium', ''), nullif(item->>'utm_campaign', ''), nullif(item->>'utm_content', ''),
      1, em_evento
    from public.pessoas p where p.id = pid
    on conflict (campanha_id, pessoa_id) do nothing;

    insert into public.campanha_inscricoes (
      workspace_id, campanha_id, pessoa_id, evento_key, inscrito_em, canal, origem,
      utm_source, utm_medium, utm_campaign, utm_content, ref_tabela
    ) values (
      c.workspace_id, c.id, pid, item->>'evento_key', em_evento,
      coalesce(nullif(item->>'canal', ''), nullif(item->>'utm_source', '')), 'importacao',
      nullif(item->>'utm_source', ''), nullif(item->>'utm_medium', ''), nullif(item->>'utm_campaign', ''),
      nullif(item->>'utm_content', ''), 'importacao_leads'
    ) on conflict (campanha_id, evento_key) do nothing;
    if found then inseridas := inseridas + 1; else ja_existiam := ja_existiam + 1; end if;
  end loop;

  return jsonb_build_object('inscricoes_registradas', inseridas, 'ja_registradas', ja_existiam,
    'sem_contato_correspondente', sem_match, 'ambiguas', ambiguas);
end $$;
revoke all on function public.importar_inscricoes_campanha(uuid, jsonb) from public, anon;
grant execute on function public.importar_inscricoes_campanha(uuid, jsonb) to authenticated;

-- Backfill seguro: evento_key derivada do id do toque torna a carga repetível.
insert into public.campanha_inscricoes (
  workspace_id, campanha_id, pessoa_id, evento_key, inscrito_em, canal, origem,
  utm_source, utm_medium, utm_campaign, utm_content, ref_tabela, ref_id
)
select workspace_id, campanha_id, pessoa_id, 'toque:' || id::text, em, canal, origem,
       utm_source, utm_medium, utm_campaign, utm_content, 'pessoa_toques', id
from public.pessoa_toques
where campanha_id is not null and tipo in ('entrada', 'captura')
on conflict (campanha_id, evento_key) do nothing;

-- O painel distingue inscrições, contatos únicos e tentativas repetidas. Eventos antigos
-- sem toque continuam contabilizados, mas aparecem explicitamente como origem desconhecida.
create or replace function public.campanha_captacao(p_campanha uuid)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare c public.campanhas; r jsonb;
begin
  select * into c from public.campanhas where id = p_campanha;
  if not found or not pertence_ao_workspace(c.workspace_id) then raise exception 'Campanha não encontrada'; end if;

  with base as (
    select cp.*, pe.qualificacao,
      coalesce(ev.qtd, 0) as eventos_rastreados,
      greatest(cp.tentativas, coalesce(ev.qtd, 0)) as inscricoes_contabilizadas
    from public.campanha_participacoes cp
    join public.pessoas pe on pe.id = cp.pessoa_id
    left join lateral (
      select count(*)::integer as qtd from public.campanha_inscricoes ci
      where ci.campanha_id = cp.campanha_id and ci.pessoa_id = cp.pessoa_id
    ) ev on true
    where cp.campanha_id = c.id
  ), eventos_ordenados as (
    select ci.*,
      row_number() over (partition by ci.campanha_id, ci.pessoa_id order by ci.inscrito_em, ci.id) as ordem_pessoa
    from public.campanha_inscricoes ci where ci.campanha_id = c.id
  ), origens_eventos as (
    select coalesce(nullif(utm_source, ''), nullif(canal, ''), nullif(origem, ''), 'sem origem') as fonte,
      coalesce(nullif(utm_medium, ''), '—') as meio,
      coalesce(nullif(utm_campaign, ''), '—') as utm_campanha,
      count(*)::integer as inscricoes,
      count(distinct pessoa_id)::integer as leads_unicos,
      count(*) filter (where ordem_pessoa > 1)::integer as reinscricoes
    from eventos_ordenados group by 1, 2, 3
  ), sem_origem as (
    select coalesce(sum(greatest(b.inscricoes_contabilizadas - b.eventos_rastreados, 0)), 0)::integer as inscricoes,
      count(*) filter (where b.eventos_rastreados = 0 and b.inscricoes_contabilizadas > 0)::integer as leads_unicos,
      coalesce(sum(case when b.eventos_rastreados > 0
        then greatest(b.inscricoes_contabilizadas - b.eventos_rastreados, 0)
        else greatest(b.inscricoes_contabilizadas - 1, 0) end), 0)::integer as reinscricoes
    from base b
  ), fontes as (
    select fonte, meio, utm_campanha, inscricoes, leads_unicos, reinscricoes from origens_eventos
    union all
    select 'Origem não registrada', '—', '—', s.inscricoes, s.leads_unicos, s.reinscricoes
    from sem_origem s where s.inscricoes > 0
  )
  select jsonb_build_object(
    'leads', (select count(*) from base),
    'tentativas', coalesce((select sum(inscricoes_contabilizadas) from base), 0),
    'repetidas', coalesce((select sum(inscricoes_contabilizadas - 1) from base), 0),
    'leads_com_repeticao', (select count(*) from base where inscricoes_contabilizadas > 1),
    'taxa_duplicidade', case when coalesce((select sum(inscricoes_contabilizadas) from base), 0) > 0
      then round(coalesce((select sum(inscricoes_contabilizadas - 1) from base), 0)::numeric * 100 /
        (select sum(inscricoes_contabilizadas) from base), 1) end,
    'alunos', (select count(*) from base where era_aluno),
    'nao_alunos', (select count(*) from base where not era_aluno),
    'ja_clientes', (select count(*) from base where era_cliente),
    'qualificados', (select count(*) from base where qualificacao = 'qualificado'),
    'por_canal', coalesce((select jsonb_agg(x order by x.leads desc) from (
      select coalesce(b.canal, 'sem origem') as canal, b.temperatura, count(*)::integer as leads,
        coalesce(sum(b.inscricoes_contabilizadas - 1), 0)::integer as repetidas,
        count(*) filter (where b.qualificacao = 'qualificado')::integer as qualificados,
        count(*) filter (where b.era_aluno)::integer as alunos
      from base b group by 1, 2
    ) x), '[]'::jsonb),
    'por_origem_inscricao', coalesce((select jsonb_agg(to_jsonb(f) order by f.inscricoes desc, f.fonte)
      from fontes f), '[]'::jsonb)
  ) into r;
  return r;
end $$;
revoke execute on function public.campanha_captacao(uuid) from public, anon;
grant execute on function public.campanha_captacao(uuid) to authenticated, service_role;

notify pgrst, 'reload schema';
