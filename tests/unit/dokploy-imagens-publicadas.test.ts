import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { describe, expect, it } from "vitest";

const compose = readFileSync("docker-compose.dokploy.yml", "utf8");
const workflow = readFileSync(".github/workflows/publish-image.yml", "utf8");

describe("imagens que o Dokploy instala", () => {
  it("as imagens obrigatórias do compose são publicadas pelo CI", () => {
    const publicadas = [...workflow.split("  build-and-push:")[1]!
      .split("  imagem-do-app-sobe:")[0]!.matchAll(/^\s+- name: (conecta-[\w-]+)$/gm)]
      .map((m) => m[1]);
    const instaladas = [...compose.matchAll(/image: \$\{(?:APP|WORKER|SCHEDULER)_IMAGE:-ghcr\.io\/danilobsantos\/(conecta-[\w-]+):latest\}/g)]
      .map((m) => m[1]);

    expect(instaladas.sort()).toEqual(["conecta-app", "conecta-scheduler", "conecta-worker"]);
    expect(publicadas.sort()).toEqual(expect.arrayContaining(instaladas));
    expect(publicadas).toContain("conecta-voice-agent");
    expect(workflow).toContain("file: Dockerfile.worker");
    expect(workflow).toContain("file: Dockerfile.scheduler");
    expect(workflow).toContain("scripts/sonda-do-laco-de-event-log.ts");
    expect(workflow).toContain("conecta-voice-agent");
    expect(workflow).toContain("docker exec sched sh -lc");
    expect(workflow).toContain("api/v1/cron/event-log-drain");
  });
});

describe("promoção de production e deploy no Dokploy", () => {
  const deploy = workflow.split("\n  deploy-dokploy:\n")[1]!;
  const sha = "a".repeat(40);
  const outroSha = "b".repeat(40);
  const indice = `ghcr.io/exemplo/conecta-app@sha256:${"1".repeat(64)}`;

  it("serializa a promoção com o webhook e espera a CI do próprio SHA", () => {
    expect(workflow).toContain("uses: ./.github/workflows/ci.yml");
    expect(deploy).toContain("needs: [validar-production, juntar-manifestos, imagens-ok]");
    expect(deploy).toContain("needs.validar-production.result == 'success'");
    expect(deploy).toMatch(/group: publicar-e-implantar-production\n {6}cancel-in-progress: false/);
    expect(deploy).toMatch(/^ {6}queue: max$/m);
  });

  it.each([
    [outroSha, outroSha, "webhook-falso", 0, ["consulta"]],
    [sha, outroSha, "webhook-falso", 0, ["consulta", "promove", "consulta"]],
    [sha, sha, "webhook-falso", 0, ["consulta", "promove", "consulta", "webhook"]],
    [sha, sha, "", 1, ["consulta"]],
  ])("protege a promoção se o SHA mudou ou o webhook não foi configurado (%s, %s, %s)", (antes, depois, segredo, status, eventos) => {
    const script = / {8}run: \|\n((?: {10}[^\n]*\n|\n)+)/.exec(deploy)?.[1];
    expect(script).toBeDefined();
    const processo = spawnSync("bash", ["-c", `
      movimentos=0
      gh() {
        [[ "$2" == repos/danilobsantos/DeskcommCRM/git/ref/heads/production ]] || return 2
        echo consulta >&2
        if [ "$movimentos" -eq 0 ]; then echo "$ANTES"; else echo "$DEPOIS"; fi
      }
      docker() {
        [[ "$*" == "buildx imagetools create --tag \${INDICE%@*}:production --tag \${INDICE%@*}:latest $INDICE" ]] || return 2
        movimentos=$((movimentos + 1))
        echo promove >&2
      }
      curl() { echo webhook >&2; echo 200; }
      ${script}
    `], {
      encoding: "utf8",
      env: {
        ...process.env,
        GITHUB_REPOSITORY: "danilobsantos/DeskcommCRM",
        GITHUB_REF: "refs/heads/production",
        GITHUB_SHA: sha,
        MANIFESTOS: JSON.stringify([indice]),
        DOKPLOY_WEBHOOK_SECRET: segredo,
        INDICE: indice,
        ANTES: antes,
        DEPOIS: depois,
      },
    });
    expect(processo.status, processo.stderr).toBe(status);
    expect(processo.stderr.trim().split("\n")).toEqual(eventos);
    if (!segredo) expect(processo.stdout).toContain("DOKPLOY_DEPLOY_WEBHOOK não configurado");
  });
});
