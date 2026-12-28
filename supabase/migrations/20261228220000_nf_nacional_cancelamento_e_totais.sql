-- Registro do que foi aplicado em 28/12/2026 pelas migrações nf_nacional_cancelamento_e_total_na_ficha e
-- nf_numeros_nacionais_separados_dos_antigos (texto completo no histórico de migrações do Supabase):
--   nf_nacional_por_numero, nf_nacional_registrar_cancelamento, nf_eh_nacional;
--   nf_pos_pendentes ignora canceladas; sistema_paciente soma as notas do Nacional vindas da planilha;
--   sistema_paciente e sistema_notas_emitidas não misturam número do Nacional com número antigo igual.
select 1;
