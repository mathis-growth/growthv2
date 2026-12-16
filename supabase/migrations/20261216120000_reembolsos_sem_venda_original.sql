-- Registra reembolsos integrais documentados sem criar uma venda aprovada.
create or replace function public.importar_reembolsos_historicos(
  p_ws uuid, p_plataforma text, p_campanha uuid, p_linhas jsonb, p_simular boolean default true
) returns jsonb language plpgsql security definer set search_path = public as $f$
declare l jsonb; ext text; dv date; dr date; valor numeric; lote uuid; n int := 0; ignorados int := 0;
  avisos jsonb := '[]'; vistos text[] := '{}'; i int := 0; motivo text; total numeric := 0;
begin
  if pode_editar(p_ws, '{adm,vendas}'::text[]) is not true then raise exception 'Sem permissão'; end if;
  if nullif(trim(p_plataforma),'') is null or not exists(select 1 from campanhas where id=p_campanha and workspace_id=p_ws) then raise exception 'Informe uma plataforma e campanha válidas'; end if;
  if jsonb_typeof(p_linhas) is distinct from 'array' or jsonb_array_length(p_linhas) not between 1 and 5000 then raise exception 'Informe de 1 a 5.000 linhas'; end if;
  if not p_simular then
    perform pg_advisory_xact_lock(hashtextextended(p_ws::text || ':' || lower(trim(p_plataforma)), 0));
  end if;
  for l in select * from jsonb_array_elements(p_linhas) loop
    i := i+1; motivo := null; ext := nullif(trim(l->>'id_externo'),'');
    begin dv := nullif(l->>'data_venda','')::date; exception when others then dv := null; end;
    begin dr := nullif(l->>'data','')::date; exception when others then dr := null; end;
    begin valor := nullif(l->>'bruto','')::numeric; exception when others then valor := null; end;
    if ext is null then motivo := 'ID ausente';
    elsif ext = any(vistos) then motivo := 'ID repetido no arquivo';
    elsif dv is null or dr is null or dr < dv or dr > (now() at time zone 'America/Sao_Paulo')::date then motivo := 'Datas inválidas';
    elsif valor is null or valor <= 0 then motivo := 'Valor bruto inválido';
    elsif exists(select 1 from vendas where workspace_id=p_ws and id_externo=ext) or exists(select 1 from vendas_historicas where workspace_id=p_ws and id_externo=ext) then motivo := 'ID já cadastrado; use a conciliação';
    else
      if not p_simular then
        if lote is null then
          insert into importacoes_historico(workspace_id,plataforma,arquivo,linhas) values(p_ws,trim(p_plataforma),'Reembolsos sem venda original',jsonb_array_length(p_linhas)) returning id into lote;
        end if;
        insert into vendas_historicas(workspace_id,lote_id,campanha_id,produto,plataforma,data_venda,valor,status,id_externo,reembolsada_em)
          values(p_ws,lote,p_campanha,nullif(l->>'produto',''),trim(p_plataforma),dv,valor,'reembolsada',ext,dr);
      end if;
      n := n+1; total := total+valor;
    end if;
    if ext is not null then vistos := array_append(vistos,ext); end if;
    if motivo is not null then ignorados := ignorados+1; avisos := avisos || jsonb_build_array(jsonb_build_object('linha',i,'motivo',motivo)); end if;
  end loop;
  if lote is not null then update importacoes_historico set vendas=n,ignoradas=i-n where id=lote; end if;
  return jsonb_build_object('aplicados',n,'ignorados',ignorados,'valor',total,'avisos',avisos);
end $f$;
revoke all on function public.importar_reembolsos_historicos(uuid,text,uuid,jsonb,boolean) from public, anon;
grant execute on function public.importar_reembolsos_historicos(uuid,text,uuid,jsonb,boolean) to authenticated;
