-- Estoque · Clínica TM
-- Tabelas acessadas só pelas Edge Functions (service_role). RLS ligado sem políticas = nada público.
-- O saldo de cada produto é a soma das movimentações (entrada +, uso/descarte/vencido -, ajuste +/-).

create table if not exists public.estoque_fornecedores (
  id         serial primary key,
  nome       text not null unique,
  telefone   text,
  contato    text,
  obs        text,
  criado_em  timestamptz not null default now()
);

create table if not exists public.estoque_produtos (
  id                   serial primary key,
  nome                 text not null unique,
  categoria            text not null check (categoria in ('injetaveis','descartaveis','anestesicos','dermocosmeticos','insumos','escritorio')),
  unidade              text not null default 'unidade',   -- como o saldo é contado: frasco, seringa, unidade, caixa
  unidade_compra       text,                              -- como chega na NF, ex.: caixa
  fator_compra         numeric(10,2) not null default 1,  -- 1 unidade_compra = N unidade
  minimo               numeric(10,2),                     -- null = ainda sem mínimo
  fornecedor_id        int references public.estoque_fornecedores(id),
  local                text,                              -- geladeira, armário sala 1...
  controla_lote        boolean not null default false,    -- injetáveis: lote e validade obrigatórios
  baixa_no_fechamento  boolean not null default false,    -- aparece no app de fechamento
  ativo                boolean not null default true,
  obs                  text,
  criado_em            timestamptz not null default now()
);

-- Uma NF (ou recebimento sem NF) que chegou na clínica
create table if not exists public.estoque_entradas (
  id            uuid primary key default gen_random_uuid(),  -- pode vir do celular (evita duplicar em toque duplo)
  data_chegada  date not null,
  fornecedor_id int references public.estoque_fornecedores(id),
  nf_numero     text,
  nf_foto_path  text,                                       -- bucket privado estoque-nf/AAAA/MM/
  valor_total   numeric(10,2),
  bonificacao   boolean not null default false,
  obs           text,
  criado_em     timestamptz not null default now()
);

create table if not exists public.estoque_contagens (
  id         uuid primary key default gen_random_uuid(),
  data       date not null default (now() at time zone 'America/Sao_Paulo')::date,
  obs        text,
  criado_em  timestamptz not null default now()
);

create table if not exists public.estoque_contagem_itens (
  contagem_id uuid not null references public.estoque_contagens(id) on delete cascade,
  produto_id  int  not null references public.estoque_produtos(id),
  esperado    numeric(10,2) not null,
  contado     numeric(10,2) not null,
  primary key (contagem_id, produto_id)
);

create table if not exists public.estoque_movimentos (
  id             bigserial primary key,
  produto_id     int  not null references public.estoque_produtos(id),
  tipo           text not null check (tipo in ('entrada','uso','descarte','vencido','ajuste')),
  quantidade     numeric(10,2) not null,                  -- em unidade de controle; saídas negativas
  data           date not null default (now() at time zone 'America/Sao_Paulo')::date,
  lote           text,
  validade       date,
  custo_unitario numeric(10,2),
  entrada_id     uuid references public.estoque_entradas(id) on delete cascade,
  fechamento_id  uuid references public.fechamentos(id) on delete cascade,
  contagem_id    uuid references public.estoque_contagens(id) on delete cascade,
  paciente_nome  text,
  obs            text,
  criado_em      timestamptz not null default now(),
  check ((tipo = 'entrada' and quantidade > 0) or (tipo in ('uso','descarte','vencido') and quantidade < 0) or tipo = 'ajuste')
);

create index if not exists estoque_mov_produto_idx on public.estoque_movimentos (produto_id, data);
create index if not exists estoque_mov_lote_idx on public.estoque_movimentos (produto_id, lote) where lote is not null;

alter table public.estoque_fornecedores    enable row level security;
alter table public.estoque_produtos        enable row level security;
alter table public.estoque_entradas        enable row level security;
alter table public.estoque_contagens       enable row level security;
alter table public.estoque_contagem_itens  enable row level security;
alter table public.estoque_movimentos      enable row level security;

-- Bucket privado das fotos de NF
insert into storage.buckets (id, name, public)
values ('estoque-nf', 'estoque-nf', false)
on conflict (id) do nothing;

-- Saldo por lote (só o que ainda tem quantidade)
create or replace view public.v_estoque_lotes
with (security_invoker = true) as
select m.produto_id, p.nome, m.lote, max(m.validade) as validade,
       sum(m.quantidade) as saldo,
       max(m.validade) - (now() at time zone 'America/Sao_Paulo')::date as dias_para_vencer
from public.estoque_movimentos m
join public.estoque_produtos p on p.id = m.produto_id
where m.lote is not null
group by m.produto_id, p.nome, m.lote
having sum(m.quantidade) > 0;

-- Saldo, consumo e situação de cada produto
create or replace view public.v_estoque_saldo
with (security_invoker = true) as
with hoje as (select (now() at time zone 'America/Sao_Paulo')::date as d),
mov as (
  select produto_id,
         count(*) as n_mov,
         sum(quantidade) as saldo,
         -- consumo = tudo que saiu nos últimos 60 dias (uso, descarte, vencido e ajustes negativos de contagem)
         -sum(quantidade) filter (where quantidade < 0 and tipo <> 'entrada' and data >= (select d from hoje) - 60) as saiu_60d,
         max(data) filter (where tipo = 'entrada') as ultima_entrada,
         max(data) filter (where contagem_id is not null) as ultima_contagem,
         min(data) as primeiro_mov
  from public.estoque_movimentos group by produto_id
),
custo as (
  select distinct on (produto_id) produto_id, custo_unitario
  from public.estoque_movimentos where tipo = 'entrada' and custo_unitario is not null
  order by produto_id, data desc, id desc
),
val as (
  select produto_id, min(validade) as proxima_validade from public.v_estoque_lotes group by produto_id
)
select p.id as produto_id, p.nome, p.categoria, p.unidade, p.unidade_compra, p.fator_compra,
       p.minimo, p.local, p.controla_lote, p.baixa_no_fechamento,
       f.nome as fornecedor,
       coalesce(m.saldo, 0) as saldo,
       m.n_mov is not null as tem_registro,
       m.ultima_entrada, m.ultima_contagem, c.custo_unitario as ultimo_custo,
       round(coalesce(m.saiu_60d, 0) / greatest(1, least(60, (select d from hoje) - m.primeiro_mov)), 3) as consumo_dia,
       case when coalesce(m.saiu_60d, 0) > 0
            then floor(coalesce(m.saldo, 0) / (m.saiu_60d / greatest(1, least(60, (select d from hoje) - m.primeiro_mov))))::int
       end as cobertura_dias,
       v.proxima_validade,
       case
         when m.n_mov is null then 'contar'
         when coalesce(m.saldo, 0) <= 0 then 'acabou'
         when p.minimo is not null and m.saldo <= p.minimo then 'comprar'
         when coalesce(m.saiu_60d, 0) > 0
              and m.saldo / (m.saiu_60d / greatest(1, least(60, (select d from hoje) - m.primeiro_mov))) < 14 then 'atencao'
         when p.minimo is null then 'sem_minimo'
         else 'ok'
       end as situacao
from public.estoque_produtos p
left join mov m on m.produto_id = p.id
left join custo c on c.produto_id = p.id
left join val v on v.produto_id = p.id
left join public.estoque_fornecedores f on f.id = p.fornecedor_id
where p.ativo;

-- Lista de compras: o que acabou, está no mínimo ou dura menos de 14 dias
create or replace view public.v_estoque_compras
with (security_invoker = true) as
select s.*,
       -- sugestão: repor para 30 dias de consumo ou 2x o mínimo, o que for maior
       greatest(
         ceil(greatest(coalesce(s.consumo_dia, 0) * 30, coalesce(s.minimo, 0) * 2) - s.saldo),
         1
       ) as sugerido
from public.v_estoque_saldo s
where s.situacao in ('acabou','comprar','atencao');

-- Baixa automática pelo app de fechamento: fechamentos.produtos_usados = [{produto_id, quantidade, lote}]
alter table public.fechamentos add column if not exists produtos_usados jsonb not null default '[]';

create or replace function public.estoque_baixa_fechamento()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare it jsonb;
begin
  if jsonb_typeof(new.produtos_usados) <> 'array' or jsonb_array_length(new.produtos_usados) = 0 then
    return new;
  end if;
  delete from public.estoque_movimentos where fechamento_id = new.id;  -- regrava se o fechamento for editado
  for it in select * from jsonb_array_elements(new.produtos_usados) loop
    if (it->>'produto_id') is null or coalesce((it->>'quantidade')::numeric, 0) <= 0 then continue; end if;
    insert into public.estoque_movimentos (produto_id, tipo, quantidade, data, lote, validade, fechamento_id, paciente_nome)
    select (it->>'produto_id')::int, 'uso', -(it->>'quantidade')::numeric,
           (new.data_atendimento at time zone 'America/Sao_Paulo')::date,
           nullif(it->>'lote', ''),
           (select l.validade from public.v_estoque_lotes l where l.produto_id = (it->>'produto_id')::int and l.lote = it->>'lote' limit 1),
           new.id, new.paciente_nome;
  end loop;
  return new;
end $$;

drop trigger if exists trg_estoque_baixa_fechamento on public.fechamentos;
create trigger trg_estoque_baixa_fechamento
after insert or update of produtos_usados on public.fechamentos
for each row execute function public.estoque_baixa_fechamento();

revoke all on function public.estoque_baixa_fechamento() from public, anon, authenticated;

-- Contagem: grava o que foi contado e gera o ajuste da diferença
create or replace function public.estoque_registrar_contagem(p_itens jsonb, p_obs text default null, p_data date default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare cid uuid; it jsonb; esp numeric; cnt numeric; d date;
begin
  d := coalesce(p_data, (now() at time zone 'America/Sao_Paulo')::date);
  insert into public.estoque_contagens (data, obs) values (d, p_obs) returning id into cid;
  for it in select * from jsonb_array_elements(p_itens) loop
    cnt := (it->>'contado')::numeric;
    if cnt is null then continue; end if;
    select coalesce(sum(quantidade), 0) into esp from public.estoque_movimentos where produto_id = (it->>'produto_id')::int;
    insert into public.estoque_contagem_itens (contagem_id, produto_id, esperado, contado)
    values (cid, (it->>'produto_id')::int, esp, cnt);
    -- sempre grava um movimento (mesmo com diferença 0) para o produto contar como "já contado"
    insert into public.estoque_movimentos (produto_id, tipo, quantidade, data, contagem_id, obs)
    values ((it->>'produto_id')::int, 'ajuste', cnt - esp, d, cid, 'contagem');
  end loop;
  return cid;
end $$;

revoke all on function public.estoque_registrar_contagem(jsonb, text, date) from public, anon, authenticated;
grant execute on function public.estoque_registrar_contagem(jsonb, text, date) to service_role;
