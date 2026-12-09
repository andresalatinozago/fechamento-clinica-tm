create table if not exists public.pacientes (
  id               bigserial primary key,
  amigo_id         bigint unique,
  nome             text not null,
  nome_norm        text not null,
  cpf              text,
  email            text,
  celular          text,
  idade_amigo      int,
  convenio         text,
  cadastrado_amigo_em timestamptz,
  primeira_origem  text,          -- como conheceu (primeiro registro na planilha)
  criado_em        timestamptz not null default now()
);
create index if not exists pacientes_nome_norm_idx on public.pacientes (nome_norm);
create index if not exists pacientes_cpf_idx on public.pacientes (cpf);

create table if not exists public.atendimentos (
  id               bigserial primary key,
  paciente_id      bigint references public.pacientes(id),
  data             date not null,
  nome_planilha    text not null,
  valor            numeric(12,2),
  procedimentos    text[] not null default '{}',
  forma_pagamento  text,
  origem           text,
  obs              text,
  amigo_attendance_id bigint,
  match            text not null,          -- amigo_mesmo_dia | nome_exato | sem_match
  fonte            text not null,          -- planilha | app
  fonte_ref        text not null unique,   -- aba!linha ou id do fechamento
  importado_em     timestamptz not null default now()
);
create index if not exists atendimentos_paciente_idx on public.atendimentos (paciente_id);
create index if not exists atendimentos_data_idx on public.atendimentos (data);

create table if not exists public.notas_fiscais (
  id               bigserial primary key,
  paciente_id      bigint references public.pacientes(id),
  atendimento_id   bigint references public.atendimentos(id),
  nome_planilha    text,
  numero           text,
  tipo             text,          -- consulta | imposto | null
  valor            numeric(12,2),
  valor_total_pacote numeric(12,2),
  parcela          text,          -- ex.: 3/6
  prevista_para    date,
  emitida_em       date,
  enviada          boolean,
  status           text,          -- emitida | programada | cancelada | nao_encontrada
  obs              text,
  match            text not null,
  fonte            text not null, -- planilha_nf | planilha_mes | prefeitura
  fonte_ref        text not null unique,
  importado_em     timestamptz not null default now()
);
create index if not exists nf_paciente_idx on public.notas_fiscais (paciente_id);
create index if not exists nf_numero_idx on public.notas_fiscais (numero);

alter table public.pacientes enable row level security;
alter table public.atendimentos enable row level security;
alter table public.notas_fiscais enable row level security;

-- carga em lote (usada pela função importador)
create or replace function public.carregar_lote(p_tabela text, p_linhas jsonb) returns int
language plpgsql security definer set search_path = '' as $$
declare n int;
begin
  if p_tabela = 'pacientes' then
    insert into public.pacientes (amigo_id, nome, nome_norm, cpf, email, celular, idade_amigo, convenio, cadastrado_amigo_em, primeira_origem)
    select (x->>'amigo_id')::bigint, x->>'nome', x->>'nome_norm', x->>'cpf', x->>'email', x->>'celular', (x->>'idade_amigo')::int,
           x->>'convenio', (x->>'cadastrado_amigo_em')::timestamptz, x->>'primeira_origem'
    from jsonb_array_elements(p_linhas) x
    on conflict (amigo_id) do update set nome = excluded.nome, nome_norm = excluded.nome_norm, cpf = excluded.cpf, email = excluded.email,
      celular = excluded.celular, idade_amigo = excluded.idade_amigo, convenio = excluded.convenio, primeira_origem = excluded.primeira_origem;
  elsif p_tabela = 'atendimentos' then
    insert into public.atendimentos (paciente_id, data, nome_planilha, valor, procedimentos, forma_pagamento, origem, obs, amigo_attendance_id, match, fonte, fonte_ref)
    select (select p.id from public.pacientes p where p.amigo_id = (x->>'amigo_patient_id')::bigint),
           (x->>'data')::date, x->>'nome_planilha', (x->>'valor')::numeric,
           coalesce((select array_agg(e) from jsonb_array_elements_text(x->'procedimentos') e), '{}'),
           x->>'forma_pagamento', x->>'origem', x->>'obs', (x->>'amigo_attendance_id')::bigint, x->>'match', x->>'fonte', x->>'fonte_ref'
    from jsonb_array_elements(p_linhas) x
    on conflict (fonte_ref) do update set paciente_id = excluded.paciente_id, data = excluded.data, nome_planilha = excluded.nome_planilha,
      valor = excluded.valor, procedimentos = excluded.procedimentos, forma_pagamento = excluded.forma_pagamento, origem = excluded.origem,
      obs = excluded.obs, amigo_attendance_id = excluded.amigo_attendance_id, match = excluded.match;
  elsif p_tabela = 'notas_fiscais' then
    insert into public.notas_fiscais (paciente_id, atendimento_id, nome_planilha, numero, tipo, valor, valor_total_pacote, parcela, prevista_para,
      emitida_em, enviada, status, obs, match, fonte, fonte_ref)
    select (select p.id from public.pacientes p where p.amigo_id = (x->>'amigo_patient_id')::bigint),
           (select a.id from public.atendimentos a where a.fonte_ref = x->>'atendimento_ref'),
           x->>'nome_planilha', x->>'numero', x->>'tipo', (x->>'valor')::numeric, (x->>'valor_total_pacote')::numeric, x->>'parcela',
           (x->>'prevista_para')::date, (x->>'emitida_em')::date, (x->>'enviada')::boolean, x->>'status', x->>'obs', x->>'match', x->>'fonte', x->>'fonte_ref'
    from jsonb_array_elements(p_linhas) x
    on conflict (fonte_ref) do update set paciente_id = excluded.paciente_id, atendimento_id = excluded.atendimento_id, numero = excluded.numero,
      tipo = excluded.tipo, valor = excluded.valor, valor_total_pacote = excluded.valor_total_pacote, parcela = excluded.parcela,
      prevista_para = excluded.prevista_para, emitida_em = excluded.emitida_em, enviada = excluded.enviada, status = excluded.status,
      obs = excluded.obs, match = excluded.match;
  else
    raise exception 'tabela inválida';
  end if;
  get diagnostics n = row_count;
  return n;
end $$;

create or replace function public.exportar_staging(p_tabela text) returns jsonb
language plpgsql security definer set search_path = '' as $$
begin
  if p_tabela = 'planilha' then
    return (select jsonb_agg(jsonb_build_object('aba', aba, 'linha', linha, 'v', valores, 'f', formatados) order by aba, linha) from staging.planilha where aba <> 'Base Consolidada');
  elsif p_tabela = 'amigo_atend' then
    return (select jsonb_agg(jsonb_build_object('id', id, 'patient_id', patient_id, 'inicio', inicio, 'nome', dados->'patient'->>'name',
      'evento', dados->'agenda_event'->>'name', 'cancelado', (dados->>'canceled')::boolean, 'faltou', (dados->>'missed')::boolean, 'status', dados->>'status')) from staging.amigo_atendimentos);
  elsif p_tabela = 'amigo_pac' then
    return (select jsonb_agg(jsonb_build_object('id', id, 'dados', dados)) from staging.amigo_pacientes where dados is not null);
  end if;
  raise exception 'tabela inválida';
end $$;

revoke all on function public.carregar_lote(text, jsonb), public.exportar_staging(text) from public, anon, authenticated;
grant execute on function public.carregar_lote(text, jsonb), public.exportar_staging(text) to service_role;
