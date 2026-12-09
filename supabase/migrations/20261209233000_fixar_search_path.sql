-- Advisor 0011 (function_search_path_mutable): fixa search_path nas funções utilitárias.
-- Todas só usam funções de pg_catalog, então search_path vazio é seguro (testado com rollback em 09/12/2026).
alter function public.norm_nome(text) set search_path = '';
alter function public.parse_valor_br(text) set search_path = '';
alter function public.abas_mes_recentes() set search_path = '';
alter function amigo.status_de(jsonb) set search_path = '';
