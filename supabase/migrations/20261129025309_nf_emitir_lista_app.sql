alter table public.notas_fiscais add column if not exists com_recibo boolean;
alter table public.fechamentos add column if not exists nf_emitir jsonb;

drop function if exists public.nf_lote_aprovado(integer);
create function public.nf_lote_aprovado(p_limite integer default 50)
returns table(id bigint, tipo text, valor numeric, data_rps date, data_servico date, parcela text, paciente_id bigint, amigo_id bigint,
  tomador text, cpf text, email text, rps_serie text, rps_numero bigint, outro_tomador boolean)
language sql security definer set search_path = public as $$
  select n.id, n.tipo, n.valor,
         (now() at time zone 'America/Sao_Paulo')::date,
         coalesce(n.data_servico, n.prevista_para),
         n.parcela, t.id, t.amigo_id, coalesce(nullif(trim(n.tomador), ''), t.nome),
         regexp_replace(case when n.tomador_paciente_id is not null and n.cpf_tomador is null then coalesce(t.cpf, '') else coalesce(n.cpf_tomador, t.cpf, '') end, '\D', '', 'g'),
         t.email, n.rps_serie, n.rps_numero,
         n.cpf_tomador is not null and regexp_replace(n.cpf_tomador, '\D', '', 'g') <> regexp_replace(coalesce(t.cpf, ''), '\D', '', 'g')
  from notas_fiscais n left join pacientes t on t.id = coalesce(n.tomador_paciente_id, n.paciente_id)
  where n.emissao_status in ('aprovada','enviando') and n.fonte in ('app','planilha_nf')
  order by n.prevista_para nulls first, n.id
  limit p_limite;
$$;

drop function if exists public.nf_pos_pendentes(bigint[]);
create function public.nf_pos_pendentes(p_ids bigint[] default null)
returns table(id bigint, numero text, codigo text, tipo text, valor numeric, emitida_em date, data_servico date, paciente_id bigint, amigo_id bigint,
  nome text, nfse_link text, tem_nf_pdf boolean, tem_recibo boolean, amigo_nf_link text, amigo_recibo_link text, amigo_recibo_atendimento bigint,
  prontuario_anexado_em timestamptz, com_recibo boolean)
language sql security definer set search_path = public as $$
  select n.id, n.numero, n.codigo_verificacao, n.tipo, n.valor, n.emitida_em, coalesce(n.data_servico, n.prevista_para),
         t.id, t.amigo_id, t.nome, n.nfse_link,
         exists (select 1 from nf_arquivos a where a.nota_id = n.id and a.tipo = 'nf'),
         exists (select 1 from nf_arquivos a where a.nota_id = n.id and a.tipo = 'recibo'),
         n.amigo_nf_link, n.amigo_recibo_link, n.amigo_recibo_atendimento, n.prontuario_anexado_em,
         coalesce(n.com_recibo, n.tipo = 'consulta')
  from notas_fiscais n left join pacientes t on t.id = coalesce(n.tomador_paciente_id, n.paciente_id)
  where n.fonte in ('app','planilha_nf') and n.emissao_status = 'emitida'
    and (p_ids is null or n.id = any(p_ids))
    and (n.amigo_nf_link is null or (coalesce(n.com_recibo, n.tipo = 'consulta') and n.amigo_recibo_link is null))
  order by n.id;
$$;

drop function if exists public.nf_para_entrega(bigint[]);
create function public.nf_para_entrega(p_ids bigint[]) returns table (
  id bigint, numero text, tipo text, valor numeric, parcela text, prevista_para date, emitida_em date,
  emissao_status text, emissao_erro text, pos_erro text, entrega_auto boolean,
  pagador_nome text, pagador_celular text, tomador_nome text, nota_em_outro_nome boolean,
  amigo_nf_link text, amigo_recibo_link text, whatsapp_enviado_em timestamptz, planilha_atualizada_em timestamptz,
  fechamento_id uuid, planilha_aba text, planilha_linha int, nome_fechamento text, com_recibo boolean)
language sql stable security definer set search_path = public as $$
  select n.id, n.numero, n.tipo, n.valor, n.parcela, n.prevista_para, n.emitida_em,
         n.emissao_status, n.emissao_erro, n.pos_erro, n.entrega_auto,
         p.nome, regexp_replace(coalesce(p.celular, ''), '\D', '', 'g'),
         coalesce(case when n.fonte = 'app' then nullif(trim(n.tomador), '') end, t.nome, p.nome),
         (n.tomador_paciente_id is not null and n.tomador_paciente_id <> n.paciente_id)
           or (n.fonte = 'app' and n.cpf_tomador is not null and regexp_replace(n.cpf_tomador, '\D', '', 'g') <> regexp_replace(coalesce(p.cpf, ''), '\D', '', 'g')),
         n.amigo_nf_link, n.amigo_recibo_link, n.whatsapp_enviado_em, n.planilha_atualizada_em,
         f.id, f.planilha_aba, f.planilha_linha, f.paciente_nome, coalesce(n.com_recibo, n.tipo = 'consulta')
  from notas_fiscais n
  left join pacientes p on p.id = n.paciente_id
  left join pacientes t on t.id = n.tomador_paciente_id
  left join fechamentos f on f.id = (case when n.fonte_ref ~ '^app:[0-9a-f-]{36}' then substring(n.fonte_ref from 5 for 36)::uuid end)
  where n.id = any(p_ids)
  order by n.id;
$$;

create or replace function public.nf_emitir_lista(p_fechamento uuid, p_itens jsonb) returns jsonb
language plpgsql security definer set search_path = public as $$
declare v_at record; v_it jsonb; v_k int := 0; v_id bigint; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text;
        v_cpf text; v_dia date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if not exists (select 1 from vault.secrets where name = 'GITHUB_DISPATCH_TOKEN') then
    return jsonb_build_object('ok', false, 'erro', 'emissão automática ainda não ligada (falta o token do GitHub)');
  end if;
  select a.id, a.paciente_id, a.nome_planilha into v_at from atendimentos a where a.fonte_ref = 'app:' || p_fechamento;
  if v_at.id is null then return jsonb_build_object('ok', false, 'erro', 'atendimento não encontrado'); end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    v_cpf := regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g');
    v_id := null;
    select n.id into v_id from notas_fiscais n
     where n.fonte = 'app' and n.fonte_ref like 'app:' || p_fechamento || ':%' and n.status = 'pendente'
       and n.emissao_status is null and n.tipo = v_it->>'tipo' and n.valor = (v_it->>'valor')::numeric
       and n.id <> all(v_ids)
     order by n.id limit 1;
    if v_id is null then
      insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, prevista_para, status, obs, match, fonte, fonte_ref)
      values (v_at.paciente_id, v_at.id, v_at.nome_planilha, v_it->>'tipo', (v_it->>'valor')::numeric, v_dia, 'pendente',
              'emitida pelo app (Emitir NF agora)', 'app', 'app', 'app:' || p_fechamento || ':emitir:' || v_k)
      on conflict (fonte_ref) do update set valor = excluded.valor
      returning id into v_id;
    end if;
    update notas_fiscais set tomador = nullif(trim(v_it->>'nome'), ''), cpf_tomador = nullif(v_cpf, ''),
      com_recibo = coalesce((v_it->>'recibo')::boolean, tipo = 'consulta'), entrega_auto = true
     where id = v_id;
    update pacientes set cpf = v_cpf, cpf_fonte = 'app', cpf_conferido_em = now()
     where id = v_at.paciente_id and coalesce(cpf, '') = '' and length(v_cpf) = 11
       and lower(nome) = lower(trim(v_it->>'nome'));
    v_ids := v_ids || v_id;
  end loop;
  v_n := nf_aprovar(v_ids, 'app');
  begin v_req := nf_disparar(v_ids); exception when others then v_erro := sqlerrm; end;
  update fechamentos set nf_emitir_agora = true, nf_emitir = p_itens where id = p_fechamento;
  return jsonb_build_object('ok', v_erro is null, 'notas', to_jsonb(v_ids), 'aprovadas', v_n, 'req', v_req, 'erro', v_erro);
end $$;

create or replace function public.paciente_para_app(p_amigo_id bigint) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('nome', nome, 'cpf', cpf) from pacientes where amigo_id = p_amigo_id limit 1;
$$;

revoke all on function public.nf_lote_aprovado(integer), public.nf_pos_pendentes(bigint[]), public.nf_para_entrega(bigint[]),
  public.nf_emitir_lista(uuid, jsonb), public.paciente_para_app(bigint) from public, anon, authenticated;
grant execute on function public.nf_lote_aprovado(integer), public.nf_pos_pendentes(bigint[]), public.nf_para_entrega(bigint[]),
  public.nf_emitir_lista(uuid, jsonb), public.paciente_para_app(bigint) to service_role;
