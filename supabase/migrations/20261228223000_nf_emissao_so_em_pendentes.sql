-- Emissão só em Pendentes (aprovado pelo André em 28/12/2026): app de fechamento, pacote e nota avulsa apenas colocam a nota
-- em Pendentes; lá se confere descritivo, valor, data, recibo, nome/CPF e WhatsApp, com aviso de nota parecida.
create or replace function public.nf_parecidas(p_id bigint) returns jsonb language sql stable security definer set search_path to 'public' as $$
  with n as (
    select x.*, norm_nome(coalesce(nullif(trim(x.tomador), ''), t.nome, p.nome, x.nome_planilha)) quem, coalesce(x.prevista_para, current_date) dia
    from notas_fiscais x left join pacientes p on p.id = x.paciente_id left join pacientes t on t.id = x.tomador_paciente_id where x.id = p_id
  ), o as (
    select distinct on (coalesce(y.numero || public.nf_eh_nacional(y.codigo_verificacao)::text, 'id' || y.id)) y.numero, y.status, y.valor, y.parcela, coalesce(y.emitida_em, y.prevista_para) dia
    from n join notas_fiscais y on y.id <> n.id and y.valor = n.valor and (y.paciente_id = n.paciente_id or y.tomador_paciente_id = coalesce(n.tomador_paciente_id, n.paciente_id))
      left join pacientes p on p.id = y.paciente_id left join pacientes t on t.id = y.tomador_paciente_id
    where y.status in ('pendente', 'emitida') and (y.status = 'pendente' or y.numero is not null)
      and norm_nome(coalesce(nullif(trim(y.tomador), ''), t.nome, p.nome, y.nome_planilha)) = n.quem
      and (abs(coalesce(y.emitida_em, y.prevista_para) - n.dia) <= 15 or coalesce(y.emitida_em, y.prevista_para) >= current_date - 15)
    order by coalesce(y.numero || public.nf_eh_nacional(y.codigo_verificacao)::text, 'id' || y.id), y.id desc)
  select coalesce(jsonb_agg(jsonb_build_object('numero', numero, 'status', status, 'valor', valor, 'dia', dia, 'parcela', parcela) order by dia desc), '[]'::jsonb) from o $$;

create or replace function public.sistema_nf_avulsa(p_paciente bigint, p_itens jsonb, p_por text, p_chave text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare v_pac record; v_it jsonb; v_k int := 0; v_id bigint; v_ids bigint[] := '{}'; v_cpf text; v_serv date; v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if coalesce(p_chave, '') !~ '^[0-9a-zA-Z-]{8,64}$' then return jsonb_build_object('ok', false, 'erro', 'chave inválida'); end if;
  select array_agg(id order by id) into v_ids from notas_fiscais where fonte_ref like 'sistema:' || p_chave || ':%';
  if v_ids is not null then return jsonb_build_object('ok', true, 'repetido', true, 'notas', to_jsonb(v_ids)); end if;
  v_ids := '{}';
  select id, nome into v_pac from pacientes where id = p_paciente;
  if v_pac.id is null then return jsonb_build_object('ok', false, 'erro', 'Paciente não encontrada'); end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    if coalesce(v_it->>'tipo', '') not in ('consulta', 'imposto') or coalesce((v_it->>'valor')::numeric, 0) <= 0 then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': tipo ou valor inválido'); end if;
    if length(regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g')) <> 11 then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': CPF precisa de 11 números'); end if;
    if length(trim(coalesce(v_it->>'nome', ''))) < 3 then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': nome completo'); end if;
    if v_it->>'tipo' = 'consulta' and nullif(v_it->>'data', '')::date > v_hoje then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': a Data de consulta não pode ser futura'); end if;
  end loop;
  if v_k = 0 then return jsonb_build_object('ok', false, 'erro', 'Nenhuma nota'); end if;
  v_k := 0;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1; v_cpf := regexp_replace(v_it->>'cpf', '\D', '', 'g');
    v_serv := case when v_it->>'tipo' = 'consulta' then nullif(v_it->>'data', '')::date end;
    insert into notas_fiscais (paciente_id, nome_planilha, tipo, valor, prevista_para, data_servico, status, obs, match, fonte, fonte_ref, tomador, cpf_tomador, com_recibo, entrega_auto)
    values (v_pac.id, v_pac.nome, v_it->>'tipo', (v_it->>'valor')::numeric, v_hoje, v_serv, 'pendente', 'Nota avulsa, colocada em Pendentes por ' || replace(p_por, 'sistema:', ''), 'app', 'app',
            'sistema:' || p_chave || ':' || v_k, trim(v_it->>'nome'), v_cpf, coalesce((v_it->>'recibo')::boolean, v_it->>'tipo' = 'consulta'), false)
    returning id into v_id;
    update pacientes set cpf = v_cpf, cpf_fonte = 'sistema', cpf_conferido_em = now() where id = v_pac.id and coalesce(cpf, '') = '' and lower(nome) = lower(trim(v_it->>'nome'));
    v_ids := v_ids || v_id;
  end loop;
  return jsonb_build_object('ok', true, 'notas', to_jsonb(v_ids));
end $$;
revoke all on function public.nf_parecidas(bigint), public.sistema_nf_avulsa(bigint, jsonb, text, text) from public, anon, authenticated;
grant execute on function public.nf_parecidas(bigint), public.sistema_nf_avulsa(bigint, jsonb, text, text) to service_role;

do $mig$
declare d text; a text; b text;
begin
  -- Pendentes: recibo, nome e CPF da nota, notas parecidas; a 1ª nota de um fechamento já vem com a data do atendimento
  d := pg_get_functiondef('public.sistema_notas(date)'::regprocedure);
  a := '''data_consulta'', coalesce(n.data_servico,'; b := 'case when n.parcela is null and n.fonte = ''app''';
  if position(a in d) = 0 or position(b in d) = 0 then raise exception 'sistema_notas'; end if;
  d := replace(d, a, '''com_recibo'', coalesce(n.com_recibo, coalesce(n.tipo, ''consulta'') = ''consulta''), ''cpf'', regexp_replace(coalesce(n.cpf_tomador, t.cpf, case when n.tomador_paciente_id is null then p.cpf end, ''''), ''\D'', '''', ''g''),
        ''nome_nota'', coalesce(nullif(trim(n.tomador), ''''), t.nome, p.nome, n.nome_planilha), ''parecidas'', nf_parecidas(n.id), ' || a);
  d := replace(d, b, 'case when (n.parcela is null or (n.parcela like ''1/%'' and n.fonte_ref like ''app:%'')) and n.fonte = ''app''');
  d := replace(d, 'from notas_fiscais n left join pacientes p on p.id = n.paciente_id left join atendimentos a on a.id = n.atendimento_id',
                  'from notas_fiscais n left join pacientes p on p.id = n.paciente_id left join pacientes t on t.id = n.tomador_paciente_id left join atendimentos a on a.id = n.atendimento_id');
  if position('left join pacientes t' in d) = 0 then raise exception 'join'; end if;
  execute d;

  -- Aprovar: aceita recibo Sim/Não e nome/CPF trocados na conferência
  d := pg_get_functiondef('public.sistema_nf_aprovar(jsonb,text)'::regprocedure);
  a := 'com_recibo = case when v_tipo is distinct from'; b := 'v_ids := v_ids || (v_it->>''id'')::bigint;';
  if position(a in d) = 0 or position(b in d) = 0 or position('if v_nota.id is not null and v_tipo = ''consulta'' then' in d) = 0 then raise exception 'aprovar'; end if;
  d := replace(d, a, 'com_recibo = case when jsonb_typeof(v_it->''recibo'') = ''boolean'' then (v_it->>''recibo'')::boolean when v_tipo is distinct from');
  d := replace(d, 'if v_nota.id is not null and v_tipo = ''consulta'' then', 'if coalesce(v_it->>''tomador'', '''') <> '''' and length(regexp_replace(coalesce(v_it->>''cpf'', ''''), ''\D'', '''', ''g'')) <> 11 then
      return jsonb_build_object(''ok'', false, ''erro'', ''CPF de '' || (v_it->>''tomador'') || '' (11 números)'');
    end if;
    if v_nota.id is not null and v_tipo = ''consulta'' then');
  d := replace(d, b, 'if coalesce(v_it->>''tomador'', '''') <> '''' then
      update notas_fiscais n set tomador = btrim(regexp_replace(v_it->>''tomador'', ''\s+'', '' '', ''g'')), cpf_tomador = regexp_replace(v_it->>''cpf'', ''\D'', '''', ''g''),
             tomador_paciente_id = (select t.id from pacientes t where regexp_replace(coalesce(t.cpf, ''''), ''\D'', '''', ''g'') = regexp_replace(v_it->>''cpf'', ''\D'', '''', ''g'') and t.id is distinct from n.paciente_id order by t.amigo_id is null, t.id limit 1)
       where n.id = (v_it->>''id'')::bigint and n.status = ''pendente'' and n.emissao_status is distinct from ''enviando'';
    end if;
    ' || b);
  execute d;
end $mig$;
