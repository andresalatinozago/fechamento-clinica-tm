-- Pacotes fracionados, "Emitir agora": emite uma parcela programada (do sistema ou da planilha) antes do dia previsto.
-- prevista_para não muda: é por ela que o nf-entrega acha a linha da planilha para marcar como emitida.
create or replace function public.sistema_nf_parcela_emitir(p_id bigint, p_tipo text, p_data date, p_valor numeric, p_whatsapp boolean, p_por text)
returns jsonb language plpgsql security definer set search_path to 'public' as $$
declare v notas_fiscais; r jsonb;
begin
  if p_tipo is null or p_tipo not in ('consulta', 'imposto') then return jsonb_build_object('ok', false, 'erro', 'Escolha o descritivo: consulta ou imposto'); end if;
  select * into v from notas_fiscais where id = p_id for update;
  if v.id is null then return jsonb_build_object('ok', false, 'erro', 'Nota não encontrada'); end if;
  if v.fonte not in ('app', 'planilha_nf') or v.status not in ('programada', 'pendente') or v.emissao_status in ('aprovada', 'enviando', 'emitida') then
    return jsonb_build_object('ok', false, 'erro', 'Essa nota já foi emitida, está sendo emitida ou foi cancelada');
  end if;
  update notas_fiscais set status = 'pendente' where id = p_id;
  r := sistema_nf_aprovar(jsonb_build_array(jsonb_build_object('id', p_id, 'valor', p_valor, 'whatsapp', p_whatsapp, 'tipo', p_tipo, 'data', p_data)), p_por);
  if coalesce((r->>'aprovadas')::int, 0) = 0 then
    update notas_fiscais set status = v.status where id = p_id;
    if (r->>'ok')::boolean then r := jsonb_build_object('ok', false, 'erro', 'A nota não pôde ser aprovada'); end if;
  end if;
  return r;
end $$;
revoke all on function public.sistema_nf_parcela_emitir(bigint, text, date, numeric, boolean, text) from public, anon, authenticated;
grant execute on function public.sistema_nf_parcela_emitir(bigint, text, date, numeric, boolean, text) to service_role;
