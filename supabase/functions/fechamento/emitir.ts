// "Emitir NF agora?" do app de fechamento: validação das notas digitadas.
export interface NotaEmitir { tipo: "consulta" | "imposto"; valor: number; recibo: boolean; nome: string; cpf: string }

export function cpfValido(c: string): boolean {
  c = String(c ?? "").replace(/\D/g, "");
  if (!/^\d{11}$/.test(c) || /^(\d)\1{10}$/.test(c)) return false;
  const dv = (k: number) => { let t = 0; for (let i = 0; i < k; i++) t += Number(c[i]) * (k + 1 - i); const r = (t * 10) % 11; return r === 10 ? 0 : r; };
  return dv(9) === Number(c[9]) && dv(10) === Number(c[10]);
}
export function validarEmitir(itens: NotaEmitir[] | null | undefined): string[] {
  const erros: string[] = [];
  (itens ?? []).forEach((e, i) => {
    const n = (itens!.length > 1) ? ` (nota ${i + 1})` : "";
    if (e.tipo !== "consulta" && e.tipo !== "imposto") erros.push(`Tipo da nota${n}`);
    if (!(e.valor > 0)) erros.push(`Valor da nota${n}`);
    if (!String(e.nome ?? "").trim()) erros.push(`Nome completo${n}`);
    if (!cpfValido(e.cpf)) erros.push(`CPF${n}`);
  });
  return erros;
}
