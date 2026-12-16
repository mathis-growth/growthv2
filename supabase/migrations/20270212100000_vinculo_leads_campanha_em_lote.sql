-- Substitui o vínculo Lead a Lead por operações em conjunto para evitar timeout
-- ao importar milhares de contatos existentes.
create or replace function public.importar_leads_vincular_campanha(p_campanha uuid, p_itens jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  c campanhas%rowtype;
  n_vinculados integer := 0;
  n_atualizados integer := 0;
begin
  if jsonb_typeof(p_itens) <> 'array' then raise exception 'A lista de Leads precisa ser um array.'; end if;
  select * into c from campanhas where id = p_campanha;
  if not found then raise exception 'Campanha não encontrada.'; end if;
  if not pode_editar(c.workspace_id, '{mkt}'::text[]) then raise exception 'Sem permissão para importar Leads nesta campanha.'; end if;

  -- Só preenche a campanha principal quando vazia. Leads já ligados a outra campanha
  -- continuam preservados, mas podem ter uma participação na campanha importada.
  with itens as (
    select distinct nullif(value->>'pessoa_id', '')::uuid as pessoa_id
    from jsonb_array_elements(p_itens)
    where nullif(value->>'pessoa_id', '') is not null
  )
  update pessoas p set campanha_id = c.id
  from itens i
  where p.id = i.pessoa_id and p.workspace_id = c.workspace_id and p.campanha_id is null;
  get diagnostics n_vinculados = row_count;

  -- Um único registro por pessoa evita que ON CONFLICT tente atualizar a mesma linha
  -- duas vezes dentro da mesma instrução. Mantém a última data recebida, como o loop antigo.
  with itens as (
    select (x.value->>'pessoa_id')::uuid as pessoa_id,
      nullif(x.value->>'entrou_em', '')::timestamptz as data_origem,
      x.ordinality as ordem
    from jsonb_array_elements(p_itens) with ordinality as x(value, ordinality)
    where nullif(x.value->>'pessoa_id', '') is not null
  ), escolha as (
    select distinct on (i.pessoa_id) i.pessoa_id, i.data_origem
    from itens i order by i.pessoa_id, i.ordem desc
  )
  insert into campanha_participacoes (
    workspace_id, campanha_id, pessoa_id, entrou_em, era_aluno, era_cliente,
    canal, campanha_canal_id, utm_source, utm_medium, utm_campaign, utm_content,
    tentativas, ultima_tentativa_em
  )
  select p.workspace_id, c.id, p.id, coalesce(i.data_origem, p.criado_em),
    exists (select 1 from alunos a where a.pessoa_id = p.id and a.entrou_em <= coalesce(i.data_origem, p.criado_em)
      and (a.saiu_em is null or a.saiu_em > coalesce(i.data_origem, p.criado_em))),
    exists (select 1 from vendas v where v.pessoa_id = p.id and v.status = 'aprovada' and v.data_venda < coalesce(i.data_origem, p.criado_em)),
    p.canal_origem,
    (select cc.id from campanha_canais cc where cc.workspace_id = p.workspace_id and cc.campanha_id = c.id and cc.utm_campaign = p.utm_campaign limit 1),
    p.utm_source, p.utm_medium, p.utm_campaign, p.utm_content, 1, coalesce(i.data_origem, p.criado_em)
  from escolha i
  join pessoas p on p.id = i.pessoa_id and p.workspace_id = c.workspace_id and p.campanha_id = c.id
  on conflict (campanha_id, pessoa_id) do nothing;

  with itens as (
    select (x.value->>'pessoa_id')::uuid as pessoa_id,
      nullif(x.value->>'entrou_em', '')::timestamptz as data_origem,
      x.ordinality as ordem
    from jsonb_array_elements(p_itens) with ordinality as x(value, ordinality)
    where nullif(x.value->>'pessoa_id', '') is not null and nullif(x.value->>'entrou_em', '') is not null
  ), escolha as (
    select distinct on (i.pessoa_id) i.pessoa_id, i.data_origem
    from itens i order by i.pessoa_id, i.ordem desc
  )
  update campanha_participacoes cp set entrou_em = i.data_origem
  from escolha i
  where cp.campanha_id = c.id and cp.pessoa_id = i.pessoa_id and cp.entrou_em is distinct from i.data_origem;

  select count(*)::integer into n_atualizados
  from jsonb_array_elements(p_itens) x(value)
  join pessoas p on p.id = nullif(x.value->>'pessoa_id', '')::uuid and p.workspace_id = c.workspace_id and p.campanha_id = c.id
  where nullif(x.value->>'entrou_em', '') is not null;

  return jsonb_build_object('vinculados', n_vinculados, 'datas_atualizadas', n_atualizados);
end $$;

revoke all on function public.importar_leads_vincular_campanha(uuid, jsonb) from public, anon;
grant execute on function public.importar_leads_vincular_campanha(uuid, jsonb) to authenticated;

-- Reutiliza o toque de captura automático criado ao vincular um Lead sem campanha,
-- evitando contar duas vezes a mesma linha de importação. Inscrições de arquivos
-- diferentes continuam sendo eventos separados.
create or replace function public.importar_inscricoes_campanha(p_campanha uuid, p_itens jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  c campanhas%rowtype;
  item jsonb;
  candidatos uuid[];
  pid uuid;
  em_evento timestamptz;
  evento_existente uuid;
  toque_existente uuid;
  inseridas integer := 0;
  sem_match integer := 0;
  ambiguas integer := 0;
  ja_existiam integer := 0;
begin
  if jsonb_typeof(p_itens) <> 'array' then raise exception 'As inscrições precisam ser enviadas em uma lista.'; end if;
  select * into c from campanhas where id = p_campanha;
  if not found or not pode_editar(c.workspace_id, '{mkt}'::text[]) then raise exception 'Sem permissão para registrar inscrições nesta campanha.'; end if;

  for item in select value from jsonb_array_elements(p_itens) loop
    if nullif(item->>'evento_key', '') is null then continue; end if;
    select array_agg(x.id) into candidatos from (
      select distinct p.id from pessoas p
      where p.workspace_id = c.workspace_id and (
        (nullif(item->>'email', '') is not null and p.email_norm = norm_email(item->>'email')) or
        (nullif(item->>'telefone', '') is not null and p.telefone_norm = norm_fone(item->>'telefone'))
      ) limit 2
    ) x;
    if coalesce(cardinality(candidatos), 0) = 0 then sem_match := sem_match + 1; continue; end if;
    if cardinality(candidatos) > 1 then ambiguas := ambiguas + 1; continue; end if;
    pid := candidatos[1];
    em_evento := coalesce(nullif(item->>'inscrito_em', '')::timestamptz, now());

    select id into evento_existente from campanha_inscricoes
      where campanha_id = c.id and evento_key = item->>'evento_key';
    if evento_existente is not null then ja_existiam := ja_existiam + 1; continue; end if;

    select ci.id into toque_existente
    from campanha_inscricoes ci
    join pessoa_toques t on t.id = ci.ref_id
    where ci.campanha_id = c.id and ci.pessoa_id = pid and ci.evento_key like 'toque:%'
      and ci.origem = 'importacao' and ci.inscrito_em = em_evento
      and t.ref_tabela = 'pessoas' and t.ref_id = pid and t.origem = 'importacao'
    order by ci.id limit 1;

    if toque_existente is not null then
      update campanha_inscricoes set evento_key = item->>'evento_key',
        canal = coalesce(nullif(item->>'canal', ''), nullif(item->>'utm_source', '')),
        utm_source = nullif(item->>'utm_source', ''), utm_medium = nullif(item->>'utm_medium', ''),
        utm_campaign = nullif(item->>'utm_campaign', ''), utm_content = nullif(item->>'utm_content', '')
      where id = toque_existente;
      inseridas := inseridas + 1;
      continue;
    end if;

    insert into campanha_participacoes (
      workspace_id, campanha_id, pessoa_id, entrou_em, era_aluno, era_cliente,
      canal, campanha_canal_id, utm_source, utm_medium, utm_campaign, utm_content,
      tentativas, ultima_tentativa_em
    ) select c.workspace_id, c.id, p.id, em_evento,
      exists (select 1 from alunos a where a.pessoa_id = p.id and a.entrou_em <= em_evento and (a.saiu_em is null or a.saiu_em > em_evento)),
      exists (select 1 from vendas v where v.pessoa_id = p.id and v.status = 'aprovada' and v.data_venda < em_evento),
      coalesce(nullif(item->>'canal', ''), nullif(item->>'utm_source', '')),
      (select cc.id from campanha_canais cc where cc.workspace_id = c.workspace_id and cc.campanha_id = c.id and cc.utm_campaign = nullif(item->>'utm_campaign', '') limit 1),
      nullif(item->>'utm_source', ''), nullif(item->>'utm_medium', ''), nullif(item->>'utm_campaign', ''), nullif(item->>'utm_content', ''),
      1, em_evento
    from pessoas p where p.id = pid
    on conflict (campanha_id, pessoa_id) do nothing;

    insert into campanha_inscricoes (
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

notify pgrst, 'reload schema';
