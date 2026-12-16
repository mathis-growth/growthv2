-- Faz leads importados com campanha_id entrarem também no histórico de captação.
-- A data da participação respeita criado_em do arquivo, útil na importação histórica.

create or replace function public.participacao_pessoa_trg() returns trigger
language plpgsql security definer set search_path = public as $$
declare t pessoa_toques;
begin
  if tg_op = 'INSERT' then
    if new.campanha_id is null then return null; end if;
  elsif new.campanha_id is null or new.campanha_id is not distinct from old.campanha_id then
    return null;
  end if;

  t.workspace_id := new.workspace_id;
  t.pessoa_id := new.id;
  t.campanha_id := new.campanha_id;
  t.em := coalesce(new.criado_em, now());
  t.tipo := 'captura';
  t.canal := new.canal_origem;
  t.descricao := case when tg_op = 'INSERT' then 'Lead importado vinculado à campanha' else 'Lead ligado à campanha' end;
  t.utm_source := new.utm_source;
  t.utm_medium := new.utm_medium;
  t.utm_campaign := new.utm_campaign;
  t.utm_content := new.utm_content;
  t.origem := 'importacao';
  t.ref_tabela := 'pessoas';
  t.ref_id := new.id;
  perform public._participacao_registrar(t);
  return null;
end $$;

revoke execute on function public.participacao_pessoa_trg() from public, anon, authenticated;
drop trigger if exists participacao_pessoa_t on public.pessoas;
create trigger participacao_pessoa_t
  after insert or update of campanha_id on public.pessoas
  for each row execute function public.participacao_pessoa_trg();
