import { renderHook } from "@testing-library/react";
import { describe, expect, it, vi } from "vitest";

const estado = vi.hoisted(() => ({ consultas: [] as Array<{ queryKey: unknown[] }> }));

vi.mock("@tanstack/react-query", () => ({
  useQueries: ({ queries }: { queries: Array<{ queryKey: unknown[] }> }) => {
    estado.consultas = queries;
    return queries.map(() => ({ data: undefined, isError: false }));
  },
}));

import { useHorariosLivresPorPessoa } from "./useHorariosLivresPorPessoa";

describe("horários do quadro por pessoa", () => {
  it("consulta usuários e profissionais externos pelos campos distintos", () => {
    const recorte = { de: "2026-09-16T00:00:00Z", ate: "2026-09-17T00:00:00Z" };
    renderHook(() => useHorariosLivresPorPessoa("tipo", [
      { id: "usuario", tipo: "usuario" },
      { id: "externo", tipo: "profissional" },
    ], recorte));
    expect(estado.consultas.map((q) => q.queryKey[2])).toEqual([
      { event_type_id: "tipo", owner_user_id: "usuario", ...recorte },
      { event_type_id: "tipo", provider_id: "externo", ...recorte },
    ]);
  });
});
