-- Conferência "agendamos no WhatsApp e não está no Amigo".
-- As linhas são gravadas quando alguém pede ao Claude para varrer as conversas (Metrics).
-- O site só compara com o espelho do Amigo; não lê o WhatsApp.

create table if not exists public.conferencia_whatsapp (
  id bigserial primary key,
  tipo text not null check (tipo in ('agendou', 'desmarcou')),
  nome text not null,
  telefone text not null,
  dia date,
  hora text,
  mensagem_em timestamptz not null,
  trecho text,
  chat_id text,
  varredura_em timestamptz not null default now(),
  resolvido_em timestamptz,
  resolvido_por text,
  unique (telefone, tipo, mensagem_em)
);
alter table public.conferencia_whatsapp enable row level security;

create or replace function public.sistema_conferencia()
returns jsonb language sql stable security definer set search_path = public as $$
  with ult as (  -- o último combinado de cada telefone vale
    select distinct on (right(c.telefone, 8)) c.*
    from conferencia_whatsapp c
    where c.mensagem_em >= now() - interval '21 days'
    order by right(c.telefone, 8), c.mensagem_em desc
  ),
  ag as (
    select a.*, right(regexp_replace(coalesce(a.telefone, ''), '\D', '', 'g'), 8) tel8,
           (a.sumiu_em is null and not coalesce(a.cancelado, false)) ativo
    from amigo.agendamentos a
    where a.inicio >= current_date - 30
      and a.evento !~* '^nf\y' and a.evento !~* 'representante|hands on|laser fabi'
  ),
  cmp as (
    select u.*,
      (select coalesce(jsonb_agg(jsonb_build_object('dia', g.inicio::date, 'hora', to_char(g.inicio, 'HH24:MI'), 'evento', g.evento,
                 'status', case when g.ativo then g.status else 'desmarcou' end) order by g.inicio), '[]'::jsonb)
         from ag g
         where (g.tel8 <> '' and g.tel8 = right(u.telefone, 8))
            or (split_part(norm_nome(g.paciente_nome), ' ', 1) = split_part(norm_nome(u.nome), ' ', 1)
                and length(split_part(norm_nome(u.nome), ' ', 1)) > 2 and u.dia is not null and g.inicio::date = u.dia)
      ) amigo
    from ult u
    where u.resolvido_em is null
  )
  select jsonb_build_object(
    'varredura_em', greatest((select max(varredura_em) from conferencia_whatsapp),
                             (select max(terminado_em) from ops.sync_runs where fonte = 'whatsapp' and ok)),
    'amigo_em', sistema_ultima_sync(),
    'itens', coalesce(jsonb_agg(x order by (x->>'ordem')::int, x->>'dia', x->>'nome'), '[]'::jsonb))
  from (
    select jsonb_build_object(
      'id', c.id, 'tipo', c.tipo, 'nome', c.nome, 'telefone', c.telefone, 'dia', c.dia, 'hora', c.hora,
      'mensagem_em', c.mensagem_em, 'trecho', c.trecho, 'amigo', c.amigo, 'situacao', s.sit,
      'ordem', case s.sit when 'falta' then 1 when 'ainda_ativo' then 1 when 'horario_diferente' then 2 when 'outra_data' then 2
                          when 'desmarcado_no_amigo' then 3 else 9 end) x
    from cmp c
    cross join lateral (
      select case
        when c.tipo = 'agendou' then case
          when exists (select 1 from jsonb_array_elements(c.amigo) e where (e->>'dia')::date = c.dia and e->>'status' <> 'desmarcou'
                       and (c.hora is null or e->>'hora' = c.hora or e->>'status' in ('atendido', 'chegou', 'em_atendimento'))) then 'ok'
          when exists (select 1 from jsonb_array_elements(c.amigo) e where (e->>'dia')::date = c.dia and e->>'status' <> 'desmarcou') then 'horario_diferente'
          when exists (select 1 from jsonb_array_elements(c.amigo) e where (e->>'dia')::date >= c.mensagem_em::date and e->>'status' <> 'desmarcou') then 'outra_data'
          when exists (select 1 from jsonb_array_elements(c.amigo) e where (e->>'dia')::date = c.dia) then 'desmarcado_no_amigo'
          else 'falta' end
        else case  -- pediu para desmarcar: ainda tem horário que já existia antes do pedido?
          -- horário que já existia antes do pedido e não foi mexido desde então
          when exists (select 1 from ag g where g.ativo and g.status not in ('atendido', 'faltou')
                       and g.inicio >= c.mensagem_em at time zone 'America/Sao_Paulo'
                       and g.visto_primeiro_em < c.mensagem_em and g.atualizado_em < c.mensagem_em
                       and g.tel8 <> '' and g.tel8 = right(c.telefone, 8)) then 'ainda_ativo'
          else 'ok' end
      end sit
    ) s
    where c.tipo = 'desmarcou' or c.dia is null or c.dia >= current_date - 7
  ) t;
$$;

create or replace function public.sistema_conferencia_resolver(p_id bigint, p_por text)
returns jsonb language sql volatile security definer set search_path = public as $$
  update conferencia_whatsapp set resolvido_em = now(), resolvido_por = left(p_por, 60) where id = p_id and resolvido_em is null;
  select jsonb_build_object('ok', true);
$$;

revoke all on function public.sistema_conferencia() from public, anon, authenticated;
revoke all on function public.sistema_conferencia_resolver(bigint, text) from public, anon, authenticated;
