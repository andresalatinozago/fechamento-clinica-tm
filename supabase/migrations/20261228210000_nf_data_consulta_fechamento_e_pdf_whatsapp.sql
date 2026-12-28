-- Fechamento: data da consulta digitada vai para o descritivo e o recibo. WhatsApp: NF e recibo em PDF.
alter table public.notas_fiscais add column if not exists whatsapp_partes jsonb;
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('nf-envio', 'nf-envio', false, 16777216, array['application/pdf']) on conflict (id) do nothing;
insert into ops.config (chave, valor) values ('entrega_formato', 'link') on conflict (chave) do nothing;
do $mig$
declare d text := pg_get_functiondef('public.nf_emitir_lista(uuid,jsonb)'::regprocedure); a text := 'tipo = ''consulta''), entrega_auto = true';
begin
  if position('data_servico' in d) = 0 then
    if position(a in d) = 0 then raise exception 'trecho não encontrado'; end if;
    execute replace(d, a, a || ',
      data_servico = case when tipo = ''consulta'' then coalesce(nullif(v_it->>''data'', '''')::date, data_servico) end');
  end if;
end $mig$;
