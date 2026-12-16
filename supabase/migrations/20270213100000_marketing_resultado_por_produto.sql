create or replace function public.marketing_resultado_por_produto(
  p_ws uuid, p_campanha uuid default null, p_ini date default null, p_fim date default null
) returns jsonb language plpgsql stable security invoker set search_path = public as $f$
declare resultado jsonb;
begin
  if public.pertence_ao_workspace(p_ws) is not true then raise exception 'Acesso negado'; end if;
  if p_ini is not null and p_fim is not null and p_fim < p_ini then raise exception 'Período inválido'; end if;
  with fatos as (
    select coalesce(nullif(trim(p.nome),''),'Produto não informado') nome, v.status,
      (v.data_venda at time zone 'America/Sao_Paulo')::date dia,
      (v.reembolsada_em at time zone 'America/Sao_Paulo')::date reembolso,
      v.valor_bruto bruto,
      case when jsonb_typeof(v.extras->'valor_liquido_arquivo')='number' then (v.extras->>'valor_liquido_arquivo')::numeric end liquido,
      0 prioridade
    from vendas v left join produtos p on p.id=v.produto_id and p.workspace_id=p_ws
    where v.workspace_id=p_ws and (p_campanha is null or v.campanha_id=p_campanha) and v.status in ('aprovada','reembolsada','chargeback')
    union all
    select coalesce(nullif(trim(h.produto),''),'Produto não informado'), h.status, h.data_venda, h.reembolsada_em, h.valor, null::numeric, 1
    from vendas_historicas h where h.workspace_id=p_ws and (p_campanha is null or h.campanha_id=p_campanha)
      and h.status in ('aprovada','reembolsada','chargeback')
  ), marcados as (
    select *, translate(lower(regexp_replace(nome,'\s+',' ','g')),'áàâãäéèêëíìîïóòôõöúùûüç','aaaaaeeeeiiiiooooouuuuc') chave,
      (p_ini is null or dia>=p_ini) and (p_fim is null or dia<=p_fim) venda_periodo,
      (p_ini is null or reembolso>=p_ini) and (p_fim is null or reembolso<=p_fim) reembolso_periodo
    from fatos
  ), grupos as (
    select chave, coalesce(max(nome) filter(where prioridade=1),max(nome)) produto,
      count(*) filter(where status='aprovada' and venda_periodo) vendas,
      coalesce(sum(bruto) filter(where status='aprovada' and venda_periodo),0) bruto,
      sum(liquido) filter(where status='aprovada' and venda_periodo) liquido,
      count(liquido) filter(where status='aprovada' and venda_periodo) com_liquido,
      count(*) filter(where status='reembolsada' and reembolso_periodo) reembolsos,
      coalesce(sum(bruto) filter(where status='reembolsada' and reembolso_periodo),0) valor_reembolsado,
      count(*) filter(where status='chargeback' and reembolso_periodo) chargebacks,
      coalesce(sum(bruto) filter(where status='chargeback' and reembolso_periodo),0) valor_chargeback
    from marcados group by chave
  ) select coalesce(jsonb_agg(to_jsonb(g)-'chave' order by g.bruto desc,g.produto),'[]'::jsonb) into resultado
    from grupos g where g.vendas+g.reembolsos+g.chargebacks>0;
  return resultado;
end $f$;
revoke all on function public.marketing_resultado_por_produto(uuid,uuid,date,date) from public, anon;
grant execute on function public.marketing_resultado_por_produto(uuid,uuid,date,date) to authenticated;
