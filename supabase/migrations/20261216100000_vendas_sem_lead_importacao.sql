-- Importa vendas sem exigir que o comprador já exista como lead/cliente.
-- Mantém a identidade bruta do comprador e evita rotinas CRM quando não há pessoa vinculada.

alter table public.vendas alter column pessoa_id drop not null;
alter table public.vendas add column if not exists comprador_nome text;

create or replace function public.vendas_antes_inserir() returns trigger
language plpgsql security definer set search_path = public as $function$
declare prazo int; pc uuid;
begin
  if (new.pessoa_id is not null and not exists (
        select 1 from pessoas where id = new.pessoa_id and workspace_id = new.workspace_id
      ))
     or not exists (select 1 from produtos where id = new.produto_id and workspace_id = new.workspace_id)
     or (new.plataforma_id is not null and not exists (
        select 1 from plataformas_venda where id = new.plataforma_id and workspace_id = new.workspace_id
      )) then
    raise exception 'Pessoa, produto e plataforma precisam pertencer ao mesmo workspace da venda';
  end if;
  if new.taxa_plataforma is null then
    new.taxa_plataforma := case when new.plataforma_id is null then 0
      else calcular_taxa_venda(new.produto_id, new.plataforma_id, new.forma_pagamento, new.valor_bruto) end;
  end if;
  if new.impostos is null then
    new.impostos := calcular_impostos(new.workspace_id, new.valor_bruto, new.taxa_plataforma);
  end if;
  new.valor_a_receber := new.valor_bruto - new.taxa_plataforma;
  new.valor_liquido := new.valor_a_receber - new.impostos;
  if new.data_prevista_recebimento is null then
    select prazo_recebimento_dias into prazo from plataforma_formas_pagamento
      where plataforma_id = new.plataforma_id and forma_pagamento = new.forma_pagamento;
    new.data_prevista_recebimento := (new.data_venda at time zone 'America/Sao_Paulo')::date + coalesce(prazo, 0);
  end if;
  if new.conta_bancaria_id is null then
    select id into new.conta_bancaria_id from contas_bancarias
      where workspace_id = new.workspace_id and padrao and ativa limit 1;
  end if;
  if new.campanha_id is null and new.pessoa_id is not null then
    select campanha_id into pc from pessoas where id = new.pessoa_id;
    new.campanha_id := pc;
  end if;
  return new;
end $function$;

create or replace function public.vendas_evidencia() returns trigger
language plpgsql security definer set search_path = public as $function$
begin
  if tg_op = 'INSERT' and new.pessoa_id is not null then
    select coalesce(new.comprador_email, p.email), coalesce(new.comprador_telefone, p.telefone), coalesce(new.comprador_nome, p.nome)
      into new.comprador_email, new.comprador_telefone, new.comprador_nome
      from pessoas p where p.id = new.pessoa_id;
  end if;
  if tg_op = 'UPDATE' then
    -- Evidências originais do comprador não mudam depois de gravadas.
    new.comprador_email := coalesce(old.comprador_email, new.comprador_email);
    new.comprador_telefone := coalesce(old.comprador_telefone, new.comprador_telefone);
    new.comprador_nome := coalesce(old.comprador_nome, new.comprador_nome);
    new.aprovada_em := coalesce(old.aprovada_em, new.aprovada_em);
  end if;
  if new.status = 'aprovada' and new.aprovada_em is null then
    new.aprovada_em := case when tg_op = 'INSERT' then coalesce(new.data_venda, now()) else now() end;
  end if;
  if new.status in ('reembolsada', 'chargeback') and new.reembolsada_em is null then new.reembolsada_em := now(); end if;
  if new.status = 'cancelada' and new.cancelada_em is null then new.cancelada_em := now(); end if;
  return new;
end $function$;

create or replace function public.processar_venda(p_venda uuid) returns uuid
language plpgsql security definer set search_path = public as $function$
declare v vendas; pr produtos; l uuid; r regras_contabilizacao;
begin
  select * into v from vendas where id = p_venda for update;
  if not found then raise exception 'Venda % não encontrada', p_venda; end if;
  if not pode_editar(v.workspace_id, '{vendas,fin}'::text[]) then raise exception 'Sem permissão para esta operação neste módulo'; end if;
  if v.status <> 'aprovada' then raise exception 'Só vendas aprovadas geram partidas'; end if;
  select id into l from lancamentos where origem_tipo = 'venda' and origem_id = v.id;
  if l is not null then return l; end if;

  select * into pr from produtos where id = v.produto_id;
  insert into lancamentos (workspace_id, data_fato, descricao, origem_tipo, origem_id)
  values (v.workspace_id, (v.data_venda at time zone 'America/Sao_Paulo')::date,
          'Venda: ' || pr.nome || case when v.comprador_nome is not null then ' · ' || v.comprador_nome else '' end, 'venda', v.id)
  returning id into l;

  r := _regra(v.workspace_id, 'venda_receita');
  perform _partida(l, v.workspace_id, r.conta_debito_id, pr.centro_custo_id, 'D', v.valor_bruto);
  perform _partida(l, v.workspace_id, r.conta_credito_id, pr.centro_custo_id, 'C', v.valor_bruto);
  if v.taxa_plataforma > 0 then
    r := _regra(v.workspace_id, 'venda_taxa_plataforma');
    perform _partida(l, v.workspace_id, r.conta_debito_id, pr.centro_custo_id, 'D', v.taxa_plataforma);
    perform _partida(l, v.workspace_id, r.conta_credito_id, pr.centro_custo_id, 'C', v.taxa_plataforma);
  end if;
  if v.impostos > 0 then
    r := _regra(v.workspace_id, 'venda_imposto');
    perform _partida(l, v.workspace_id, r.conta_debito_id, pr.centro_custo_id, 'D', v.impostos);
    perform _partida(l, v.workspace_id, r.conta_credito_id, pr.centro_custo_id, 'C', v.impostos);
  end if;
  insert into contas_receber (workspace_id, venda_id, valor, vencimento, conta_bancaria_id)
  values (v.workspace_id, v.id, v.valor_a_receber, v.data_prevista_recebimento, v.conta_bancaria_id);

  if v.pessoa_id is not null then
    update pessoas set
      status_funil = 'cliente', status_cliente = 'ativo', convertido_em = coalesce(convertido_em, now()),
      etapa_kanban_id = coalesce((select id from etapas_kanban where workspace_id = v.workspace_id and quadro = 'leads' and nome = 'Cliente'), etapa_kanban_id)
    where id = v.pessoa_id;
    insert into alunos (workspace_id, pessoa_id, produto_id, venda_id, tag, etapa_kanban_id)
    values (v.workspace_id, v.pessoa_id, v.produto_id, v.id, pr.tag,
      (select id from etapas_kanban where workspace_id = v.workspace_id and quadro = 'alunos' order by ordem limit 1))
    on conflict (venda_id) do nothing;
  end if;
  return l;
end $function$;

create or replace function public.atd_tx_venda_aprovada() returns trigger
language plpgsql security definer set search_path = public, pg_catalog as $function$
declare cfg jsonb; ctx jsonb; email_flow text;
begin
  if new.status <> 'aprovada' or (tg_op = 'UPDATE' and old.status = 'aprovada') or new.pessoa_id is null then return new; end if;
  select p.extras->'mensagem_venda', p.extras->>'email_automacao_venda_id',
    jsonb_build_object('produto', p.nome, 'campanha', c.nome,
      'valor_venda', to_char(new.valor_bruto, 'FM999999990D00'),
      'data_venda', to_char(new.data_venda at time zone 'America/Sao_Paulo', 'DD/MM/YYYY'))
    into cfg, email_flow, ctx
    from public.produtos p left join public.campanhas c on c.id = new.campanha_id
    where p.id = new.produto_id and p.workspace_id = new.workspace_id;
  perform public._atd_tx_enfileirar(new.workspace_id, new.pessoa_id, 'venda', new.id, cfg, coalesce(ctx, '{}'::jsonb));
  perform public._atd_email_automacao_enfileirar(new.workspace_id, new.pessoa_id, email_flow, 'venda', new.id, coalesce(ctx, '{}'::jsonb));
  return new;
end $function$;

create or replace function public.vendas_cria_projeto() returns trigger
language plpgsql security definer set search_path = public as $function$
begin
  if new.status = 'aprovada' and new.pessoa_id is not null and (tg_op = 'INSERT' or old.status is distinct from 'aprovada') then
    perform projeto_do_produto(new.workspace_id, new.pessoa_id, new.produto_id, null, new.id, (new.data_venda at time zone 'America/Sao_Paulo')::date);
  end if;
  return null;
end $function$;

create or replace function public.toque_trg_venda() returns trigger
language plpgsql security definer set search_path = public as $function$
declare v_antes boolean;
begin
  if new.status = 'aprovada' and new.pessoa_id is not null and (tg_op = 'INSERT' or old.status is distinct from 'aprovada') then
    v_antes := exists (select 1 from vendas b where b.pessoa_id = new.pessoa_id and b.status = 'aprovada' and b.id <> new.id and b.data_venda < new.data_venda)
      or exists (select 1 from contratos k where k.pessoa_id = new.pessoa_id and k.ativado_em is not null and k.status in ('ativo', 'encerrado') and k.ativado_em < new.data_venda);
    perform toque_registrar(new.workspace_id, new.pessoa_id, new.data_venda, case when v_antes then 'recompra' else 'compra' end,
      coalesce(new.canal_fechamento, new.utm_source), new.campanha_id,
      coalesce((select nome from produtos where id = new.produto_id), 'Compra'), new.utm_source, new.utm_medium, new.utm_campaign, new.utm_content, 'vendas', new.id);
  end if;
  return null;
end $function$;

create or replace function public.vendas_mover_jornada() returns trigger
language plpgsql security definer set search_path = public as $function$
begin
  if new.status = 'aprovada' and new.pessoa_id is not null and (tg_op = 'INSERT' or old.status is distinct from 'aprovada') then
    update pessoa_funil pf set etapa_id = c.id
    from funil_etapas c join funis fu on fu.id = c.funil_id
    where pf.pessoa_id = new.pessoa_id and pf.funil_id = c.funil_id and c.tipo = 'compra'
      and (fu.produto_id is null or fu.produto_id = new.produto_id) and pf.etapa_id <> c.id;
  end if;
  return null;
end $function$;
