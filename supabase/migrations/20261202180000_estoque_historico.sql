-- Histórico do estoque para o sistema web: contagens, entradas e baixas/ajustes, mais recentes primeiro.
create or replace function public.sistema_estoque_historico(p_dias int default 90)
returns jsonb language sql stable security definer set search_path = '' as $$
  with desde as (select (now() - make_interval(days => greatest(coalesce(p_dias, 90), 1))) t),
  cont as (
    select jsonb_build_object(
      'tipo', 'contagem', 'id', c.id::text, 'quando', c.criado_em, 'data', c.data, 'obs', c.obs,
      'itens', coalesce((select jsonb_agg(jsonb_build_object('nome', p.nome, 'unidade', p.unidade,
                  'esperado', i.esperado, 'contado', i.contado) order by p.nome)
                from public.estoque_contagem_itens i join public.estoque_produtos p on p.id = i.produto_id
                where i.contagem_id = c.id), '[]'::jsonb)) j, c.criado_em q
    from public.estoque_contagens c, desde where c.criado_em >= desde.t
  ),
  ent as (
    select jsonb_build_object(
      'tipo', 'entrada', 'id', e.id::text, 'quando', e.criado_em, 'data', e.data_chegada, 'obs', e.obs,
      'fornecedor', f.nome, 'nf', e.nf_numero, 'foto', e.nf_foto_path is not null, 'valor', e.valor_total, 'bonificacao', e.bonificacao,
      'itens', coalesce((select jsonb_agg(jsonb_build_object('nome', p.nome, 'unidade', p.unidade, 'quantidade', m.quantidade,
                  'lote', m.lote, 'validade', m.validade) order by p.nome)
                from public.estoque_movimentos m join public.estoque_produtos p on p.id = m.produto_id
                where m.entrada_id = e.id), '[]'::jsonb)) j, e.criado_em q
    from public.estoque_entradas e left join public.estoque_fornecedores f on f.id = e.fornecedor_id, desde
    where e.criado_em >= desde.t
  ),
  mov as (
    select jsonb_build_object(
      'tipo', m.tipo, 'id', m.id::text, 'quando', m.criado_em, 'data', m.data, 'obs', m.obs,
      'paciente', m.paciente_nome, 'pelo_fechamento', m.fechamento_id is not null,
      'itens', jsonb_build_array(jsonb_build_object('nome', p.nome, 'unidade', p.unidade, 'quantidade', m.quantidade, 'lote', m.lote))) j, m.criado_em q
    from public.estoque_movimentos m join public.estoque_produtos p on p.id = m.produto_id, desde
    where m.criado_em >= desde.t and m.entrada_id is null and m.contagem_id is null
  )
  select coalesce(jsonb_agg(j order by q desc), '[]'::jsonb)
  from (select * from cont union all select * from ent union all select * from mov) x;
$$;
revoke all on function public.sistema_estoque_historico(int) from public, anon, authenticated;
