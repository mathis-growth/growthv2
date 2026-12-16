-- Vendas importadas sem plataforma ainda podem ser conciliadas pelo ID exato.
-- IDs duplicados continuam bloqueados pela verificação de ambiguidade.
do $m$
declare def text; antigo text := 'select v.id, ''vendas''::text origem from vendas v join plataformas_venda p on p.id = v.plataforma_id';
  novo text := 'select v.id, ''vendas''::text origem from vendas v left join plataformas_venda p on p.id = v.plataforma_id';
  filtro text := 'lower(trim(p.nome)) = lower(trim(p_plataforma)) and v.id_externo = ext';
  novo_filtro text := '(v.plataforma_id is null or lower(trim(p.nome)) = lower(trim(p_plataforma))) and v.id_externo = ext';
begin
  select pg_get_functiondef('public.importar_reembolsos(uuid,text,jsonb,boolean)'::regprocedure) into def;
  if position(novo in def)>0 and position(novo_filtro in def)>0 then return; end if;
  if position(antigo in def)=0 or position(filtro in def)=0 then raise exception 'Definição de importar_reembolsos incompatível'; end if;
  execute replace(replace(def,antigo,novo),filtro,novo_filtro);
end $m$;
