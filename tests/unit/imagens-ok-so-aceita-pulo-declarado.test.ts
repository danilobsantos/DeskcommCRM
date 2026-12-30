/**
 * `imagens-ok` aceita somente os três estados declarados: publicação, PR que
 * alcança imagens e PR que não alcança. Falha ou `skipped` inesperado reprova.
 */
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";

import { describe, expect, it } from "vitest";

function scriptDoImagensOk(): string {
  const linhas = readFileSync(".github/workflows/publish-image.yml", "utf-8").split("\n");
  const job = linhas.findIndex((l) => l === "  imagens-ok:");
  const run = linhas.findIndex((l, i) => i > job && /^\s+run: \|$/.test(l));
  const indent = (linhas[run + 1] ?? "").match(/^\s*/)![0].length;
  const corpo: string[] = [];
  for (const l of linhas.slice(run + 1)) {
    if (l.trim() && l.match(/^\s*/)![0].length < indent) break;
    corpo.push(l.slice(indent));
  }
  return corpo.join("\n");
}

const DESFECHOS = "success failure skipped cancelled";

function combinacoesAceitas(): string[] {
  const programa = `
for EVENTO in pull_request push; do
 for ALCANCE in sim nao; do
  for PORTAO in ${DESFECHOS}; do
   for BUILD in ${DESFECHOS}; do
    for MANIFESTO in ${DESFECHOS}; do
     for APP in ${DESFECHOS}; do
      for FUNDO in ${DESFECHOS}; do
       export EVENTO ALCANCE PORTAO BUILD MANIFESTO APP FUNDO
       ( set -euo pipefail; eval "$SCRIPT_DO_JOB" ) >/dev/null 2>&1
       rc=$?
       [ "$rc" -eq 0 ] && echo "$EVENTO $ALCANCE $PORTAO $BUILD $MANIFESTO $APP $FUNDO"
      done
     done
    done
   done
  done
 done
done
true`;
  return execFileSync("bash", ["-c", programa], {
    env: {
      ...process.env,
      SCRIPT_DO_JOB: scriptDoImagensOk()
        .replaceAll("${{ github.event_name }}", "$EVENTO")
        .replaceAll("${{ needs.a-tag-veio-da-production.result }}", "$PORTAO")
        .replaceAll("${{ needs.a-tag-veio-da-production.outputs.imagem }}", "$ALCANCE")
        .replaceAll("${{ needs.build-and-push.result }}", "$BUILD")
        .replaceAll("${{ needs.juntar-manifestos.result }}", "$MANIFESTO")
        .replaceAll("${{ needs.imagem-do-app-sobe.result }}", "$APP")
        .replaceAll("${{ needs.imagens-de-fundo-sobem.result }}", "$FUNDO"),
    },
    encoding: "utf-8",
  })
    .split("\n")
    .filter(Boolean);
}

describe("imagens-ok só aceita os pulos declarados", () => {
  it("o recorte lê o portão, o alcance e os quatro resultados", () => {
    const script = scriptDoImagensOk();
    for (const v of ["$PORTAO", "$ALCANCE", "$BUILD", "$MANIFESTO", "$APP", "$FUNDO"]) {
      expect(script).toContain(v);
    }
  });

  it("só passam publicação, PR que alcança imagem e PR sem imagem", () => {
    expect(combinacoesAceitas().sort()).toEqual([
      "pull_request nao success skipped skipped skipped skipped",
      "pull_request sim success skipped skipped success success",
      "push sim success success success success success",
    ]);
  });
});
