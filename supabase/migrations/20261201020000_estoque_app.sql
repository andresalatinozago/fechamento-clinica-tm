-- App de estoque (celular): gravação atômica da entrada e da baixa manual.

-- p = { id, data_chegada, fornecedor, nf_numero, nf_foto_path, valor_total, bonificacao, obs,
--       itens: [{ produto_id | novo:{nome,categoria,unidade,unidade_compra,fator_compra,minimo,controla_lote},
--                 quantidade (na unidade de compra, se houver), lote, validade, valor (total do item, opcional) }] }
create or replace function public.estoque_registrar_entrada(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  eid uuid := coalesce((p->>'id')::uuid, gen_random_uuid());
  fid int; it jsonb; pid int; prod record; q numeric; fat numeric; custo numeric; bonif boolean;
  saida jsonb := '[]'::jsonb;
begin
  if exists (select 1 from public.estoque_entradas where id = eid) then
    return jsonb_build_object('ok', true, 'repetido', true, 'id', eid);
  end if;
  if jsonb_typeof(p->'itens') <> 'array' or jsonb_array_length(p->'itens') = 0 then
    raise exception 'Nenhum produto na entrada';
  end if;
  bonif := coalesce((p->>'bonificacao')::boolean, false);

  if nullif(trim(p->>'fornecedor'), '') is not null then
    insert into public.estoque_fornecedores (nome) values (trim(p->>'fornecedor'))
    on conflict (nome) do update set nome = excluded.nome
    returning id into fid;
  end if;

  insert into public.estoque_entradas (id, data_chegada, fornecedor_id, nf_numero, nf_foto_path, valor_total, bonificacao, obs)
  values (eid, coalesce((p->>'data_chegada')::date, (now() at time zone 'America/Sao_Paulo')::date), fid,
          nullif(trim(p->>'nf_numero'), ''), nullif(p->>'nf_foto_path', ''),
          nullif(p->>'valor_total', '')::numeric, bonif, nullif(trim(p->>'obs'), ''));

  for it in select * from jsonb_array_elements(p->'itens') loop
    pid := nullif(it->>'produto_id', '')::int;
    if pid is null and it ? 'novo' then
      insert into public.estoque_produtos (nome, categoria, unidade, unidade_compra, fator_compra, minimo, controla_lote, baixa_no_fechamento, fornecedor_id)
      values (
        trim(it->'novo'->>'nome'),
        coalesce(nullif(it->'novo'->>'categoria', ''), 'insumos'),
        coalesce(nullif(trim(it->'novo'->>'unidade'), ''), 'unidade'),
        nullif(trim(it->'novo'->>'unidade_compra'), ''),
        greatest(coalesce(nullif(it->'novo'->>'fator_compra', '')::numeric, 1), 1),
        nullif(it->'novo'->>'minimo', '')::numeric,
        coalesce((it->'novo'->>'controla_lote')::boolean, (it->'novo'->>'categoria') in ('injetaveis','anestesicos')),
        (it->'novo'->>'categoria') = 'injetaveis',
        fid)
      on conflict (nome) do update set ativo = true
      returning id into pid;
    end if;
    if pid is null then raise exception 'Produto sem identificação'; end if;

    select * into prod from public.estoque_produtos where id = pid;
    if not found then raise exception 'Produto % não existe', pid; end if;
    if prod.fornecedor_id is null and fid is not null then
      update public.estoque_produtos set fornecedor_id = fid where id = pid;
    end if;

    q := nullif(it->>'quantidade', '')::numeric;
    if q is null or q <= 0 then raise exception 'Quantidade de % inválida', prod.nome; end if;
    fat := case when prod.unidade_compra is not null then prod.fator_compra else 1 end;
    if prod.controla_lote and (nullif(trim(it->>'lote'), '') is null or nullif(it->>'validade', '') is null) then
      raise exception 'Lote e validade de % são obrigatórios', prod.nome;
    end if;
    custo := case when bonif then 0
                  when nullif(it->>'valor', '') is not null then round((it->>'valor')::numeric / (q * fat), 4)
             end;

    insert into public.estoque_movimentos (produto_id, tipo, quantidade, data, lote, validade, custo_unitario, entrada_id)
    values (pid, 'entrada', q * fat, coalesce((p->>'data_chegada')::date, (now() at time zone 'America/Sao_Paulo')::date),
            nullif(trim(it->>'lote'), ''), nullif(it->>'validade', '')::date, custo, eid);

    saida := saida || jsonb_build_object('produto_id', pid, 'nome', prod.nome, 'quantidade', q * fat, 'unidade', prod.unidade);
  end loop;

  return jsonb_build_object('ok', true, 'id', eid, 'itens', saida);
end $$;

revoke all on function public.estoque_registrar_entrada(jsonb) from public, anon, authenticated;
grant execute on function public.estoque_registrar_entrada(jsonb) to service_role;

-- Baixa manual: usei / descartei / venceu
create or replace function public.estoque_registrar_baixa(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare pid int := (p->>'produto_id')::int; q numeric := nullif(p->>'quantidade', '')::numeric; t text := coalesce(p->>'tipo', 'uso');
begin
  if t not in ('uso','descarte','vencido') then raise exception 'Tipo inválido'; end if;
  if q is null or q <= 0 then raise exception 'Quantidade inválida'; end if;
  if not exists (select 1 from public.estoque_produtos where id = pid) then raise exception 'Produto não existe'; end if;
  insert into public.estoque_movimentos (produto_id, tipo, quantidade, data, lote, validade, obs)
  values (pid, t, -q, (now() at time zone 'America/Sao_Paulo')::date, nullif(trim(p->>'lote'), ''),
          (select l.validade from public.v_estoque_lotes l where l.produto_id = pid and l.lote = nullif(trim(p->>'lote'), '') limit 1),
          nullif(trim(p->>'obs'), ''));
  return jsonb_build_object('ok', true);
end $$;

revoke all on function public.estoque_registrar_baixa(jsonb) from public, anon, authenticated;
grant execute on function public.estoque_registrar_baixa(jsonb) to service_role;
