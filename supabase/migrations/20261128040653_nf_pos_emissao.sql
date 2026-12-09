alter table public.notas_fiscais
  add column if not exists amigo_nf_link text,
  add column if not exists amigo_recibo_link text,
  add column if not exists amigo_recibo_atendimento bigint,
  add column if not exists prontuario_anexado_em timestamptz,
  add column if not exists whatsapp_enviado_em timestamptz,
  add column if not exists pos_erro text;

-- Arquivos gerados (PDF da NF e do recibo), guardados no banco
create table if not exists public.nf_arquivos (
  id bigserial primary key,
  nota_id bigint not null references public.notas_fiscais(id),
  tipo text not null check (tipo in ('nf','recibo')),
  nome text not null,
  pdf bytea not null,
  criado_em timestamptz not null default now(),
  unique (nota_id, tipo)
);
alter table public.nf_arquivos enable row level security;

-- Notas emitidas que ainda não passaram pelo pós (PDF, recibo, prontuário, links)
create or replace function public.nf_pos_pendentes(p_ids bigint[] default null)
returns table (id bigint, numero text, codigo text, tipo text, valor numeric, emitida_em date, data_servico date,
               paciente_id bigint, amigo_id bigint, nome text, nfse_link text, tem_nf_pdf boolean, tem_recibo boolean,
               amigo_nf_link text, amigo_recibo_link text, amigo_recibo_atendimento bigint, prontuario_anexado_em timestamptz)
language sql security definer set search_path = public as $$
  select n.id, n.numero, n.codigo_verificacao, n.tipo, n.valor, n.emitida_em, coalesce(n.data_servico, n.prevista_para),
         t.id, t.amigo_id, t.nome, n.nfse_link,
         exists (select 1 from nf_arquivos a where a.nota_id = n.id and a.tipo = 'nf'),
         exists (select 1 from nf_arquivos a where a.nota_id = n.id and a.tipo = 'recibo'),
         n.amigo_nf_link, n.amigo_recibo_link, n.amigo_recibo_atendimento, n.prontuario_anexado_em
  from notas_fiscais n left join pacientes t on t.id = coalesce(n.tomador_paciente_id, n.paciente_id)
  where n.fonte in ('app','planilha_nf') and n.emissao_status = 'emitida'
    and (p_ids is null or n.id = any(p_ids))
    and (n.amigo_nf_link is null or (n.tipo = 'consulta' and n.amigo_recibo_link is null))
  order by n.id;
$$;

create or replace function public.nf_pos_gravar(p_id bigint, p_dados jsonb) returns void
language sql security definer set search_path = public as $$
  update notas_fiscais set
    amigo_nf_link = coalesce(p_dados->>'amigo_nf_link', amigo_nf_link),
    amigo_recibo_link = coalesce(p_dados->>'amigo_recibo_link', amigo_recibo_link),
    amigo_recibo_atendimento = coalesce((p_dados->>'amigo_recibo_atendimento')::bigint, amigo_recibo_atendimento),
    prontuario_anexado_em = coalesce((p_dados->>'prontuario_anexado_em')::timestamptz, prontuario_anexado_em),
    pos_erro = p_dados->>'pos_erro'
  where id = p_id;
$$;

create or replace function public.nf_arquivo_gravar(p_nota bigint, p_tipo text, p_nome text, p_b64 text) returns void
language sql security definer set search_path = public as $$
  insert into nf_arquivos (nota_id, tipo, nome, pdf) values (p_nota, p_tipo, p_nome, decode(p_b64, 'base64'))
  on conflict (nota_id, tipo) do update set nome = excluded.nome, pdf = excluded.pdf, criado_em = now();
$$;

create or replace function public.nf_arquivo_ler(p_nota bigint, p_tipo text) returns text
language sql security definer set search_path = public as $$
  select encode(pdf, 'base64') from nf_arquivos where nota_id = p_nota and tipo = p_tipo;
$$;

revoke all on function public.nf_pos_pendentes(bigint[]), public.nf_pos_gravar(bigint,jsonb), public.nf_arquivo_gravar(bigint,text,text,text), public.nf_arquivo_ler(bigint,text) from public, anon, authenticated;
grant execute on function public.nf_pos_pendentes(bigint[]), public.nf_pos_gravar(bigint,jsonb), public.nf_arquivo_gravar(bigint,text,text,text), public.nf_arquivo_ler(bigint,text) to service_role;
