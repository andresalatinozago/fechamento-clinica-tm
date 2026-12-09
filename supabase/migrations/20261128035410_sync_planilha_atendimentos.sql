-- Abas do mês atual e do anterior (ex.: Novembro26, Dezembro26)
create or replace function public.abas_mes_recentes() returns text[] language sql stable as $$
  select array_agg(m order by o) from (
    select (array['Janeiro','Fevereiro','Março','Abril','Maio','Junho','Julho','Agosto','Setembro','Outubro','Novembro','Dezembro'])[extract(month from d)::int]
           || to_char(d, 'YY') m, o
    from (select (date_trunc('month', now() at time zone 'America/Sao_Paulo') - (k || ' month')::interval)::date d, k o from generate_series(0,1) k) x) y
$$;

-- Linhas da aba do mês que ainda não estão em atendimentos (lançadas direto na planilha, sem o app)
create or replace function public.sync_planilha_atendimentos() returns jsonb
language plpgsql security definer set search_path = public, staging as $$
declare v_ab text; h jsonb; r record; i int; ci jsonb; v_nome text; v_dia date; v_valor numeric; v_procs text[]; v_ref text; v_pac bigint;
        n_ins int := 0; n_upd int := 0; n_ign int := 0;
begin
  foreach v_ab in array abas_mes_recentes() loop
    select p.formatados into h from staging.planilha p where p.aba = v_ab and p.linha = 2;
    if h is null then continue; end if;
    ci := '{}'::jsonb;
    for i in 0..jsonb_array_length(h)-1 loop
      if lower(btrim(h->>i)) = 'procedimento' then ci := jsonb_set(ci, '{proc}', coalesce(ci->'proc','[]'::jsonb) || to_jsonb(i));
      elsif not ci ? lower(btrim(h->>i)) then ci := ci || jsonb_build_object(lower(btrim(h->>i)), i); end if;
    end loop;
    for r in select p.linha, p.formatados f from staging.planilha p where p.aba = v_ab and p.linha >= 3 loop
      v_nome := btrim(regexp_replace(coalesce(r.f->>(ci->>'cliente - nome completo')::int, ''), '\s+', ' ', 'g'));
      v_dia := to_date(substring(coalesce(r.f->>(ci->>'data')::int,'') from '(\d{1,2}/\d{1,2}/\d{2,4})'), 'DD/MM/YY');
      if v_nome = '' or v_dia is null then n_ign := n_ign + 1; continue; end if;
      v_valor := parse_valor_br(r.f->>(ci->>'valor')::int);
      select coalesce(array_agg(lower(btrim(r.f->>(x::int)))) filter (where btrim(coalesce(r.f->>(x::int),'')) <> ''), '{}')
        into v_procs from jsonb_array_elements_text(coalesce(ci->'proc','[]')) x;
      v_ref := v_ab || '!' || r.linha;
      -- já existe (app ou importação): mesmo dia e mesmo nome
      if exists (select 1 from atendimentos a where a.data = v_dia and norm_nome(a.nome_planilha) = norm_nome(v_nome)
                   and (a.valor is not distinct from v_valor or a.fonte = 'app' or a.fonte_ref = v_ref)) then
        continue;
      end if;
      if exists (select 1 from atendimentos a where a.fonte_ref = v_ref) then
        -- a linha mudou de conteúdo: guarda a antiga com referência própria
        update atendimentos set fonte_ref = fonte_ref || '#mudou' || id where fonte_ref = v_ref;
        n_upd := n_upd + 1;
      end if;
      v_pac := paciente_por_nome(v_nome);
      insert into atendimentos (paciente_id, data, nome_planilha, valor, procedimentos, forma_pagamento, origem, obs, match, fonte, fonte_ref)
      values (v_pac, v_dia, v_nome, v_valor, v_procs,
              nullif(btrim(coalesce(r.f->>(ci->>'forma de pagamento')::int,'')), ''),
              nullif(lower(btrim(coalesce(r.f->>(ci->>'como conheceu')::int,''))), ''),
              nullif(btrim(coalesce(r.f->>(ci->>'obs')::int,'')), ''),
              case when v_pac is null then 'sem_match' else 'nome' end, 'planilha', v_ref);
      n_ins := n_ins + 1;
    end loop;
  end loop;
  perform ops_registrar_sync('planilha_atendimentos', 'sync', true, jsonb_build_object('inseridos', n_ins, 'refs_movidas', n_upd, 'ignoradas', n_ign), null, now());
  return jsonb_build_object('inseridos', n_ins, 'refs_movidas', n_upd, 'ignoradas', n_ign);
end $$;

-- O carregamento passa a trazer também as abas do mês
create or replace function public.sync_planilha_carregar() returns bigint
language plpgsql security definer set search_path = public as $$
declare rid bigint; abas text[] := array['Notas fiscais 2026','Notas fiscais 2027'] || abas_mes_recentes();
begin
  delete from staging.planilha where aba = any(abas);
  select net.http_get(
    url := 'https://iwhwuertqibtpocjhqnn.supabase.co/functions/v1/importador?acao=planilha&abas=' || replace(replace(array_to_string(abas, ','), ' ', '%20'), 'ç', '%C3%A7'),
    headers := jsonb_build_object('x-admin-key', (select decrypted_secret from vault.decrypted_secrets where name = 'ADMIN_KEY')),
    timeout_milliseconds := 120000) into rid;
  return rid;
end $$;

revoke all on function public.sync_planilha_atendimentos(), public.sync_planilha_carregar(), public.paciente_por_nome(text) from public, anon, authenticated;
grant execute on function public.sync_planilha_atendimentos(), public.sync_planilha_carregar(), public.paciente_por_nome(text) to service_role;

select cron.unschedule(jobid) from cron.job where jobname = 'planilha-nf-sync';
select cron.schedule('planilha-nf-sync', '8 10-23,0-2 * * *',
  $$select public.sync_planilha_nf(); select public.sync_planilha_atendimentos(); select public.resolver_nf_pendentes();$$);
