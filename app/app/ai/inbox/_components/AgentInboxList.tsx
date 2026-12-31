"use client";

import { useLocaleDeData } from "@/hooks/i18n/useLocaleDeData";
import { useMemo, useState } from "react";
import Link from "next/link";
import { formatDistanceToNowStrict } from "date-fns";

import { Badge } from "@/components/ui/badge";
import { Button } from "@/components/ui/button";
import { Skeleton } from "@/components/ui/skeleton";
import { Tabs, TabsList, TabsTrigger } from "@/components/ui/tabs";
import {
  useAgentInbox,
  useDispararAcoesParadas,
  useResolveAllInboxItems,
  useUpdateInboxItem,
  type AgentInboxItem,
  type FiltroDeGravidade,
} from "@/hooks/ai/useAgentInbox";
import { kindLabel, SEVERITY_LABEL, type AgentInboxSeverity } from "@/lib/ai/agent-inbox-copy";
import { phoneForDisplay } from "@/lib/channels/phone-variants";
import { agruparAvisosPorNegocio, type GrupoDeAvisos } from "@/lib/ai/inbox-agrupamento";
import { linkDePagamentoSeguro } from "@/lib/cobranca/link";
// Só o TIPO: o módulo é do servidor (logger); o literal abaixo é conferido contra ele.
import type { REF_DO_AVISO_DE_PARADA } from "@/lib/automation/parada-no-assistido";
import { Bell, Check } from "@/lib/ui/icons";
import { useT } from "@/hooks/i18n/useT";
import { ApiError } from "@/lib/api/types";

const SEVERITY_VARIANT: Record<AgentInboxSeverity, "info" | "warning" | "error"> = {
  info: "info",
  warn: "warning",
  critical: "error",
};

const FILTROS_DE_GRAVIDADE: FiltroDeGravidade[] = ["todas", "critical", "warn", "info"];
const PASSO_DO_CARREGAR_MAIS = 50;
const ALCANCE_MAXIMO = 8;

/** `podeDisparar` segue a mesma régua da rota `runs/[runId]/disparar`. */
export function AgentInboxList({ canResolve, podeDisparar = false }: { canResolve: boolean; podeDisparar?: boolean }) {
  const t = useT();
  const [tab, setTab] = useState<"open" | "resolved">("open");
  const [filtro, setFiltro] = useState<FiltroDeGravidade>("todas");
  const [limite, setLimite] = useState(PASSO_DO_CARREGAR_MAIS);
  const [alcance, setAlcance] = useState(1);
  const { data: cachedData, error, isLoading, isError, refetch, isFetching, podeConsultar } = useAgentInbox(tab, {
    gravidade: filtro,
    limite,
    alcance,
  });
  const acessoNegado = error instanceof ApiError && (error.status === 401 || error.status === 403);
  const data = acessoNegado ? undefined : cachedData;
  const update = useUpdateInboxItem();
  const resolveAll = useResolveAllInboxItems();
  const temMais = data ? (data.has_more ?? data.items.length >= limite) : false;

  function trocarAba(v: "open" | "resolved") {
    setTab(v);
    setLimite(PASSO_DO_CARREGAR_MAIS);
    setAlcance(1);
  }

  function trocarFiltro(v: FiltroDeGravidade) {
    setFiltro(v);
    setLimite(PASSO_DO_CARREGAR_MAIS);
    setAlcance(1);
  }

  const disparar = useDispararAcoesParadas();
  // A lista continua 1:1 com os avisos; só a superfície da tela os agrupa.
  const itens = useMemo(() => agruparAvisosPorNegocio(data?.items ?? []), [data]);

  if (!podeConsultar) {
    return (
      <div className="flex min-h-0 flex-1 flex-col items-center justify-center gap-2 py-16 text-center">
        <Bell size={28} className="text-muted-foreground" aria-hidden />
        <p className="text-sm font-medium">{t("A Central de avisos é para quem atende")}</p>
        <p className="text-xs text-muted-foreground">
          {t("Os avisos são pedidos do assistente para as pessoas que atendem. Se precisar deles, peça a quem administra para revisar seu acesso.")}
        </p>
      </div>
    );
  }

  return (
    <div className="flex min-h-0 flex-1 flex-col gap-4">
      <div className="flex flex-wrap items-center justify-between gap-2">
        <Tabs value={tab} onValueChange={(v) => trocarAba(v as "open" | "resolved")}>
          <TabsList>
            <TabsTrigger value="open">
              {t("Abertos")}{data ? ` (${data.open_count}${data.open_count_parcial ? "+" : ""})` : ""}
            </TabsTrigger>
            <TabsTrigger value="resolved">{t("Resolvidos")}</TabsTrigger>
          </TabsList>
        </Tabs>
        {canResolve && tab === "open" && data && data.items.length > 0 ? (
          <Button
            size="sm"
            variant="outline"
            disabled={resolveAll.isPending}
            onClick={() => resolveAll.mutate()}
          >
            <Check size={14} aria-hidden />
            {t("Marcar todos resolvidos")}
          </Button>
        ) : null}
      </div>

      {/* Filtro por gravidade: chips que afunilam a fila sem trocar de aba. */}
      <div className="flex flex-wrap gap-2" role="group" aria-label={t("Filtrar por gravidade")}>
        {FILTROS_DE_GRAVIDADE.map((f) => (
          <Button
            key={f}
            size="sm"
            variant={filtro === f ? "default" : "outline"}
            data-testid={`filtro-severidade-${f}`}
            onClick={() => trocarFiltro(f)}
          >
            {f === "todas" ? t("Todos") : t(SEVERITY_LABEL[f])}
          </Button>
        ))}
      </div>

      {isError ? (
        <div role="alert" className="flex flex-wrap items-center gap-3 rounded-lg border border-border p-4 text-sm">
          <p className="min-w-0 flex-1">{t(acessoNegado ? "Seu acesso aos avisos não está disponível. Confira sua sessão e tente novamente." : data ? "Não foi possível atualizar os avisos. A lista abaixo pode estar desatualizada." : "Não foi possível carregar os avisos. Tente novamente.")}</p>
          <Button variant="outline" size="sm" disabled={isFetching} onClick={() => void refetch()}>{t("Tentar novamente")}</Button>
        </div>
      ) : null}
      {update.isError ? <p role="alert" className="text-sm text-destructive">{t("Não foi possível atualizar este aviso. Tente novamente.")}</p> : null}
      {disparar.isError ? (
        <p role="alert" className="text-sm text-destructive">
          {/* Recusa (409) traz a frase do servidor, que diz POR QUE nada saiu;
              o genérico fica para o que não veio no envelope da casa. */}
          {disparar.error instanceof ApiError && disparar.error.status === 409 && !disparar.error.semEnvelope
            ? disparar.error.message
            : t("Não foi possível disparar. O aviso continua aberto se nada saiu; leia o motivo na atividade das automações.")}
        </p>
      ) : null}
      {/* O lote pode falhar depois de resolver PARTE dos avisos: a mensagem manda
          conferir a lista em vez de afirmar que nada mudou. Sem isto o clique em
          "Marcar todos resolvidos" não deixaria rastro nenhum quando errasse. */}
      {resolveAll.isError ? <p role="alert" className="text-sm text-destructive">{t("Não foi possível resolver todos os avisos. Confira a lista e tente novamente.")}</p> : null}

      {isLoading ? (
        <div className="space-y-2">
          <Skeleton className="h-16 w-full" />
          <Skeleton className="h-16 w-full" />
        </div>
      ) : isError && !data ? null : !data || data.items.length === 0 ? (
        <div className="flex flex-1 flex-col items-center justify-center gap-2 py-16 text-center">
          <Bell size={28} className="text-muted-foreground" aria-hidden />
          <p className="text-sm font-medium">
            {data?.mais_antigos
              ? t("Nenhum aviso para você entre os mais recentes")
              : tab === "open" ? t("Nenhum aviso em aberto") : t("Nenhum aviso resolvido")}
          </p>
          <p className="text-xs text-muted-foreground">
            {data?.mais_antigos
              ? t("Pode haver avisos mais antigos.")
              : tab === "open"
              ? t("Quando o assistente precisar de você, o aviso aparece aqui.")
              : t("Avisos que você marcar como resolvidos ficam aqui.")}
          </p>
        </div>
      ) : (
        <>
        {tab === "open" && filtro === "todas" ? (
          <p className="-mb-2 text-xs text-muted-foreground">
            {t("Os mais graves primeiro; entre iguais, os mais recentes.")}
          </p>
        ) : null}
        <ul className="divide-y divide-border rounded-lg border border-border">
          {itens.map((item) =>
            item.grupo ? (
              <InboxGrupo
                key={`grupo-${item.grupo.lead_id}`}
                item={item}
                grupo={item.grupo}
                canResolve={canResolve}
                pending={update.isPending}
                onToggle={(id, status) => update.mutate({ id, status })}
              />
            ) : (
              <InboxRow
                key={item.id}
                item={item}
                canResolve={canResolve}
                pending={update.isPending}
                onToggle={(status) => update.mutate({ id: item.id, status })}
                onDisparar={
                  podeDisparar && item.ref_kind === ("automation_rule_run" satisfies typeof REF_DO_AVISO_DE_PARADA) && item.ref_id && item.status !== "resolved"
                    ? () => disparar.mutate(item.ref_id!)
                    : undefined
                }
                disparando={disparar.isPending}
              />
            ),
          )}
        </ul>
        {temMais ? (
          <div className="flex justify-center pt-2">
            <Button
              variant="outline"
              size="sm"
              disabled={isFetching}
              onClick={() => setLimite((l) => l + PASSO_DO_CARREGAR_MAIS)}
            >
              {t("Carregar mais")}
            </Button>
          </div>
        ) : null}
        </>
      )}

      {data?.mais_antigos && alcance < ALCANCE_MAXIMO ? (
        <Button variant="outline" size="sm" className="self-center" disabled={isFetching} onClick={() => setAlcance(alcance * 2)}>
          {t("Buscar avisos mais antigos")}
        </Button>
      ) : null}
    </div>
  );
}

function InboxRow({
  item,
  canResolve,
  pending,
  onToggle,
  onDisparar,
  disparando = false,
}: {
  item: AgentInboxItem;
  canResolve: boolean;
  pending: boolean;
  onToggle: (status: "open" | "resolved") => void;
  onDisparar?: () => void;
  disparando?: boolean;
}) {
  const localeDaData = useLocaleDeData();
  const t = useT();
  const when = formatDistanceToNowStrict(new Date(item.created_at), {
    addSuffix: true,
    locale: localeDaData,
  });
  // Nome/número vêm PRONTOS do servidor, nunca por `t()`: são dados da pessoa.
  const nomeDoCard = item.contato?.nome?.trim() || null;
  const numeroDoCard = item.contato?.telefone?.trim() || null;
  const contatoDoCard =
    nomeDoCard && numeroDoCard && numeroDoCard !== nomeDoCard
      ? `${nomeDoCard} • ${phoneForDisplay(numeroDoCard)}`
      : (nomeDoCard ?? (numeroDoCard ? phoneForDisplay(numeroDoCard) : null));
  // Negócios citados são resolvidos sob RLS no servidor; nomes do jsonb não chegam à tela.
  const negociosCitados =
    item.destination.estado === "disponivel" ? item.destination.negocios ?? [] : [];
  return (
    <li className="flex flex-wrap items-start gap-3 px-4 py-3" data-testid="inbox-item">
      <Badge variant={SEVERITY_VARIANT[item.severity]} className="mt-0.5 shrink-0">
        {t(SEVERITY_LABEL[item.severity])}
      </Badge>
      <div className="min-w-0 flex-1 basis-48 break-words">
        {/* TÍTULO E CORPO SAEM COMO VIERAM — nunca por t().
            São LINHAS de `agent_inbox_items`, escritas pelo runtime no momento do
            evento e recheadas com dado de gente: nome do cliente, número, motivo do
            handoff, o que o operador cadastrou. É a mesma regra que já vale para nome
            de funil, rótulo de etapa e conteúdo de mensagem — e a mesma que o PR #600
            aplicou à Agenda. Passar isso pelo dicionário não traduz nada (a chave é a
            frase inteira, que nunca casa) e, quando casa, troca a palavra que a pessoa
            cadastrou por outra que ela não sabe procurar.
            O que continua traduzido é o que é NOSSO: severidade, rótulo do kind,
            orientação e rótulo do destino. */}
        <p className="text-sm font-medium">{item.title}</p>
        {contatoDoCard ? (
          <p className="text-xs font-medium" data-testid="inbox-contato">
            {contatoDoCard}
          </p>
        ) : null}
        <p className="text-xs text-muted-foreground">
          {kindLabel(item.kind, t)} · {when}
        </p>
        {item.body ? <p className="mt-1 text-xs text-muted-foreground">{item.body}</p> : null}
        {negociosCitados.length > 1 ? (
          <ul className="mt-2 space-y-0.5" data-testid="aviso-negocios">
            {negociosCitados.map((negocio) => (
              <li key={negocio.id} className="text-xs text-muted-foreground">
                {/* Nome e etapa são DADO (o que a empresa cadastrou), não texto
                    nosso: saem como vieram, nunca por t(). */}
                <Link
                  href={negocio.href}
                  className="font-medium text-foreground underline-offset-2 hover:underline"
                >
                  {negocio.nome}
                </Link>
                {negocio.etapa ? <span> · {negocio.etapa}</span> : null}
              </li>
            ))}
          </ul>
        ) : null}
        {item.destination.orientacao ? <p className="mt-2 text-xs text-muted-foreground">{t(item.destination.orientacao)}</p> : null}
        {item.destination.estado === "disponivel" ? (
          <Button asChild size="sm" variant="link" className="mt-1 h-auto whitespace-normal px-0 text-left max-md:min-h-11">
            <Link href={item.destination.href}>{t(item.destination.rotulo)}</Link>
          </Button>
        ) : null}
        {onDisparar ? (
          <Button size="sm" className="ml-3 mt-1" disabled={disparando} onClick={onDisparar}>
            {t("Disparar agora")}
          </Button>
        ) : null}
        {linkDePagamentoSeguro(item.link_de_pagamento) ? (
          <Button asChild size="sm" className="ml-3 mt-1">
            <a href={linkDePagamentoSeguro(item.link_de_pagamento) ?? undefined} target="_blank" rel="noopener noreferrer">
              {t("Pagar agora")}
            </a>
          </Button>
        ) : null}
      </div>
      {canResolve ? (
        item.status === "resolved" ? (
          <Button size="sm" variant="ghost" disabled={pending} onClick={() => onToggle("open")}>
            {t("Reabrir")}
          </Button>
        ) : (
          <Button size="sm" variant="outline" disabled={pending} onClick={() => onToggle("resolved")}>
            <Check size={14} aria-hidden />
            {t("Marcar resolvido")}
          </Button>
        )
      ) : null}
    </li>
  );
}

/**
 * Um NEGÓCIO com mais de um aviso aberto (issue #5351).
 *
 * A linha do grupo é a MAIS GRAVE das origens, e o detalhe de cada uma continua
 * a um clique: abrir o grupo devolve cada aviso inteiro, com o seu botão de
 * resolver. A tarefa do negócio entra no mesmo grupo (a rota resolve
 * `crm_tasks.lead_id` em `negocio_id`), por isso a contagem fala em ITENS e não
 * em avisos. Agrupar não é descartar — resolver uma origem não toca nas outras.
 */
function InboxGrupo({
  item,
  grupo,
  canResolve,
  pending,
  onToggle,
}: {
  item: AgentInboxItem;
  grupo: GrupoDeAvisos<AgentInboxItem>;
  canResolve: boolean;
  pending: boolean;
  onToggle: (id: string, status: "open" | "resolved") => void;
}) {
  const localeDaData = useLocaleDeData();
  const t = useT();
  const [aberto, setAberto] = useState(false);
  const when = formatDistanceToNowStrict(new Date(item.created_at), {
    addSuffix: true,
    locale: localeDaData,
  });
  return (
    <li className="px-4 py-3" data-testid="inbox-grupo">
      <div className="flex flex-wrap items-start gap-3">
        <Badge variant={SEVERITY_VARIANT[item.severity]} className="mt-0.5 shrink-0">
          {t(SEVERITY_LABEL[item.severity])}
        </Badge>
        <div className="min-w-0 flex-1 basis-48 break-words">
          <p className="text-sm font-medium">{item.title}</p>
          <p className="text-xs text-muted-foreground">
            {grupo.total} {t("itens deste negócio")} · {when}
          </p>
        </div>
        <Button size="sm" variant="outline" aria-expanded={aberto} onClick={() => setAberto((v) => !v)}>
          {aberto ? t("Ocultar os itens") : t("Ver os itens")}
        </Button>
      </div>
      {aberto ? (
        <ul className="mt-3 divide-y divide-border rounded-lg border border-border">
          {grupo.origens.map((origem) => (
            <InboxRow
              key={origem.id}
              item={origem}
              canResolve={canResolve}
              pending={pending}
              onToggle={(status) => onToggle(origem.id, status)}
            />
          ))}
        </ul>
      ) : null}
    </li>
  );
}
