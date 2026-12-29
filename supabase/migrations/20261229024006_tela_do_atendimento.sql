-- Tela do atendimento e agenda ligada ao cadastro (pedido do André em 28/12/2026). Só leitura.
create or replace function public.nf_linha_json(n notas_fiscais) returns jsonb language sql stable set search_path to 'public' as $$
  select jsonb_build_object('id', n.id, 'numero', n.numero, 'tipo', coalesce(n.tipo, 'consulta'), 'valor', n.valor, 'status', n.status, 'parcela', n.parcela,
    'emitida_em', n.emitida_em, 'prevista_para', n.prevista_para, 'tomador', n.tomador, 'emissao_status', n.emissao_status, 'erro', n.emissao_erro, 'parou', nf_parou(n),
    'com_recibo', coalesce(n.com_recibo, coalesce(n.tipo, 'consulta') = 'consulta'), 'recibo', n.amigo_recibo_link is not null, 'prontuario', n.prontuario_anexado_em is not null,
    'whatsapp', n.whatsapp_enviado_em is not null, 'rotina', n.emissao_status = 'emitida',
    'link', case when n.status in ('emitida', 'cancelada') then nf_link_ver(n.numero, n.codigo_verificacao, n.nfse_link) end) $$;

create or replace function public.sistema_atendimento(p_id bigint) returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object(
    'id', a.id, 'data', a.data, 'paciente_id', a.paciente_id, 'nome', coalesce(p.nome, a.nome_planilha), 'celular', p.celular, 'valor', coalesce(a.valor, 0),
    'procedimentos', coalesce(f.procedimentos, a.procedimentos, '{}'), 'pagamento', a.forma_pagamento, 'origem', a.origem, 'obs', a.obs, 'fonte', a.fonte, 'dispensa', a.nf_dispensa,
    'fechamento', case when f.id is not null then jsonb_build_object('hora', to_char(f.data_atendimento at time zone 'America/Sao_Paulo', 'HH24:MI'), 'pagamentos', coalesce(f.pagamentos, '[]'::jsonb),
      'parcelas', f.parcelas, 'agendou', f.agendou_proxima, 'proxima', to_char(f.proxima_consulta at time zone 'America/Sao_Paulo', 'YYYY-MM-DD HH24:MI'), 'antiga', f.paciente_antiga,
      'recibo', case when f.recibo_path is not null then f.recibo_token end, 'planilha', f.planilha_status, 'planilha_aba', f.planilha_aba, 'planilha_linha', f.planilha_linha,
      'feito_em', f.criado_em) end,
    'produtos', coalesce((select jsonb_agg(jsonb_build_object('nome', e.nome, 'qtd', abs(m.quantidade)) order by e.nome) from estoque_movimentos m join estoque_produtos e on e.id = m.produto_id where m.fechamento_id = f.id), '[]'::jsonb),
    'agenda', (select jsonb_build_object('hora', to_char(g.inicio, 'HH24:MI'), 'evento', g.evento, 'profissional', g.profissional, 'status', case when g.sumiu_em is not null or g.cancelado then 'desmarcou' else g.status end)
               from amigo.agendamentos g where g.evento !~* '^nf\y' and (g.id = a.amigo_attendance_id or (a.amigo_attendance_id is null and g.patient_id = p.amigo_id and g.inicio::date = a.data))
               order by (g.sumiu_em is null and not coalesce(g.cancelado, false)) desc, g.inicio limit 1),
    'notas', coalesce((select jsonb_agg(nf_linha_json(n) order by n.prevista_para nulls first, n.id) from notas_fiscais n where n.atendimento_id = a.id and n.status <> 'anulada'), '[]'::jsonb),
    'perto', coalesce((select jsonb_agg(nf_linha_json(n) order by n.emitida_em, n.id) from notas_fiscais n where n.paciente_id = a.paciente_id and n.status = 'emitida' and n.numero is not null
               and n.atendimento_id is distinct from a.id and n.emitida_em between a.data - 3 and a.data + 20
               and not exists (select 1 from notas_fiscais o where o.numero = n.numero and nf_eh_nacional(o.codigo_verificacao) = nf_eh_nacional(n.codigo_verificacao) and (o.atendimento_id = a.id or (o.paciente_id = n.paciente_id and o.status = 'emitida' and o.id > n.id)))), '[]'::jsonb))
  from atendimentos a left join pacientes p on p.id = a.paciente_id left join fechamentos f on a.fonte_ref = 'app:' || f.id where a.id = p_id $$;

-- Quem está na agenda e ainda não tem cadastro no sistema (o cadastro nasce no primeiro fechamento): mostra o que o Amigo tem
create or replace function public.sistema_paciente_amigo(p_amigo bigint) returns jsonb language sql stable security definer set search_path to 'public' as $$
  select jsonb_build_object('paciente_id', (select p.id from pacientes p where p.amigo_id = p_amigo limit 1),
    'nome', coalesce((select nome from amigo.pacientes where id = p_amigo), (select g.paciente_nome from amigo.agendamentos g where g.patient_id = p_amigo order by g.inicio desc limit 1)),
    'celular', coalesce((select telefone from amigo.pacientes where id = p_amigo), (select g.telefone from amigo.agendamentos g where g.patient_id = p_amigo order by g.inicio desc limit 1)),
    'agenda', coalesce((select jsonb_agg(jsonb_build_object('dia', g.inicio::date, 'hora', to_char(g.inicio, 'HH24:MI'), 'evento', g.evento,
      'status', case when g.sumiu_em is not null or g.cancelado then 'desmarcou' else g.status end) order by g.inicio desc) from amigo.agendamentos g where g.patient_id = p_amigo), '[]'::jsonb)) $$;
revoke all on function public.nf_linha_json(notas_fiscais), public.sistema_atendimento(bigint), public.sistema_paciente_amigo(bigint) from public, anon, authenticated;
grant execute on function public.nf_linha_json(notas_fiscais), public.sistema_atendimento(bigint), public.sistema_paciente_amigo(bigint) to service_role;

do $mig$
declare d text; a text;
begin
  d := pg_get_functiondef('public.sistema_agenda(date,date)'::regprocedure);
  a := '''id'', a.id, ''patient_id'', a.patient_id,';
  if position(a in d) = 0 then raise exception 'agenda'; end if;
  execute replace(d, a, a || ' ''paciente_id'', (select p.id from pacientes p where p.amigo_id = a.patient_id order by p.id limit 1),
      ''atendimento_id'', (select t.id from atendimentos t left join pacientes p on p.id = t.paciente_id where t.amigo_attendance_id = a.id or (p.amigo_id = a.patient_id and t.data = a.inicio::date)
                         order by (t.amigo_attendance_id = a.id) desc nulls last, t.valor desc nulls last limit 1),');
end $mig$;
