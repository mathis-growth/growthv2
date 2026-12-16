-- Importação de relatórios do Gerenciador de Anúncios, inclusive por período.
create or replace function public.importar_meta_relatorio(
  p_ws uuid, p_campanha_canal uuid, p_motivo text, p_just text, p_arquivo text,
  p_hash text, p_linhas jsonb, p_simular boolean default true, p_ratear boolean default false
) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  r jsonb; cc campanha_canais; ini date; fim date; d date; dias int; i int;
  custo numeric; imp bigint; cli bigint; lp bigint; alc bigint; chave text; aid uuid;
  lote uuid; minimo date; maximo date; total numeric := 0; imp_total bigint := 0;
  n int := 0; expandido bigint := 0; estimado boolean := false; resumo jsonb;
begin
  select * into cc from campanha_canais where id=p_campanha_canal and workspace_id=p_ws;
  if not found then raise exception 'Campanha e canal não encontrados'; end if;
  if lower(coalesce(cc.canal,'')) not like '%meta%' and lower(coalesce(cc.canal,'')) not like '%facebook%' and lower(coalesce(cc.canal,'')) not like '%instagram%' then
    raise exception 'Selecione um canal Meta Ads da campanha';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(p_campanha_canal::text, 0));
  perform _importacao_checa(p_ws, 'anuncios', 'trafego', p_campanha_canal, p_motivo, p_just, p_hash);
  if jsonb_typeof(p_linhas) is distinct from 'array' or jsonb_array_length(p_linhas) not between 1 and 5000 then
    raise exception 'Informe de 1 a 5.000 linhas';
  end if;
  for r in select * from jsonb_array_elements(p_linhas) loop
    n := n+1;
    begin
      ini := (r->>'inicio')::date; fim := (r->>'fim')::date;
      custo := (r->>'custo')::numeric; imp := (r->>'impressoes')::bigint;
      cli := (r->>'cliques')::bigint; lp := coalesce((r->>'pagina')::bigint,0);
      alc := nullif(r->>'alcance','')::bigint;
    exception when others then raise exception 'Linha % com data ou número inválido', n;
    end;
    if ini is null or fim is null or fim<ini or fim>(now() at time zone 'America/Sao_Paulo')::date
      or custo is null or imp is null or cli is null or least(custo,imp,cli,lp)<0
      or cli>imp or lp>cli or (alc is not null and (alc<0 or alc>imp))
      or nullif(trim(r->>'anuncio'),'') is null or nullif(trim(r->>'campanha'),'') is null then
      raise exception 'Linha % com período, nome ou métricas inválidas', n;
    end if;
    dias := fim-ini+1; expandido := expandido+dias;
    if dias>366 or expandido>50000 then raise exception 'Período ou volume excede o limite'; end if;
    if dias>1 and not p_ratear then raise exception 'Confirme a distribuição estimada dos totais por dia'; end if;
    estimado := estimado or dias>1;
    minimo := least(minimo,ini); maximo := greatest(maximo,fim);
    total := total+custo; imp_total := imp_total+imp;
  end loop;
  if exists (
    select 1 from metricas_anuncio_dia m join anuncios a on a.id=m.anuncio_id
    where a.campanha_canal_id=p_campanha_canal and m.data between minimo and maximo
  ) then raise exception 'Já existem métricas neste canal e período. Confira ou reverta o lote anterior para evitar duplicidade'; end if;
  resumo := jsonb_build_object('linhas',n,'periodo_ini',minimo,'periodo_fim',maximo,
    'custo_total',total,'impressoes_total',imp_total,'anuncios',n,'rateio_estimado',estimado,
    'relatorio_original',p_linhas);
  if p_simular then return jsonb_build_object('ok',true,'simulado',true,'resumo',resumo-'relatorio_original'); end if;
  lote := _importacao_registra(p_ws,'trafego',p_campanha_canal,p_motivo,p_just,p_arquivo,p_hash,n,minimo,maximo,resumo);
  for r in select * from jsonb_array_elements(p_linhas) loop
    ini := (r->>'inicio')::date; fim := (r->>'fim')::date; dias := fim-ini+1;
    custo := (r->>'custo')::numeric; imp := (r->>'impressoes')::bigint;
    cli := (r->>'cliques')::bigint; lp := coalesce((r->>'pagina')::bigint,0);
    alc := nullif(r->>'alcance','')::bigint;
    chave := 'meta-relatorio:' || md5(jsonb_build_array(trim(r->>'campanha'),trim(r->>'conjunto'),trim(r->>'anuncio'))::text);
    select id into aid from anuncios where campanha_canal_id=p_campanha_canal and utm_content=chave;
    if aid is null then
      insert into anuncios(workspace_id,campanha_canal_id,nome,utm_content)
      values(p_ws,p_campanha_canal,trim(r->>'anuncio'),chave) returning id into aid;
    end if;
    for i in 1..dias loop
      d := ini+i-1;
      insert into metricas_anuncio_dia(workspace_id,anuncio_id,data,custo,impressoes,cliques,visualizacoes_pagina,alcance,origem,importacao_id,disponibilidade)
      values(p_ws,aid,d,round(custo*i/dias,2)-round(custo*(i-1)/dias,2),
        round(imp::numeric*i/dias)-round(imp::numeric*(i-1)/dias),
        round(cli::numeric*i/dias)-round(cli::numeric*(i-1)/dias),
        round(lp::numeric*i/dias)-round(lp::numeric*(i-1)/dias),
        case when dias=1 then alc else null end,'importacao',lote,case when dias>1 then 'parcial' else 'completo' end);
    end loop;
  end loop;
  return jsonb_build_object('ok',true,'simulado',false,'importacao_id',lote,'resumo',resumo-'relatorio_original');
end $$;
revoke all on function public.importar_meta_relatorio(uuid,uuid,text,text,text,text,jsonb,boolean,boolean) from public, anon;
grant execute on function public.importar_meta_relatorio(uuid,uuid,text,text,text,text,jsonb,boolean,boolean) to authenticated;
