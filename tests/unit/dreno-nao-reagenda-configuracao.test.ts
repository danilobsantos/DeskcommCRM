/**
 * FALTA DE CREDENCIAL NÃO PAGA A ESCADA DE 2^n (#5862).
 *
 * O dreno é quem decide se um evento volta para a fila. Ele só recebe
 * `HandlerResult` — strings, status e o booleano `permanent` que a ponte do
 * dispatcher preenche quando o handler DEIXA o erro subir. Estes casos provam
 * as duas metades:
 *
 *   1. erro de configuração  → `dead` na PRIMEIRA passada, sem `next_attempt_at`;
 *   2. erro de rede/5xx      → `pending` com a espera de hoje (2^n minutos).
 *
 * O item 2 é controle, não decoração: sem ele, "marcar tudo como permanente"
 * passaria no caso 1 e quebraria o retry que salva a leitura quando o Storage
 * pisca.
 */
import { beforeEach, describe, expect, it } from "vitest";

import { registerHandler } from "@/lib/event-log/dispatcher";
import { drainEventLog } from "@/lib/event-log/drain";

type Linha = Record<string, unknown>;
type Filtro = (linha: Linha) => boolean;

function antesDe(valor: unknown, limite: unknown, inclusivo = false): boolean {
  if (valor === null || valor === undefined || limite === null || limite === undefined) return false;
  const instante = Date.parse(String(valor));
  const teto = Date.parse(String(limite));
  return Number.isFinite(instante) && Number.isFinite(teto) && (inclusivo ? instante <= teto : instante < teto);
}

function filtroOr(expr: string): Filtro {
  return (linha) =>
    expr.split(",").some((parte) => {
      const [, coluna, operador, valor] = parte.match(/^([^.]+)\.(is|lte)\.(.*)$/) ?? [];
      if (operador === "is" && valor === "null") return linha[coluna!] === null;
      if (operador === "lte") return antesDe(linha[coluna!], valor, true);
      throw new Error(`or não suportado: ${expr}`);
    });
}

const estado = {
  eventos: [] as Linha[],
  organizacoes: [] as Linha[],
  updates: [] as Linha[],
  inserts: [] as Linha[],
};

/**
 * Dublê mínimo do `SupabaseClient` no shape que `drain.ts` usa. Não é o dublê
 * do invariante (`tests/invariants/event-log-drain.test.ts`, que traduz para
 * SQL): aqui o objetivo é o veredito do dreno sobre o `HandlerResult`, sem
 * banco.
 */
function criarAdmin() {
  return {
    from(tabela: string) {
      const filtros: Filtro[] = [];
      let modo: "select" | "update" | "insert" = "select";
      let patch: Linha | null = null;
      let colunas: string | null = null;

      const resolver = (): { data: unknown; error: { message: string } | null } => {
        if (tabela === "organizations") {
          return {
            data: estado.organizacoes.filter((linha) => filtros.every((filtro) => filtro(linha))),
            error: null,
          };
        }
        if (tabela === "agent_inbox_items") return { data: null, error: null };
        if (tabela === "event_log") {
          const correspondentes = estado.eventos.filter((linha) =>
            filtros.every((filtro) => filtro(linha)),
          );
          if (modo === "update") {
            for (const linha of correspondentes) Object.assign(linha, patch);
            if (patch?.status !== "processing" && correspondentes.length) estado.updates.push(patch ?? {});
          }
          return {
            data: correspondentes.map((linha) =>
              colunas
                ? Object.fromEntries(colunas.split(",").map((coluna) => [coluna.trim(), linha[coluna.trim()]]))
                : linha,
            ),
            error: null,
          };
        }
        return { data: null, error: null };
      };

      const cadeia: Linha = {
        select: (c: string) => {
          colunas = c;
          return cadeia;
        },
        eq: (coluna: string, valor: unknown) => {
          filtros.push((linha) => linha[coluna] !== null && linha[coluna] !== undefined && linha[coluna] === valor);
          return cadeia;
        },
        is: (coluna: string, valor: unknown) => {
          filtros.push((linha) => linha[coluna] === valor);
          return cadeia;
        },
        lt: (coluna: string, valor: unknown) => {
          filtros.push((linha) => antesDe(linha[coluna], valor));
          return cadeia;
        },
        lte: (coluna: string, valor: unknown) => {
          filtros.push((linha) => antesDe(linha[coluna], valor, true));
          return cadeia;
        },
        neq: (coluna: string, valor: unknown) => {
          filtros.push((linha) => linha[coluna] !== null && linha[coluna] !== undefined && linha[coluna] !== valor);
          return cadeia;
        },
        in: (coluna: string, valores: unknown[]) => {
          filtros.push((linha) => valores.includes(linha[coluna]));
          return cadeia;
        },
        or: (expr: string) => {
          filtros.push(filtroOr(expr));
          return cadeia;
        },
        order: () => cadeia,
        limit: () => cadeia,
        maybeSingle: async () => resolver(),
        update: (p: Linha) => {
          modo = "update";
          patch = p;
          return cadeia;
        },
        insert: async (linha: Linha) => {
          estado.inserts.push(linha);
          return { error: null };
        },
        then: (ok: (v: unknown) => unknown, falha?: (e: unknown) => unknown) =>
          Promise.resolve(resolver()).then(ok, falha),
      };
      return cadeia;
    },
  };
}

function evento(tipo: string, attempts = 0): Linha {
  return {
    id: `ev-${tipo}-${attempts}`,
    organization_id: "org1",
    event_type: tipo,
    entity_kind: "message",
    entity_id: "msg1",
    payload: {},
    metadata: {},
    consumed_by: [],
    attempts,
    status: "pending",
    next_attempt_at: null,
    created_at: new Date().toISOString(),
    updated_at: new Date().toISOString(),
  };
}

/** O `name` que `LlmNotConfiguredError` carrega; o vínculo com a classe real
 *  está em `tests/unit/erro-de-configuracao.test.ts`. */
function semCredencial(): Error {
  const erro = new Error("org sem credencial LLM utilizável");
  erro.name = "llm_not_configured";
  return erro;
}

function ultimaAtualizacao(): Linha {
  return estado.updates[estado.updates.length - 1] ?? {};
}

beforeEach(() => {
  estado.eventos = [];
  estado.organizacoes = [{ id: "org1", status: "active" }];
  estado.updates = [];
  estado.inserts = [];
});

describe("dreno do event_log — configuração ausente × erro passageiro", () => {
  it("erro de configuração que sobe do handler mata o evento na PRIMEIRA passada", async () => {
    registerHandler({
      key: "teste-5862-config",
      events: ["teste.5862.config"],
      naOrgParada: "roda",
      handle: async () => {
        throw semCredencial();
      },
    });
    estado.eventos = [evento("teste.5862.config")];

    const resumo = await drainEventLog(criarAdmin() as never, { limit: 10 });

    // Antes do conserto: `status: "pending"`, `attempts: 1` e
    // `next_attempt_at` 2 minutos adiante — cinco vezes, com o aviso só na
    // última. Agora o evento não tem próximo passo na primeira volta.
    expect(ultimaAtualizacao()).toMatchObject({
      status: "dead",
      attempts: 1,
      next_attempt_at: null,
    });
    expect(resumo.dead).toBe(1);
    expect(resumo.failed).toBe(0);
    // E o aviso da Central sai junto, porque é `dead` que o abre.
    expect(estado.inserts).toHaveLength(1);
    expect(estado.inserts[0]).toMatchObject({ organization_id: "org1", kind: "event_dead" });
  });

  it("erro de rede continua retentável, com a espera de 2^n de hoje", async () => {
    registerHandler({
      key: "teste-5862-rede",
      events: ["teste.5862.rede"],
      naOrgParada: "roda",
      handle: async () => ({
        consumer_key: "teste-5862-rede",
        status: "error",
        detail: "storage_download_failed: 503",
      }),
    });
    estado.eventos = [evento("teste.5862.rede")];

    const antes = Date.now();
    const resumo = await drainEventLog(criarAdmin() as never, { limit: 10 });

    const atualizacao = ultimaAtualizacao();
    expect(atualizacao).toMatchObject({ status: "pending", attempts: 1 });
    expect(resumo.failed).toBe(1);
    expect(estado.inserts).toHaveLength(0);
    // 2^1 = 2 minutos — a escada não mudou para o que ainda pode dar certo.
    const espera = Date.parse(String(atualizacao.next_attempt_at)) - antes;
    expect(espera).toBeGreaterThan(110_000);
    expect(espera).toBeLessThan(130_000);
  });

  it("handler que lança erro comum (não de configuração) segue retentável", async () => {
    registerHandler({
      key: "teste-5862-comum",
      events: ["teste.5862.comum"],
      naOrgParada: "roda",
      handle: async () => {
        throw new Error("boom");
      },
    });
    estado.eventos = [evento("teste.5862.comum")];

    await drainEventLog(criarAdmin() as never, { limit: 10 });

    const atualizacao = ultimaAtualizacao();
    expect(atualizacao).toMatchObject({ status: "pending", attempts: 1 });
    expect(atualizacao.next_attempt_at).toBeTypeOf("string");
  });
});
