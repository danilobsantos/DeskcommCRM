"use client";

import { useQueries } from "@tanstack/react-query";

import type { Pessoa } from "@/components/agenda/tipos";
import type { AgendaExterna } from "@/lib/agenda/agenda-externa";
import {
  consultarHorariosLivres,
  type HorariosLivresFiltro,
  type HorariosLivresResposta,
} from "./useHorariosLivres";

type HorariosDaPessoa = {
  slots: HorariosLivresResposta["slots"] | null;
  falhou: boolean;
  publicou: boolean;
  agendaExterna?: AgendaExterna;
};

/**
 * Os horários livres de CADA profissional, para o quadro (#4186).
 *
 * Uma consulta por pessoa à MESMA rota que o painel de marcação e o agente usam
 * (`/api/v1/agenda/horarios-livres` com `owner_user_id` ou `provider_id`) — o quadro não inventa
 * disponibilidade, ele pergunta ao motor linha por linha. A chave do React Query
 * é a MESMA de `useHorariosLivres`, então abrir o painel na pessoa que já foi
 * consultada aqui reaproveita o cache em vez de pedir de novo.
 *
 * Sem `showApiError` por consulta, ao contrário de `useHorariosLivres`: com dez
 * profissionais e a rota fora do ar, seriam dez toasts iguais. A falha volta por
 * pessoa (`falhou`) e o quadro a diz uma vez, em texto.
 */
export function useHorariosLivresPorPessoa(
  tipoId: string | null,
  pessoas: Array<Pick<Pessoa, "id" | "tipo">>,
  recorte: { de: string; ate: string },
): Record<string, HorariosDaPessoa> {
  const resultados = useQueries({
    queries: pessoas.map(({ id, tipo }) => {
      const filtro: HorariosLivresFiltro | null = tipoId
        ? {
            event_type_id: tipoId,
            ...(tipo === "profissional" ? { provider_id: id } : { owner_user_id: id }),
            ...recorte,
          }
        : null;
      return {
        queryKey: ["agenda", "horarios-livres", filtro],
        enabled: filtro !== null,
        retry: false,
        queryFn: () => consultarHorariosLivres(filtro!),
      };
    }),
  });

  const porPessoa: Record<string, HorariosDaPessoa> = {};
  pessoas.forEach(({ id }, i) => {
    const r = resultados[i];
    const data = r?.data;
    if (data && "agendaExterna" in data) {
      porPessoa[id] = {
        slots: null,
        falhou: false,
        publicou: false,
        agendaExterna: data.agendaExterna,
      };
      return;
    }
    porPessoa[id] = {
      slots: data?.slots ?? null,
      falhou: r?.isError ?? false,
      publicou: data?.publicou_horarios ?? true,
    };
  });
  return porPessoa;
}
