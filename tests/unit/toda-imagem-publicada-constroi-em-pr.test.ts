/**
 * TODA IMAGEM QUE O PRODUTO PUBLICA TEM DE SER CONSTRUÍDA EM PR.
 *
 * Cada imagem publicada precisa ser construída em PR. A matriz `conecta-*`
 * publica as quatro receitas; os gates de PR exercitam app, worker, scheduler e
 * voice-agent antes da publicação.
 *
 * O MECANISMO, e é o que esta cerca existe para impedir:
 *
 * O conjunto "publicado" cresce com a matriz e o conjunto "construído em PR"
 * cresce com os jobs de smoke. Esta cerca compara as duas grandezas do próprio
 * workflow, sem uma contagem escrita que envelheça.
 */
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

const WORKFLOW = ".github/workflows/publish-image.yml";
const yml = readFileSync(WORKFLOW, "utf8");

/**
 * O trecho de um job, do cabeçalho até o próximo job. Recorta por JOB, não pela
 * forma `matrix:`/`include:`: quando `imagem-do-app-sobe` ganhou matriz de
 * arquitetura (#1938), o recorte por forma passou a engolir o job inteiro, e o
 * `Dockerfile` do app sumiu do conjunto "construído em PR".
 */
function recorteDoJob(texto: string, nome: string): { antes: string; job: string; depois: string } {
  const linhas = texto.split("\n");
  const iJobs = linhas.findIndex((l) => /^jobs:\s*$/.test(l));
  const i = linhas.findIndex((l, n) => n > iJobs && l === `  ${nome}:`);
  if (iJobs === -1 || i === -1) return { antes: texto, job: "", depois: "" };
  const achado = linhas.findIndex((l, n) => n > i && /^ {2}[A-Za-z0-9_-]+:\s*$/.test(l));
  const fim = achado === -1 ? linhas.length : achado;
  return {
    antes: linhas.slice(0, i).join("\n"),
    job: linhas.slice(i, fim).join("\n"),
    depois: linhas.slice(fim).join("\n"),
  };
}

/** As receitas que a matriz de `build-and-push` publica. */
function receitasPublicadas(texto = yml): string[] {
  const { job } = recorteDoJob(texto, "build-and-push");
  return [...job.matchAll(/^\s+dockerfile:\s*(\S+)\s*$/gm)].flatMap((m) => (m[1] ? [m[1]] : []));
}

/**
 * As receitas que algum job constrói EM PR.
 *
 * `build-and-push` é excluído de propósito: ele é justamente o que não roda em
 * PR, e incluí-lo faria a cerca nascer verde medindo a si mesma.
 */
function receitasConstruidasEmPr(texto = yml): string[] {
  const { antes, depois } = recorteDoJob(texto, "build-and-push");
  return [...`${antes}\n${depois}`.matchAll(/^\s+file:\s*(Dockerfile\S*)\s*$/gm)].flatMap((m) =>
    m[1] ? [m[1]] : [],
  );
}

type Combinacao = Record<string, string>;

/**
 * A matriz local usa somente `include`, com uma combinação independente por
 * imagem `conecta-*`.
 */
function jobsDaMatriz(texto = yml): Combinacao[] {
  const linhas = recorteDoJob(texto, "build-and-push").job.split("\n");
  const iMatriz = linhas.findIndex((l) => /^ {6}matrix:\s*$/.test(l));
  if (iMatriz === -1) return [];
  const eixos: Record<string, string[]> = {};
  const itens: Combinacao[] = [];
  for (const l of linhas.slice(iMatriz + 1)) {
    if (l.trim() === "" || l.trimStart().startsWith("#")) continue;
    if (!/^ {7,}/.test(l)) break;
    const eixo = /^ {8}([a-z_]+):\s*\[(.*)\]\s*$/.exec(l);
    const novoItem = /^ {10}- ([a-z_]+):\s*(.+?)\s*$/.exec(l);
    const campo = /^ {12}([a-z_]+):\s*(.+?)\s*$/.exec(l);
    if (eixo?.[1] && eixo[2] !== undefined) eixos[eixo[1]] = eixo[2].split(",").map((v) => v.trim());
    else if (novoItem?.[1] && novoItem[2]) itens.push({ [novoItem[1]]: novoItem[2] });
    else if (campo?.[1] && campo[2] && itens.length > 0) Object.assign(itens[itens.length - 1] ?? {}, { [campo[1]]: campo[2] });
  }
  const chaves = Object.keys(eixos);
  if (chaves.length === 0) return itens.map((item) => ({ ...item }));
  let combinacoes: Combinacao[] = chaves.length > 0 ? [{}] : [];
  for (const k of chaves) {
    combinacoes = combinacoes.flatMap((c) => (eixos[k] ?? []).map((v) => ({ ...c, [k]: v })));
  }
  const originais = combinacoes.map((c) => ({ ...c }));
  for (const item of itens) {
    let coube = false;
    combinacoes.forEach((c, n) => {
      const original = originais[n] ?? {};
      if (Object.entries(item).every(([k, v]) => !(k in original) || original[k] === v)) {
        Object.assign(c, item);
        coube = true;
      }
    });
    if (!coube) combinacoes.push({ ...item });
  }
  return combinacoes;
}

describe("toda imagem publicada é construída em PR", () => {
  it("o instrumento acha o que precisa achar (guarda de vacuidade)", () => {
    // Sem isto, um regex que parou de casar devolveria dois conjuntos vazios e
    // a cerca ficaria verde sem medir nada.
    expect(receitasPublicadas().length).toBeGreaterThanOrEqual(2);
    expect(receitasConstruidasEmPr().length).toBeGreaterThanOrEqual(2);
    expect(jobsDaMatriz().length).toBeGreaterThanOrEqual(2);
  });

  it("nenhuma receita da matriz fica sem build em PR", () => {
    const emPr = new Set(receitasConstruidasEmPr());
    const descobertas = receitasPublicadas().filter((r) => !emPr.has(r));

    expect(
      descobertas,
      `Estas receitas são PUBLICADAS e nunca construídas em PR: ${descobertas.join(", ")}.\n` +
        `O \`imagens-ok\` fica verde e o defeito só aparece na \`main\`, com a esteira de\n` +
        `publicação travada. Acrescente o build delas a um job que rode em PR\n` +
        `(\`imagem-do-app-sobe\` ou \`imagens-de-fundo-sobem\`) em ${WORKFLOW}.`,
    ).toEqual([]);
  });

  it("os gates de PR iniciam os artefatos locais de app e fundo", () => {
    const app = recorteDoJob(yml, "imagem-do-app-sobe").job;
    const fundo = recorteDoJob(yml, "imagens-de-fundo-sobem").job;
    expect(app).toContain("conecta-smoke:pr");
    expect(fundo).toContain("conecta-worker:pr");
    expect(fundo).toContain("conecta-scheduler:pr");
    expect(fundo).toContain("conecta-voice-agent:pr");
    expect(fundo).toContain("scripts/sonda-voice-agent-na-imagem.sh");
    expect(fundo).toContain("scripts/sonda-do-laco-de-event-log.ts");
    expect(fundo).toContain("/etc/crontabs/root");
  });

  it("a matriz gera um job por imagem e arquitetura", () => {
    const jobs = jobsDaMatriz();
    const pares = new Set(jobs.map((j) => `${j.name ?? "?"} ${j.dockerfile ?? "?"}`));
    const esperado = [
      "conecta-app Dockerfile",
      "conecta-scheduler Dockerfile.scheduler",
      "conecta-voice-agent Dockerfile.voice-agent",
      "conecta-worker Dockerfile.worker",
    ];
    expect(
      [...pares].sort(),
      "A matriz de build-and-push precisa manter as quatro imagens `conecta-*` com sua receita.",
    ).toEqual(esperado.sort());
    expect(jobs).toHaveLength(esperado.length * 2);
    expect([...new Set(jobs.map((j) => j.arch))].sort()).toEqual(["amd64", "arm64"]);
  });

  it("o instrumento enxerga a violação quando ela existe (controle negativo)", () => {
    // Uma receita na matriz que nenhum job de PR nomeia tem de ser pega.
    const sabotado = yml.replace(
      /(matrix:\s*\n\s*include:\s*\n)/,
      "$1          - name: deskcomm-inventada\n            dockerfile: Dockerfile.inventada\n",
    );
    const emPr = new Set(receitasConstruidasEmPr(sabotado));
    expect(receitasPublicadas(sabotado).filter((r) => !emPr.has(r))).toContain("Dockerfile.inventada");
  });

  it("cada build publicado usa o namespace conecta-* e só publica fora de PR", () => {
    const { job } = recorteDoJob(yml, "build-and-push");
    expect(job).toMatch(/^ {4}if: github.event_name != 'pull_request'$/m);
    expect(job).toContain("push-by-digest=true,name-canonical=true,push=true");
    expect(job).not.toMatch(/^\s+tags: \$\{\{ steps\.meta\.outputs\.tags \}\}/m);
    expect(jobsDaMatriz().every((j) => /^conecta-/.test(j.name ?? ""))).toBe(true);
  });

  it("os smokes e os índices usam os digests dos builds da própria rodada", () => {
    const build = recorteDoJob(yml, "build-and-push").job;
    expect(build).toContain("DIGEST: ${{ steps.build.outputs.digest }}");
    expect(build).toContain("name: digest-${{ matrix.name }}-${{ matrix.arch }}");
    for (const nome of ["imagem-do-app-sobe", "imagens-de-fundo-sobem"]) {
      const smoke = recorteDoJob(yml, nome).job;
      expect(smoke).toContain('docker pull --platform "${{ matrix.platform }}" "$ref"');
      expect(smoke).toContain("@${digest}");
    }
    const juntar = recorteDoJob(yml, "juntar-manifestos").job;
    expect(juntar).toContain("needs: [build-and-push, imagem-do-app-sobe, imagens-de-fundo-sobem]");
    expect(juntar).toContain('cat "digests/digest-${img}-amd64/digest"');
    expect(juntar).toContain('cat "digests/digest-${img}-arm64/digest"');
    expect(juntar).toContain('"${imagem}@${amd64}" "${imagem}@${arm64}"');
  });
});
