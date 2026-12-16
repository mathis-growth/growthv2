-- Recebimento informado pela plataforma, separado do bruto e das comissões.
create or replace function public.marketing_faturamento_recebido(p_ws uuid, p_ini date, p_fim date, p_campanha uuid default null)
returns jsonb language plpgsql stable security invoker set search_path = public as $f$
declare resultado jsonb;
begin
  if public.pertence_ao_workspace(p_ws) is not true then raise exception 'Acesso negado'; end if;
  if p_ini is null or p_fim is null or p_fim < p_ini or p_fim - p_ini > 800 then raise exception 'Período inválido'; end if;
  select jsonb_build_object('recebido', coalesce(sum(case when jsonb_typeof(v.extras->'valor_liquido_arquivo') = 'number' then (v.extras->>'valor_liquido_arquivo')::numeric end),0),
    'informadas', count(*) filter (where jsonb_typeof(v.extras->'valor_liquido_arquivo') = 'number'),
    'sem_informacao', count(*) filter (where jsonb_typeof(v.extras->'valor_liquido_arquivo') is distinct from 'number'))
  into resultado from vendas v
  where v.workspace_id = p_ws and v.status = 'aprovada' and (p_campanha is null or v.campanha_id = p_campanha)
    and v.data_venda >= (p_ini::timestamp at time zone 'America/Sao_Paulo')
    and v.data_venda < ((p_fim + 1)::timestamp at time zone 'America/Sao_Paulo');
  return resultado;
end $f$;
revoke all on function public.marketing_faturamento_recebido(uuid,date,date,uuid) from public;
grant execute on function public.marketing_faturamento_recebido(uuid,date,date,uuid) to authenticated;
