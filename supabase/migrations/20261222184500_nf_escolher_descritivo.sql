-- Aprovação de nota: quem aprova escolhe o descritivo (consulta ou imposto), que vai em notas_fiscais.tipo.
-- Consulta: "Serviço médico prestado no dia ..." com a Data de consulta obrigatória. Imposto: sem data e sem recibo.
-- Nota avulsa do fechamento já vem com a data do atendimento; a de pacote começa vazia.
create or replace function public.sistema_nf_aprovar(p_itens jsonb, p_por text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v_it jsonb; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text; v_nota notas_fiscais; v_data date; v_tipo text;
        v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if not exists (select 1 from vault.secrets where name = 'GITHUB_DISPATCH_TOKEN') then
    return jsonb_build_object('ok', false, 'erro', 'emissão automática não ligada (falta o token do GitHub)');
  end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    if jsonb_typeof(v_it->'whatsapp') is distinct from 'boolean' then
      return jsonb_build_object('ok', false, 'erro', 'Escolha se cada nota vai no WhatsApp automaticamente (Sim ou Não)');
    end if;
    select * into v_nota from notas_fiscais where id = (v_it->>'id')::bigint;
    v_tipo := coalesce(nullif(v_it->>'tipo', ''), v_nota.tipo, 'consulta');
    if v_tipo not in ('consulta', 'imposto') then return jsonb_build_object('ok', false, 'erro', 'Descritivo: consulta ou imposto'); end if;
    if v_nota.id is not null and v_tipo = 'consulta' then
      v_data := nullif(v_it->>'data', '')::date;
      if v_data is null then
        return jsonb_build_object('ok', false, 'erro', 'Preencha a Data de consulta de ' || coalesce(v_nota.nome_planilha, v_nota.tomador, 'cada nota de consulta'));
      end if;
      if v_data > v_hoje then return jsonb_build_object('ok', false, 'erro', 'A Data de consulta não pode ser futura'); end if;
    end if;
  end loop;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_tipo := nullif(v_it->>'tipo', '');
    if (v_it->>'valor') is not null then
      update notas_fiscais set valor = (v_it->>'valor')::numeric
       where id = (v_it->>'id')::bigint and status = 'pendente' and emissao_status is distinct from 'enviando';
    end if;
    update notas_fiscais n set entrega_auto = (v_it->>'whatsapp')::boolean,
           tipo = coalesce(v_tipo, n.tipo, 'consulta'),
           com_recibo = case when v_tipo is distinct from n.tipo and v_tipo is not null then v_tipo = 'consulta' else n.com_recibo end,
           data_servico = case when coalesce(v_tipo, n.tipo, 'consulta') = 'consulta' then (v_it->>'data')::date else n.data_servico end
     where n.id = (v_it->>'id')::bigint and n.status = 'pendente' and n.emissao_status is distinct from 'enviando';
    v_ids := v_ids || (v_it->>'id')::bigint;
  end loop;
  if exists (select 1 from notas_fiscais where id = any(v_ids) and coalesce(valor, 0) <= 0) then
    return jsonb_build_object('ok', false, 'erro', 'Tem nota sem valor');
  end if;
  v_n := nf_aprovar(v_ids, p_por);
  if v_n > 0 then begin v_req := nf_disparar(v_ids); exception when others then v_erro := sqlerrm; end; end if;
  return jsonb_build_object('ok', v_erro is null, 'aprovadas', v_n, 'erro', v_erro);
end $$;

create or replace function public.sistema_notas(p_ate date)
returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'pendentes', coalesce((select jsonb_agg(jsonb_build_object(
        'id', n.id, 'nome', coalesce(p.nome, n.nome_planilha), 'paciente_id', n.paciente_id, 'tipo', n.tipo, 'valor', n.valor,
        'parcela', n.parcela, 'total', n.valor_total_pacote, 'prevista_para', n.prevista_para, 'fonte', n.fonte,
        'emissao_status', n.emissao_status, 'erro', n.emissao_erro, 'atendimento_data', a.data, 'pago', a.valor, 'obs', n.obs,
        'tomador', n.tomador, 'pacote', n.fonte_ref like 'pacote:%', 'whatsapp', n.entrega_auto,
        'data_consulta', coalesce(n.data_servico,
          case when n.parcela is null and n.fonte = 'app' and coalesce(n.fonte_ref, '') not like 'pacote:%' then a.data end))
        order by n.prevista_para nulls first, n.id)
      from notas_fiscais n left join pacientes p on p.id = n.paciente_id left join atendimentos a on a.id = n.atendimento_id
      where n.status = 'pendente' and n.fonte in ('app', 'planilha_nf')), '[]'::jsonb),
    'programadas', coalesce((select jsonb_agg(jsonb_build_object(
        'id', n.id, 'nome', coalesce(p.nome, n.nome_planilha), 'tipo', coalesce(n.tipo, 'consulta'), 'valor', n.valor,
        'parcela', n.parcela, 'total', n.valor_total_pacote, 'prevista_para', n.prevista_para, 'fonte', n.fonte, 'obs', n.obs,
        'tomador', n.tomador, 'editavel', n.fonte = 'app')
        order by n.prevista_para, n.id)
      from notas_fiscais n left join pacientes p on p.id = n.paciente_id
      where n.status = 'programada' and n.prevista_para <= p_ate), '[]'::jsonb)
  );
$$;

drop function if exists public.nf_pede_data_consulta(public.notas_fiscais);
