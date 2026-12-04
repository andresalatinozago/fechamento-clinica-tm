-- Histórico de compras do Mercado Livre (dez/2022 a nov/2026), carregado em 02/12/2026 (1.098 linhas).
create table public.compras_ml (
  id bigint generated always as identity primary key,
  ref text unique not null,
  data date,
  titulo text not null,
  item text not null,
  categoria text,
  qtd integer,
  valor_total numeric(12,2),
  un_por_embalagem numeric(12,2),
  unidade text,
  un_estimado boolean not null default false,
  situacao text not null default 'Comprado' check (situacao in ('Comprado','Reembolsado')),
  produto_id bigint references public.estoque_produtos(id),
  criado_em timestamptz not null default now()
);
comment on table public.compras_ml is 'Histórico de compras da Thaissa no Mercado Livre (dez/2022 a nov/2026), um registro por item de pedido. item = nome agrupado; un_por_embalagem lido do título (un_estimado = inferido pelo preço).';
create index on public.compras_ml (item);
create index on public.compras_ml (data);
alter table public.compras_ml enable row level security;

create view public.v_compras_ml_itens with (security_invoker = on) as
with base as (
  select *, qtd * un_por_embalagem as total_un from public.compras_ml where situacao = 'Comprado'
), ev as (
  select item, data, sum(total_un) un from base where data is not null group by item, data
), evs as (
  select item, count(*) n_datas, min(data) primeira, max(data) ultima,
         sum(un) filter (where data < (select max(data) from ev e2 where e2.item = ev.item)) un_antes,
         sum(un) filter (where data = (select max(data) from ev e2 where e2.item = ev.item)) un_ultima
  from ev group by item
)
select b.item,
       max(b.categoria) categoria,
       max(b.unidade) unidade,
       count(*) compras,
       max(b.data) ultima_compra,
       sum(b.valor_total) valor_total,
       sum(b.qtd) qtd_embalagens,
       sum(b.total_un) total_un,
       round(sum(b.valor_total) / nullif(sum(b.total_un),0), 4) preco_por_un,
       round(sum(b.valor_total) / count(*), 2) media_por_compra,
       bool_or(b.un_estimado) tem_estimativa,
       case when e.n_datas >= 2 then round((e.ultima - e.primeira)::numeric / (e.n_datas - 1)) end compra_a_cada_dias,
       case when e.n_datas >= 2 and e.un_antes > 0 then
         e.ultima + round(e.un_ultima / (e.un_antes / (e.ultima - e.primeira)))::int end proxima_compra_prevista,
       case when e.n_datas >= 2 and e.un_antes > 0 then
         (e.ultima + round(e.un_ultima / (e.un_antes / (e.ultima - e.primeira)))::int) - current_date end dias_ate_proxima
from base b left join evs e using (item)
group by b.item, e.n_datas, e.primeira, e.ultima, e.un_antes, e.un_ultima;
