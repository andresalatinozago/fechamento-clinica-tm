-- Pacotes fracionados: corrigir as datas das próximas parcelas pelo sistema, inclusive as que vêm da planilha.
-- prevista_planilha guarda a data que está na planilha quando o sistema usa outra. Serve para:
--   1. o sync não desfazer a correção (se a data for mudada depois na planilha, vale a da planilha);
--   2. o sync não importar em dobro a linha de uma parcela do app que mudou de data;
--   3. o nf-entrega continuar achando a linha da planilha.
alter table public.notas_fiscais add column if not exists prevista_planilha date;
comment on column public.notas_fiscais.prevista_planilha is 'Data que está na planilha, quando a data prevista foi corrigida no sistema';

do $m$
declare
  t text[][] := array[
    ['public.sync_planilha_nf()', 'v_ex_id bigint;', 'v_ex_id bigint; v_man date;'],
    ['public.sync_planilha_nf()', 'abs(a.prevista_para - v_prev) <= 5', 'abs(coalesce(a.prevista_planilha, a.prevista_para) - v_prev) <= 5'],
    ['public.sync_planilha_nf()', '        if v_ex_id is null then',
     '        v_man := null;
        if v_ex_id is not null then
          select n.prevista_para into v_man from notas_fiscais n where n.id = v_ex_id and n.prevista_planilha = v_prev and v_st in (''pendente'', ''programada'');
          if v_man is not null then
            v_prev := v_man; v_st := case when v_man <= hoje then ''pendente'' else ''programada'' end;
          else
            update notas_fiscais set prevista_planilha = null where id = v_ex_id and prevista_planilha is not null and prevista_planilha <> v_prev;
          end if;
        end if;
        if v_ex_id is null then'],
    ['public.nf_para_entrega(bigint[])', 'n.parcela, n.prevista_para, n.emitida_em,', 'n.parcela, coalesce(n.prevista_planilha, n.prevista_para), n.emitida_em,'],
    ['public.sistema_nf_parcela_alterar(bigint,date,numeric,text)', '    prevista_para = coalesce(p_data, prevista_para),',
     '    prevista_planilha = case when p_data is not null and p_data <> prevista_para then coalesce(prevista_planilha, prevista_para) else prevista_planilha end,
    prevista_para = coalesce(p_data, prevista_para),'],
    ['public.sistema_notas(date)', '''editavel'', n.fonte = ''app'')',
     '''editavel'', n.fonte = ''app'',
        ''grupo'', concat_ws(''|'', n.fonte, coalesce(n.paciente_id::text, norm_nome(n.nome_planilha)), norm_nome(coalesce(n.tomador, '''')),
                           coalesce(n.valor_total_pacote, 0), split_part(coalesce(n.parcela, ''''), ''/'', 2)))']];
  i int; d text;
begin
  for i in 1..array_length(t, 1) loop
    d := pg_get_functiondef(t[i][1]::regprocedure);
    if (length(d) - length(replace(d, t[i][2], ''))) <> length(t[i][2]) then raise exception 'trecho % não encontrado uma única vez em %', i, t[i][1]; end if;
    execute replace(d, t[i][2], t[i][3]);
  end loop;
end $m$;

create or replace function public.sistema_nf_datas(p_itens jsonb, p_por text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_hoje date := (now() at time zone 'America/Sao_Paulo')::date; v_it jsonb; v notas_fiscais; v_data date; v_n int := 0;
begin
  for v_it in select * from jsonb_array_elements(p_itens) loop
    select * into v from notas_fiscais where id = (v_it->>'id')::bigint for update;
    v_data := nullif(v_it->>'data', '')::date;
    if v.id is null then return jsonb_build_object('ok', false, 'erro', 'Parcela não encontrada'); end if;
    if v.fonte not in ('app', 'planilha_nf') or v.status not in ('programada', 'pendente') or v.emissao_status in ('aprovada', 'enviando', 'emitida') then
      return jsonb_build_object('ok', false, 'erro', 'A parcela ' || coalesce(v.parcela, '') || ' já foi emitida, está sendo emitida ou foi cancelada');
    end if;
    if v_data is null or v_data < v_hoje then return jsonb_build_object('ok', false, 'erro', 'Parcela ' || coalesce(v.parcela, '') || ': a data não pode ser vazia nem passada'); end if;
  end loop;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_data := (v_it->>'data')::date;
    update notas_fiscais n set
      prevista_planilha = coalesce(n.prevista_planilha, n.prevista_para),
      prevista_para = v_data,
      status = case when v_data <= v_hoje then 'pendente' else 'programada' end,
      obs = case when n.fonte = 'app' then concat_ws('. ', n.obs, 'Data corrigida por ' || replace(p_por, 'sistema:', '') || ' em ' || to_char(v_hoje, 'DD/MM/YY') || ' (era ' || to_char(n.prevista_para, 'DD/MM/YY') || ')') else n.obs end
    where n.id = (v_it->>'id')::bigint and n.prevista_para is distinct from v_data;
    if found then v_n := v_n + 1; end if;
  end loop;
  return jsonb_build_object('ok', true, 'alteradas', v_n);
end $$;
revoke all on function public.sistema_nf_datas(jsonb, text) from public, anon, authenticated;
grant execute on function public.sistema_nf_datas(jsonb, text) to service_role;
