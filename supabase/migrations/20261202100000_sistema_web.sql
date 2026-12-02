-- Sistema web da clínica (sistema.html): agenda com desmarcados, registro de envios,
-- leituras para as telas e emissão de nota avulsa.
-- Tudo security definer, chamado só pela Edge Function "sistema" (PIN = APP_PIN).

-- 1. Agenda: o Amigo apaga o agendamento quando a paciente desmarca.
--    A sincronização passa a marcar como sumido o que estava no período lido e não veio.
alter table amigo.agendamentos add column if not exists sumiu_em timestamptz;

create or replace function public.amigo_marcar_sumidos(p_inicio date, p_fim date, p_ids bigint[])
returns integer language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  -- voltou a aparecer: limpa a marca
  update amigo.agendamentos set sumiu_em = null, atualizado_em = now()
   where id = any(p_ids) and sumiu_em is not null;
  -- estava no período, não veio na leitura: sumiu
  update amigo.agendamentos set sumiu_em = now(), atualizado_em = now()
   where inicio >= p_inicio and inicio < p_fim + 1 and sumiu_em is null and not (id = any(p_ids));
  get diagnostics n = row_count;
  return n;
end $$;
revoke all on function public.amigo_marcar_sumidos(date, date, bigint[]) from public, anon, authenticated;

-- 2. Registro de envios da régua (confirmação, lembrete, "podemos confirmar?")
create table if not exists public.agenda_envios (
  attendance_id bigint not null,
  tipo text not null check (tipo in ('confirmacao', 'lembrete', 'podemos')),
  enviado_em timestamptz not null default now(),
  por text,
  primary key (attendance_id, tipo)
);
alter table public.agenda_envios enable row level security;

create or replace function public.sistema_envio_marcar(p_attendance bigint, p_tipo text, p_marcar boolean, p_por text)
returns jsonb language plpgsql security definer set search_path = 'public' as $$
begin
  if p_marcar then
    insert into agenda_envios (attendance_id, tipo, por) values (p_attendance, p_tipo, p_por)
    on conflict (attendance_id, tipo) do nothing;
  else
    delete from agenda_envios where attendance_id = p_attendance and tipo = p_tipo;
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- 3. Agenda de um período (inclui desmarcados)
create or replace function public.sistema_agenda(p_inicio date, p_fim date)
returns jsonb language sql stable security definer set search_path = 'public' as $$
  select coalesce(jsonb_agg(x order by x->>'dia', x->>'hora', x->>'nome'), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', a.id, 'patient_id', a.patient_id, 'dia', a.inicio::date, 'hora', to_char(a.inicio, 'HH24:MI'),
      'nome', a.paciente_nome, 'telefone', a.telefone, 'evento', a.evento, 'profissional', a.profissional,
      'status', case when a.sumiu_em is not null or a.cancelado then 'desmarcou' else a.status end,
      'sumiu_em', a.sumiu_em, 'confirmado_em', a.confirmado_em,
      'agendado_em', a.visto_primeiro_em,
      'ja_veio', exists (select 1 from atendimentos t join pacientes p on p.id = t.paciente_id
                         where p.amigo_id = a.patient_id and t.data < a.inicio::date),
      'envios', coalesce((select jsonb_object_agg(e.tipo, e.enviado_em) from agenda_envios e where e.attendance_id = a.id), '{}'::jsonb)
    ) x
    from amigo.agendamentos a
    where a.inicio >= p_inicio and a.inicio < p_fim + 1
      and a.evento !~* '^nf\y' and a.evento !~* 'representante' and a.evento !~* 'hands on' and a.evento !~* 'laser fabi'
      and coalesce(a.paciente_nome, '') !~* 'hands on|fabi - atendimentos particulares|laser fabi'
  ) s;
$$;

-- 4. Atendimentos de um período
create or replace function public.sistema_atendimentos(p_de date, p_ate date)
returns jsonb language sql stable security definer set search_path = 'public' as $$
  select coalesce(jsonb_agg(x order by (x->>'data') desc, (x->>'valor')::numeric desc nulls last), '[]'::jsonb) from (
    select jsonb_build_object(
      'id', a.id, 'data', a.data, 'paciente_id', a.paciente_id, 'nome', coalesce(p.nome, a.nome_planilha),
      'valor', coalesce(a.valor, 0), 'procedimentos', coalesce(a.procedimentos, '{}'), 'origem', a.origem,
      'pagamento', a.forma_pagamento, 'obs', a.obs, 'fonte', a.fonte,
      'nf', coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'status', n.status, 'tipo', n.tipo, 'valor', n.valor, 'numero', n.numero, 'parcela', n.parcela))
                      from notas_fiscais n where n.atendimento_id = a.id and n.status <> 'anulada'), '[]'::jsonb)
    ) x
    from atendimentos a left join pacientes p on p.id = a.paciente_id
    where a.data between p_de and p_ate
  ) s;
$$;

-- 5. Pacientes: busca e ficha
create or replace function public.sistema_pacientes(p_q text)
returns jsonb language sql stable security definer set search_path = 'public' as $$
  select coalesce(jsonb_agg(to_jsonb(r) - 'cpf' || jsonb_build_object('tem_cpf', r.cpf is not null)), '[]'::jsonb) from (
    select id, amigo_id, nome, cpf, celular, primeira_origem, atendimentos, total_pago, primeira_visita, ultima_visita, notas
    from v_pacientes_resumo
    where coalesce(trim(p_q), '') = ''
       or norm_nome(nome) like '%' || norm_nome(p_q) || '%'
       or regexp_replace(coalesce(celular, ''), '\D', '', 'g') like '%' || nullif(regexp_replace(p_q, '\D', '', 'g'), '') || '%'
    order by case when coalesce(trim(p_q), '') = '' then ultima_visita end desc nulls last, nome
    limit 60
  ) r;
$$;

create or replace function public.sistema_paciente(p_id bigint)
returns jsonb language sql stable security definer set search_path = 'public' as $$
  select jsonb_build_object(
    'dados', (select to_jsonb(r) from v_pacientes_resumo r where r.id = p_id),
    'atendimentos', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'data', a.data, 'valor', a.valor, 'procedimentos', a.procedimentos,
                                 'pagamento', a.forma_pagamento, 'obs', a.obs) order by a.data desc)
                              from atendimentos a where a.paciente_id = p_id), '[]'::jsonb),
    'notas', coalesce((select jsonb_agg(jsonb_build_object('id', n.id, 'numero', n.numero, 'tipo', n.tipo, 'valor', n.valor, 'status', n.status,
                                 'emitida_em', n.emitida_em, 'prevista_para', n.prevista_para, 'parcela', n.parcela, 'link', n.nfse_link)
                                 order by coalesce(n.emitida_em, n.prevista_para) desc nulls last)
                       from notas_fiscais n where n.paciente_id = p_id and n.status <> 'anulada'
                         and not (n.fonte = 'planilha_nf' and n.status = 'conciliada_prefeitura')), '[]'::jsonb),
    'agenda', coalesce((select jsonb_agg(jsonb_build_object('dia', g.inicio::date, 'hora', to_char(g.inicio, 'HH24:MI'), 'evento', g.evento,
                                 'status', case when g.sumiu_em is not null or g.cancelado then 'desmarcou' else g.status end) order by g.inicio desc)
                        from amigo.agendamentos g join pacientes p on p.amigo_id = g.patient_id
                        where p.id = p_id and g.inicio > now() - interval '120 days'), '[]'::jsonb)
  );
$$;

-- 6. Notas: pendentes, programadas e emitidas
create or replace function public.sistema_notas(p_ate date)
returns jsonb language sql stable security definer set search_path = 'public' as $$
  select jsonb_build_object(
    'pendentes', coalesce((select jsonb_agg(jsonb_build_object(
        'id', n.id, 'nome', coalesce(p.nome, n.nome_planilha), 'paciente_id', n.paciente_id, 'tipo', n.tipo, 'valor', n.valor,
        'parcela', n.parcela, 'total', n.valor_total_pacote, 'prevista_para', n.prevista_para, 'fonte', n.fonte,
        'emissao_status', n.emissao_status, 'erro', n.emissao_erro, 'atendimento_data', a.data, 'pago', a.valor, 'obs', n.obs)
        order by n.prevista_para nulls first, n.id)
      from notas_fiscais n left join pacientes p on p.id = n.paciente_id left join atendimentos a on a.id = n.atendimento_id
      where n.status = 'pendente' and n.fonte in ('app', 'planilha_nf')), '[]'::jsonb),
    'programadas', coalesce((select jsonb_agg(jsonb_build_object(
        'id', n.id, 'nome', coalesce(p.nome, n.nome_planilha), 'tipo', coalesce(n.tipo, 'consulta'), 'valor', n.valor,
        'parcela', n.parcela, 'total', n.valor_total_pacote, 'prevista_para', n.prevista_para, 'fonte', n.fonte, 'obs', n.obs)
        order by n.prevista_para, n.id)
      from notas_fiscais n left join pacientes p on p.id = n.paciente_id
      where n.status = 'programada' and n.prevista_para <= p_ate), '[]'::jsonb)
  );
$$;

create or replace function public.sistema_notas_emitidas(p_de date, p_ate date, p_q text)
returns jsonb language sql stable security definer set search_path = 'public' as $$
  with e as (
    select distinct on (n.numero) n.*
    from notas_fiscais n
    where n.status in ('emitida', 'cancelada') and n.numero is not null and n.emitida_em between p_de and p_ate
      and n.fonte in ('prefeitura', 'app')
    order by n.numero, (n.whatsapp_enviado_em is not null) desc, (n.prontuario_anexado_em is not null) desc, n.id desc
  ),
  f as (
    select e.*, exists (select 1 from notas_fiscais o where o.numero = e.numero and o.amigo_recibo_link is not null) recibo,
           exists (select 1 from notas_fiscais o where o.numero = e.numero and o.prontuario_anexado_em is not null) pront,
           exists (select 1 from notas_fiscais o where o.numero = e.numero and o.whatsapp_enviado_em is not null) zap,
           (select max(o.nfse_link) from notas_fiscais o where o.numero = e.numero) link
    from e
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'numero', f.numero, 'emitida_em', f.emitida_em, 'tomador', coalesce(f.tomador, f.nome_planilha), 'tipo', f.tipo, 'valor', f.valor,
      'status', f.status, 'recibo', f.recibo, 'prontuario', f.pront, 'whatsapp', f.zap, 'com_recibo', coalesce(f.com_recibo, f.tipo = 'consulta'),
      'link', f.link) order by f.emitida_em desc, f.numero desc), '[]'::jsonb)
  from f
  where coalesce(trim(p_q), '') = '' or norm_nome(coalesce(f.tomador, f.nome_planilha, '')) like '%' || norm_nome(p_q) || '%'
     or f.numero = trim(p_q) or regexp_replace(coalesce(f.cpf_tomador, ''), '\D', '', 'g') = regexp_replace(p_q, '\D', '', 'g');
$$;

-- 7. Aprovar e emitir pendentes (com valor ajustado, se vier)
create or replace function public.sistema_nf_aprovar(p_itens jsonb, p_por text)
returns jsonb language plpgsql security definer set search_path = 'public' as $$
declare v_it jsonb; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text;
begin
  if not exists (select 1 from vault.secrets where name = 'GITHUB_DISPATCH_TOKEN') then
    return jsonb_build_object('ok', false, 'erro', 'emissão automática não ligada (falta o token do GitHub)');
  end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    if (v_it->>'valor') is not null then
      update notas_fiscais set valor = (v_it->>'valor')::numeric
       where id = (v_it->>'id')::bigint and status = 'pendente' and emissao_status is distinct from 'enviando';
    end if;
    v_ids := v_ids || (v_it->>'id')::bigint;
  end loop;
  if exists (select 1 from notas_fiscais where id = any(v_ids) and coalesce(valor, 0) <= 0) then
    return jsonb_build_object('ok', false, 'erro', 'Tem nota sem valor');
  end if;
  v_n := nf_aprovar(v_ids, p_por);
  if v_n > 0 then begin v_req := nf_disparar(v_ids); exception when others then v_erro := sqlerrm; end; end if;
  return jsonb_build_object('ok', v_erro is null, 'aprovadas', v_n, 'erro', v_erro);
end $$;

-- 8. Nota avulsa a partir de um atendimento (igual ao "Emitir NF agora" do app)
create or replace function public.sistema_nf_emitir(p_atendimento bigint, p_itens jsonb, p_por text, p_chave text)
returns jsonb language plpgsql security definer set search_path = 'public' as $$
declare v_at record; v_it jsonb; v_k int := 0; v_id bigint; v_ids bigint[] := '{}'; v_n int; v_req bigint; v_erro text; v_cpf text;
        v_dia date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if not exists (select 1 from vault.secrets where name = 'GITHUB_DISPATCH_TOKEN') then
    return jsonb_build_object('ok', false, 'erro', 'emissão automática não ligada (falta o token do GitHub)');
  end if;
  if coalesce(p_chave, '') !~ '^[0-9a-zA-Z-]{8,64}$' then return jsonb_build_object('ok', false, 'erro', 'chave inválida'); end if;
  if exists (select 1 from notas_fiscais where fonte_ref like 'sistema:' || p_chave || ':%') then
    return jsonb_build_object('ok', true, 'repetido', true);
  end if;
  select a.id, a.paciente_id, a.nome_planilha, a.data into v_at from atendimentos a where a.id = p_atendimento;
  if v_at.id is null then return jsonb_build_object('ok', false, 'erro', 'atendimento não encontrado'); end if;
  for v_it in select * from jsonb_array_elements(p_itens) loop
    v_k := v_k + 1;
    if (v_it->>'tipo') not in ('consulta', 'imposto') or coalesce((v_it->>'valor')::numeric, 0) <= 0 then
      return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': tipo ou valor inválido');
    end if;
    v_cpf := regexp_replace(coalesce(v_it->>'cpf', ''), '\D', '', 'g');
    if length(v_cpf) <> 11 then return jsonb_build_object('ok', false, 'erro', 'Nota ' || v_k || ': CPF precisa de 11 números'); end if;
    insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, prevista_para, status, obs, match, fonte, fonte_ref,
                               tomador, cpf_tomador, com_recibo, entrega_auto)
    values (v_at.paciente_id, v_at.id, v_at.nome_planilha, v_it->>'tipo', (v_it->>'valor')::numeric, v_dia, 'pendente',
            'emitida pelo sistema web', 'app', 'app', 'sistema:' || p_chave || ':' || v_k,
            nullif(trim(v_it->>'nome'), ''), v_cpf, coalesce((v_it->>'recibo')::boolean, v_it->>'tipo' = 'consulta'), true)
    returning id into v_id;
    update pacientes set cpf = v_cpf, cpf_fonte = 'sistema', cpf_conferido_em = now()
     where id = v_at.paciente_id and coalesce(cpf, '') = '' and lower(nome) = lower(trim(v_it->>'nome'));
    v_ids := v_ids || v_id;
  end loop;
  if v_k = 0 then return jsonb_build_object('ok', false, 'erro', 'Nenhuma nota'); end if;
  v_n := nf_aprovar(v_ids, p_por);
  begin v_req := nf_disparar(v_ids); exception when others then v_erro := sqlerrm; end;
  return jsonb_build_object('ok', v_erro is null, 'notas', to_jsonb(v_ids), 'aprovadas', v_n, 'erro', v_erro);
end $$;

-- Atendimentos recentes de uma paciente para escolher na emissão
create or replace function public.sistema_atendimentos_paciente(p_id bigint)
returns jsonb language sql stable security definer set search_path = 'public' as $$
  select jsonb_build_object(
    'paciente', (select jsonb_build_object('id', id, 'nome', nome, 'cpf', cpf) from pacientes where id = p_id),
    'atendimentos', coalesce((select jsonb_agg(jsonb_build_object('id', a.id, 'data', a.data, 'valor', a.valor, 'procedimentos', a.procedimentos,
        'em_nota', coalesce((select sum(n.valor) from notas_fiscais n where n.atendimento_id = a.id and n.status in ('emitida','pendente','programada')), 0))
        order by a.data desc) from (select * from atendimentos where paciente_id = p_id order by data desc limit 8) a), '[]'::jsonb)
  );
$$;

-- 9. Compras no Mercado Livre
create or replace function public.sistema_compras_ml()
returns jsonb language sql stable security definer set search_path = 'public' as $$
  select jsonb_build_object(
    'itens', coalesce((select jsonb_agg(jsonb_build_object('id', c.id, 'data', c.data, 'titulo', c.titulo, 'item', c.item, 'categoria', c.categoria,
        'qtd', c.qtd, 'valor', c.valor_total, 'un', c.un_por_embalagem, 'unidade', c.unidade, 'situacao', c.situacao, 'produto_id', c.produto_id)
        order by c.data desc, c.id desc) from compras_ml c), '[]'::jsonb)
  );
$$;

revoke all on function public.sistema_envio_marcar(bigint, text, boolean, text), public.sistema_agenda(date, date),
  public.sistema_atendimentos(date, date), public.sistema_pacientes(text), public.sistema_paciente(bigint),
  public.sistema_notas(date), public.sistema_notas_emitidas(date, date, text), public.sistema_nf_aprovar(jsonb, text),
  public.sistema_nf_emitir(bigint, jsonb, text, text), public.sistema_atendimentos_paciente(bigint), public.sistema_compras_ml()
  from public, anon, authenticated;

-- Hora da última leitura do Amigo (mostrada na Agenda)
create or replace function public.sistema_ultima_sync()
returns timestamptz language sql stable security definer set search_path = '' as $$
  select max(terminado_em) from ops.sync_runs where fonte = 'amigo' and ok;
$$;
revoke all on function public.sistema_ultima_sync() from public, anon, authenticated;
