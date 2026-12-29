-- Fluxo único de pendências de nota (28/12/2026): "Nota depois" e "Não quer nota" no fechamento; pagos sem nota aparecem em Pendentes.
alter table public.atendimentos add column if not exists nf_dispensa text, add column if not exists nf_dispensa_em timestamptz, add column if not exists nf_dispensa_por text;
alter table public.notas_fiscais add column if not exists retomada_em timestamptz;
create table if not exists public.conferencia_lidas (chat_id text primary key, lida_em timestamptz not null);
alter table public.conferencia_lidas enable row level security;
revoke all on public.conferencia_lidas from anon, authenticated;

create or replace function public.nf_atendimentos_sem_nota() returns jsonb language sql stable security definer set search_path to 'public' as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'data', a.data, 'nome', coalesce(p.nome, a.nome_planilha), 'paciente_id', a.paciente_id, 'valor', a.valor,
      'procedimentos', coalesce(a.procedimentos, '{}'), 'antigo', a.data < date '2026-12-28') order by a.data desc, a.id desc), '[]'::jsonb)
  from atendimentos a left join pacientes p on p.id = a.paciente_id
  where a.valor > 0 and a.data >= date '2026-12-01' and a.nf_dispensa is null
    and not exists (select 1 from notas_fiscais n where n.atendimento_id = a.id and n.status not in ('anulada', 'cancelada')) $$;

create or replace function public.sistema_nf_de_atendimento(p_atendimento bigint, p_tipo text, p_por text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare a atendimentos; v_id bigint; v_hoje date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if p_tipo not in ('consulta', 'imposto') then return jsonb_build_object('ok', false, 'erro', 'Tipo inválido'); end if;
  select * into a from atendimentos where id = p_atendimento for update;
  if a.id is null then return jsonb_build_object('ok', false, 'erro', 'Atendimento não encontrado'); end if;
  if a.paciente_id is null then return jsonb_build_object('ok', false, 'erro', 'Paciente sem cadastro. Use + Emitir nota'); end if;
  select n.id into v_id from notas_fiscais n where n.atendimento_id = a.id and n.status not in ('anulada', 'cancelada') order by n.id desc limit 1;
  if v_id is not null then return jsonb_build_object('ok', true, 'repetido', true, 'notas', jsonb_build_array(v_id)); end if;
  insert into notas_fiscais (paciente_id, atendimento_id, nome_planilha, tipo, valor, prevista_para, data_servico, status, obs, match, fonte, fonte_ref, com_recibo, entrega_auto)
  values (a.paciente_id, a.id, a.nome_planilha, p_tipo, a.valor, v_hoje, case when p_tipo = 'consulta' then a.data end, 'pendente', 'Colocada em Pendentes por ' || replace(p_por, 'sistema:', ''), 'app', 'app',
          'sistema:at' || a.id || ':' || (select count(*) + 1 from notas_fiscais n where n.fonte_ref like 'sistema:at' || a.id || ':%'), p_tipo = 'consulta', false)
  returning id into v_id;
  update atendimentos set nf_dispensa = null, nf_dispensa_em = null, nf_dispensa_por = null where id = a.id and nf_dispensa is not null;
  return jsonb_build_object('ok', true, 'notas', jsonb_build_array(v_id));
end $$;

create or replace function public.sistema_nf_dispensar(p_atendimento bigint, p_por text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
begin
  update atendimentos a set nf_dispensa = 'nao_precisa', nf_dispensa_em = now(), nf_dispensa_por = replace(p_por, 'sistema:', '')
   where a.id = p_atendimento and not exists (select 1 from notas_fiscais n where n.atendimento_id = a.id and n.status not in ('anulada', 'cancelada'));
  if not found then return jsonb_build_object('ok', false, 'erro', 'Este atendimento já tem nota'); end if;
  return jsonb_build_object('ok', true);
end $$;

-- Nota que parou no meio (emissão, ou recibo/prontuário): a secretária pede de novo. Repetir é seguro: a rotina confere no governo antes de emitir.
create or replace function public.nf_parou(n notas_fiscais) returns boolean language sql stable set search_path to 'public' as $$
  select coalesce(n.retomada_em, '-infinity') < now() - interval '15 minutes' and (
    (n.status = 'pendente' and n.emissao_status in ('aprovada', 'enviando') and n.aprovada_em < now() - interval '15 minutes')
    or (n.status = 'emitida' and n.emissao_status = 'emitida' and n.emitida_ws_em between now() - interval '30 days' and now() - interval '15 minutes'
        and (n.amigo_nf_link is null or (coalesce(n.com_recibo, n.tipo = 'consulta') and n.amigo_recibo_link is null)))) $$;
create or replace function public.sistema_nf_retomar(p_id bigint, p_por text) returns jsonb
language plpgsql security definer set search_path to 'public' as $$
declare n notas_fiscais;
begin
  select * into n from notas_fiscais where id = p_id for update;
  if n.id is null or not nf_parou(n) then return jsonb_build_object('ok', false, 'erro', 'Esta nota já está andando. Aguarde alguns minutos'); end if;
  update notas_fiscais set retomada_em = now() where id = p_id;
  perform nf_disparar(array[p_id]);
  return jsonb_build_object('ok', true);
end $$;

-- O GitHub guarda só uma execução em espera. Cada disparo leva junto as aprovadas que ainda não saíram, para nenhuma se perder.
create or replace function public.nf_disparar(p_ids bigint[]) returns bigint language plpgsql security definer set search_path to '' as $$
declare v_tok text; v_ids bigint[];
begin
  select decrypted_secret into v_tok from vault.decrypted_secrets where name = 'GITHUB_DISPATCH_TOKEN';
  if v_tok is null then raise exception 'Token do GitHub (GITHUB_DISPATCH_TOKEN) não cadastrado no Vault'; end if;
  select array_agg(distinct i order by i) into v_ids from (select unnest(p_ids) i union
    select n.id from public.notas_fiscais n where n.status = 'pendente' and n.emissao_status in ('aprovada', 'enviando') and n.aprovada_em > now() - interval '1 day') x;
  return net.http_post(
    url := 'https://api.github.com/repos/andresalatinozago/clinica-tm-automacoes/dispatches',
    headers := jsonb_build_object('authorization', 'Bearer ' || v_tok, 'accept', 'application/vnd.github+json', 'user-agent', 'clinica-tm-supabase', 'content-type', 'application/json'),
    body := jsonb_build_object('event_type', 'nf-auto', 'client_payload', jsonb_build_object('nota_ids', array_to_string(v_ids, ','))),
    timeout_milliseconds := 20000);
end $$;
revoke all on function public.nf_atendimentos_sem_nota(), public.sistema_nf_de_atendimento(bigint, text, text), public.sistema_nf_dispensar(bigint, text), public.nf_parou(notas_fiscais), public.sistema_nf_retomar(bigint, text), public.nf_disparar(bigint[]) from public, anon, authenticated;
grant execute on function public.nf_atendimentos_sem_nota(), public.sistema_nf_de_atendimento(bigint, text, text), public.sistema_nf_dispensar(bigint, text), public.nf_parou(notas_fiscais), public.sistema_nf_retomar(bigint, text), public.nf_disparar(bigint[]) to service_role;

do $mig$
declare d text; r record;
begin
  for r in select * from (values
    ('public.sistema_notas(date)', '''avulsa'', n.fonte_ref like ''sistema:%'',', '''avulsa'', n.fonte_ref like ''sistema:%'', ''parou'', nf_parou(n),'),
    ('public.sistema_notas(date)', '''programadas'', coalesce(', '''sem_nota'', nf_atendimentos_sem_nota(), ''programadas'', coalesce('),
    ('public.sistema_notas_emitidas(date,date,text)', '''cancelar_em'', f.cancelar_pedido_em,', '''cancelar_em'', f.cancelar_pedido_em, ''parou_id'', (select max(o.id) from notas_fiscais o where o.numero = f.numero and public.nf_eh_nacional(o.codigo_verificacao) = public.nf_eh_nacional(f.codigo_verificacao) and nf_parou(o)),'),
    ('public.sistema_atendimentos(date,date)', '''fonte'', a.fonte,', '''fonte'', a.fonte, ''dispensa'', a.nf_dispensa,'),
    ('public.nf_ligar_atendimento(bigint[])', 'o.status <> ''anulada''', 'o.status not in (''anulada'', ''cancelada'')'),
    ('public.nf_ligar_atendimento(bigint[])', 'if v_at is not null then ', 'if v_at is not null then update atendimentos set nf_dispensa = null, nf_dispensa_em = null, nf_dispensa_por = null where id = v_at and nf_dispensa is not null; '),
    ('public.fechamento_para_atendimento()', 'if aid is null then return new; end if;', 'if aid is null then return new; end if;
  if new.nf_tipo = ''nao_quer'' then update public.atendimentos set nf_dispensa = ''nao_quer'', nf_dispensa_em = now(), nf_dispensa_por = ''app de fechamento'' where id = aid; end if;'),
    ('public.nf_para_entrega(bigint[])', 'substring(n.fonte_ref from 5 for 36)::uuid end)', 'substring(n.fonte_ref from 5 for 36)::uuid
    when n.fonte_ref like ''sistema:%'' then (select substring(x.fonte_ref from 5 for 36)::uuid from atendimentos x where x.id = n.atendimento_id and x.fonte_ref ~ ''^app:[0-9a-f-]{36}$'') end)')
  ) v(f, a, b) loop
    d := pg_get_functiondef(r.f::regprocedure);
    if position(r.a in d) = 0 then raise exception 'trecho não achado em %: %', r.f, r.a; end if;
    execute replace(d, r.a, r.b);
  end loop;
end $mig$;
