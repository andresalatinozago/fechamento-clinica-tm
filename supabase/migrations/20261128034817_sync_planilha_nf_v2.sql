create or replace function public.sync_planilha_nf() returns jsonb
language plpgsql security definer set search_path = public, staging as $$
declare
  v_ab text; v_ano int; h1 jsonb; h2 jsonb; ncol int; i int; j int; v_mes int; v_ult_mes int;
  meses text[] := array['JANEIRO','FEVEREIRO','MARCO','ABRIL','MAIO','JUNHO','JULHO','AGOSTO','SETEMBRO','OUTUBRO','NOVEMBRO','DEZEMBRO'];
  blocos jsonb; b jsonb; r record; c jsonb; v_nome text; v_emitir text; v_emitida text; v_prev date; v_emi date; v_dia int; v_st text;
  v_valor numeric; v_tot numeric; v_parc text; v_obs text; v_ultnf text; v_tipo text; v_ref text; v_ex_id bigint; v_pac bigint;
  hoje date := (now() at time zone 'America/Sao_Paulo')::date;
  n_ins int := 0; n_upd int := 0; n_app int := 0; n_ign int := 0;
begin
  foreach v_ab in array array['Notas fiscais 2026','Notas fiscais 2027'] loop
    v_ano := right(v_ab, 4)::int;
    select p.formatados into h1 from staging.planilha p where p.aba = v_ab and p.linha = 1;
    select p.formatados into h2 from staging.planilha p where p.aba = v_ab and p.linha = 2;
    if h2 is null then continue; end if;
    blocos := '[]'; v_ult_mes := 0; ncol := jsonb_array_length(h2);
    for i in 0..ncol-1 loop
      if btrim(h2->>i) = 'Nome' then
        v_mes := null;
        for j in i..least(i+2, ncol-1) loop
          v_mes := coalesce(v_mes, array_position(meses, upper(translate(coalesce(h1->>j,''), 'ÇçÃã', 'CcAa'))));
        end loop;
        v_mes := coalesce(v_mes, v_ult_mes + 1); v_ult_mes := v_mes;
        c := jsonb_build_object('mes', v_mes);
        for j in i..least(i+9, ncol-1) loop
          exit when j > i and btrim(h2->>j) = 'Nome';
          c := c || jsonb_build_object(btrim(h2->>j), j);
        end loop;
        blocos := blocos || jsonb_build_array(c);
      end if;
    end loop;

    for r in select p.linha, p.formatados f from staging.planilha p where p.aba = v_ab and p.linha >= 3 loop
      for b in select * from jsonb_array_elements(blocos) loop
        v_nome := btrim(regexp_replace(coalesce(r.f->>(b->>'Nome')::int, ''), '\s+', ' ', 'g'));
        continue when v_nome = '';
        v_mes := (b->>'mes')::int;
        v_emitir := btrim(coalesce(r.f->>(b->>'Emitir NFS em')::int, ''));
        v_emitida := lower(btrim(coalesce(r.f->>(b->>'Emitida em')::int, '')));
        v_valor := parse_valor_br(r.f->>(b->>'Valor da Nota')::int);
        v_tot := parse_valor_br(r.f->>(b->>'Valor Total')::int);
        v_parc := nullif(btrim(coalesce(r.f->>(b->>'Parcela')::int, '')), '');
        v_obs := nullif(btrim(coalesce(r.f->>(b->>'Obs')::int, '')), '');
        v_ultnf := coalesce(r.f->>(b->>'Última NF emitida')::int, '');
        v_dia := nullif(substring(v_emitir from '^(\d{1,2})'), '')::int;
        if v_dia is null or v_valor is null then n_ign := n_ign + 1; continue; end if;
        v_prev := make_date(v_ano, v_mes, 1) + (least(v_dia, extract(day from (make_date(v_ano, v_mes, 1) + interval '1 month - 1 day'))::int) - 1);
        v_emi := null;
        if v_emitida ~ '^\d{1,2}/\d{1,2}' then
          v_emi := make_date(v_ano, split_part(v_emitida,'/',2)::int, split_part(v_emitida,'/',1)::int);
          if v_emi < v_prev - 200 then v_emi := (v_emi + interval '1 year')::date; end if;
          v_st := 'emitida';
        elsif v_emitida like 'não emitir%' or v_emitida like 'nao emitir%' or v_emitida like 'anulad%' then v_st := 'anulada';
        elsif v_emitida like 'não encontrad%' or v_emitida like 'nao encontrad%' then v_st := 'nao_encontrada';
        elsif v_prev <= hoje then v_st := 'pendente';
        else v_st := 'programada'; end if;
        v_tipo := case when coalesce(v_obs,'') ilike '%imposto%' then 'imposto'
                       when coalesce(v_obs,'') ilike 'consulta%' then 'consulta'
                       when v_ultnf ilike '%(imposto)%' then 'imposto' else 'consulta' end;
        v_ref := v_ab || '!' || v_mes || '!' || r.linha;
        select p.id into v_pac from pacientes p where p.nome_norm = norm_nome(v_nome) limit 1;

        if exists (select 1 from notas_fiscais a where a.fonte = 'app' and norm_nome(a.nome_planilha) = norm_nome(v_nome)
                     and a.valor = v_valor and abs(a.prevista_para - v_prev) <= 5
                     and (a.parcela is null or v_parc is null or a.parcela = v_parc)) then
          n_app := n_app + 1; continue;
        end if;

        select n.id into v_ex_id from notas_fiscais n
         where n.fonte = 'planilha_nf' and norm_nome(n.nome_planilha) = norm_nome(v_nome) and (
               n.fonte_ref = v_ref
            or (n.fonte_ref like v_ab || '!' || v_mes || '!%' and n.valor = v_valor and coalesce(n.parcela,'') = coalesce(v_parc,'')))
         order by (n.fonte_ref = v_ref) desc limit 1;
        if v_ex_id is null then
          update notas_fiscais n set fonte_ref = n.fonte_ref || '#mudou' || n.id where n.fonte = 'planilha_nf' and n.fonte_ref = v_ref;
          insert into notas_fiscais (fonte, fonte_ref, nome_planilha, paciente_id, match, tipo, valor, valor_total_pacote, parcela,
                                     prevista_para, emitida_em, status, obs, importado_em)
          values ('planilha_nf', v_ref, v_nome, v_pac, case when v_pac is null then 'sem_match' else 'nome_exato' end, v_tipo, v_valor, v_tot, v_parc,
                  v_prev, v_emi, v_st, v_obs, now());
          n_ins := n_ins + 1;
        else
          update notas_fiscais set fonte_ref = fonte_ref || '#mudou' || id
           where fonte = 'planilha_nf' and fonte_ref = v_ref and id <> v_ex_id;
          update notas_fiscais n set
            fonte_ref = v_ref, nome_planilha = v_nome, paciente_id = coalesce(n.paciente_id, v_pac), tipo = coalesce(n.tipo, v_tipo),
            valor = v_valor, valor_total_pacote = v_tot, parcela = v_parc, prevista_para = v_prev, obs = v_obs,
            emitida_em = coalesce(v_emi, n.emitida_em),
            status = case when n.status = 'conciliada_prefeitura' or n.emissao_status in ('emitida','enviando','aprovada') then n.status
                          when v_st in ('pendente','programada') and n.status = 'emitida' and n.numero is not null then n.status
                          else v_st end
          where n.id = v_ex_id
            and (n.nome_planilha, n.valor, n.parcela, n.prevista_para, n.status, n.obs, n.emitida_em, n.valor_total_pacote, n.fonte_ref)
                is distinct from (v_nome, v_valor, v_parc, v_prev, v_st, v_obs, coalesce(v_emi, n.emitida_em), v_tot, v_ref);
          if found then n_upd := n_upd + 1; end if;
        end if;
      end loop;
    end loop;
  end loop;
  perform ops_registrar_sync('planilha_nf', 'sync', true,
    jsonb_build_object('inseridas', n_ins, 'atualizadas', n_upd, 'do_app', n_app, 'ignoradas', n_ign), null, now());
  return jsonb_build_object('inseridas', n_ins, 'atualizadas', n_upd, 'do_app', n_app, 'ignoradas', n_ign);
end $$;
