-- A tela Emitidas escondia notas do Emissor Nacional que vieram da planilha (não têm a cópia da Prefeitura).
do $mig$
declare d text := pg_get_functiondef('public.sistema_notas_emitidas(date,date,text)'::regprocedure); a text := 'and n.fonte in (''prefeitura'', ''app'')';
begin
  if position(a in d) = 0 then raise exception 'trecho não encontrado'; end if;
  execute replace(d, a, 'and (n.fonte in (''prefeitura'', ''app'') or (n.fonte = ''planilha_nf'' and n.emissao_status = ''emitida'' and n.codigo_verificacao ~ ''^[0-9A-Z]{50}$''))');
end $mig$;
