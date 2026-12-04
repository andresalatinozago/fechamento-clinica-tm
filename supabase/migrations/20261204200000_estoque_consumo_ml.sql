-- Consumo estimado pelo histórico do Mercado Livre enquanto não há baixas suficientes no estoque.
-- estoque_produtos.ml_por_unidade: quantas unidades do anúncio (compras_ml.qtd * un_por_embalagem) formam 1 unidade de estoque.
-- 0 = cada embalagem comprada conta 1 unidade de estoque.
alter table public.estoque_produtos add column if not exists ml_por_unidade numeric;

update public.estoque_produtos p set ml_por_unidade = d.div from (values
 (37,100),(34,100),(35,100),(33,100),(32,100),(31,100),(36,100),(40,100),(39,100),(38,100),(29,100),(42,500),(30,100),
 (47,1),(48,10),(72,100),(73,50),(52,1),(41,1),(75,1),(20,1),(45,100),(46,1),(53,50),(54,100),(3,1),(2,100),(4,200),(1,0),
 (27,30),(28,100),(78,1)) d(id, div) where p.id = d.id;

create or replace view public.v_estoque_saldo with (security_invoker = on) as
 WITH hoje AS (
         SELECT (now() AT TIME ZONE 'America/Sao_Paulo'::text)::date AS d
        ), mov AS (
         SELECT estoque_movimentos.produto_id,
            count(*) AS n_mov,
            sum(estoque_movimentos.quantidade) AS saldo,
            - sum(estoque_movimentos.quantidade) FILTER (WHERE estoque_movimentos.quantidade < 0::numeric AND estoque_movimentos.tipo <> 'entrada'::text AND estoque_movimentos.data >= ((( SELECT hoje.d FROM hoje)) - 60)) AS saiu_60d,
            max(estoque_movimentos.data) FILTER (WHERE estoque_movimentos.tipo = 'entrada'::text) AS ultima_entrada,
            max(estoque_movimentos.data) FILTER (WHERE estoque_movimentos.contagem_id IS NOT NULL) AS ultima_contagem,
            min(estoque_movimentos.data) AS primeiro_mov
           FROM estoque_movimentos
          GROUP BY estoque_movimentos.produto_id
        ), custo AS (
         SELECT DISTINCT ON (estoque_movimentos.produto_id) estoque_movimentos.produto_id,
            estoque_movimentos.custo_unitario
           FROM estoque_movimentos
          WHERE estoque_movimentos.tipo = 'entrada'::text AND estoque_movimentos.custo_unitario IS NOT NULL
          ORDER BY estoque_movimentos.produto_id, estoque_movimentos.data DESC, estoque_movimentos.id DESC
        ), val AS (
         SELECT v_estoque_lotes.produto_id,
            min(v_estoque_lotes.validade) AS proxima_validade
           FROM v_estoque_lotes
          GROUP BY v_estoque_lotes.produto_id
        ), ml AS (
         SELECT c.produto_id,
            count(DISTINCT c.data) AS n_compras,
            min(c.data) AS primeira,
            max(c.data) AS ultima,
            sum(CASE WHEN p2.ml_por_unidade = 0 THEN c.qtd::numeric ELSE c.qtd * c.un_por_embalagem / p2.ml_por_unidade END) AS un
           FROM compras_ml c JOIN estoque_produtos p2 ON p2.id = c.produto_id
          WHERE c.situacao = 'Comprado' AND p2.ml_por_unidade IS NOT NULL AND c.data >= ((( SELECT hoje.d FROM hoje)) - 365)
          GROUP BY c.produto_id
        ), base AS (
         SELECT p.*, m.saldo AS m_saldo, m.n_mov, m.ultima_entrada, m.ultima_contagem, c.custo_unitario, v.proxima_validade, f.nome AS forn,
            CASE WHEN COALESCE(m.saiu_60d, 0) > 0 AND (( SELECT hoje.d FROM hoje)) - m.primeiro_mov >= 14
                 THEN m.saiu_60d / GREATEST(1, LEAST(60, (( SELECT hoje.d FROM hoje)) - m.primeiro_mov))::numeric
                 WHEN ml.un > 0 AND ml.n_compras >= 2
                 THEN ml.un / GREATEST(30, (( SELECT hoje.d FROM hoje)) - ml.primeira)::numeric
            END AS cons,
            CASE WHEN COALESCE(m.saiu_60d, 0) > 0 AND (( SELECT hoje.d FROM hoje)) - m.primeiro_mov >= 14 THEN 'baixas' WHEN ml.un > 0 AND ml.n_compras >= 2 THEN 'mercado_livre' END AS fonte,
            ml.n_compras, ml.ultima AS ml_ultima,
            CASE WHEN ml.n_compras > 1 THEN round((ml.ultima - ml.primeira)::numeric / (ml.n_compras - 1)) END AS freq
           FROM estoque_produtos p
             LEFT JOIN mov m ON m.produto_id = p.id
             LEFT JOIN custo c ON c.produto_id = p.id
             LEFT JOIN val v ON v.produto_id = p.id
             LEFT JOIN ml ON ml.produto_id = p.id
             LEFT JOIN estoque_fornecedores f ON f.id = p.fornecedor_id
          WHERE p.ativo
        )
 SELECT b.id AS produto_id,
    b.nome,
    b.categoria,
    b.unidade,
    b.unidade_compra,
    b.fator_compra,
    b.minimo,
    b.local,
    b.controla_lote,
    b.baixa_no_fechamento,
    b.forn AS fornecedor,
    COALESCE(b.m_saldo, 0::numeric) AS saldo,
    b.n_mov IS NOT NULL AS tem_registro,
    b.ultima_entrada,
    b.ultima_contagem,
    b.custo_unitario AS ultimo_custo,
    round(b.cons, 3) AS consumo_dia,
    CASE WHEN b.cons > 0 THEN floor(GREATEST(COALESCE(b.m_saldo, 0), 0) / b.cons)::integer END AS cobertura_dias,
    b.proxima_validade,
        CASE
            WHEN b.n_mov IS NULL THEN 'contar'::text
            WHEN COALESCE(b.m_saldo, 0::numeric) <= 0::numeric THEN 'acabou'::text
            WHEN b.minimo IS NOT NULL AND b.m_saldo <= b.minimo THEN 'comprar'::text
            WHEN b.cons > 0 AND b.m_saldo / b.cons < 21 THEN 'comprar'::text
            WHEN b.cons > 0 AND b.m_saldo / b.cons < 35 THEN 'atencao'::text
            WHEN b.minimo IS NULL AND b.cons IS NULL THEN 'sem_minimo'::text
            ELSE 'ok'::text
        END AS situacao,
    b.fonte AS consumo_fonte,
    b.freq AS compra_a_cada_dias,
    b.ml_ultima AS ultima_compra_ml,
    b.n_compras AS compras_12m
   FROM base b;

create or replace view public.v_estoque_compras with (security_invoker = on) as
 SELECT produto_id, nome, categoria, unidade, unidade_compra, fator_compra, minimo, local, controla_lote, baixa_no_fechamento,
    fornecedor, saldo, tem_registro, ultima_entrada, ultima_contagem, ultimo_custo, consumo_dia, cobertura_dias, proxima_validade, situacao,
    GREATEST(ceil(GREATEST(COALESCE(consumo_dia, 0::numeric) * 60::numeric, COALESCE(minimo, 0::numeric) * 2::numeric) - saldo), 1::numeric) AS sugerido
   FROM v_estoque_saldo s
  WHERE situacao = ANY (ARRAY['acabou'::text, 'comprar'::text, 'atencao'::text]);
