import { randomUUID } from "node:crypto";
import { createClient } from "@supabase/supabase-js";

import { credenciaisSupabaseDeTeste } from "../../scripts/lib/env-de-teste";
import { esperarARevelacaoNasCargas, expect, test, type Page } from "./helpers/test";

const creds = credenciaisSupabaseDeTeste();
const db = createClient(creds.url, creds.serviceRole, { auth: { persistSession: false } });
const senha = `Local-${randomUUID()}!`;
const emailAdmin = `plataforma-${randomUUID()}@example.test`;
const emailTenant = `agenda-${randomUUID()}@example.test`;
const usuarios: string[] = [];
const orgs: string[] = [];
let alvo: string;
let vizinho: string;
let profissional: string;
let tipo: string;

async function entrar(page: Page, email: string) {
  await page.goto("/login");
  await page.getByLabel(/e-?mail/i).fill(email);
  await page.getByLabel(/senha/i).fill(senha);
  await page.getByRole("button", { name: "Entrar", exact: true }).click();
  await page.waitForURL(/\/(?:app|admin)(?:\/|$)/, { timeout: 60_000 });
}

async function config(id: string) {
  const { data, error } = await db.from("organizations").select("settings").eq("id", id).single();
  if (error) throw error;
  return data.settings as { scheduling: { providers_enabled: boolean; providers_google_enabled: boolean } };
}

test.beforeAll(async () => {
  for (const email of [emailAdmin, emailTenant]) {
    const { data, error } = await db.auth.admin.createUser({ email, password: senha, email_confirm: true });
    if (error || !data.user) throw error ?? new Error("Usuário de teste não criado.");
    usuarios.push(data.user.id);
  }
  for (const nome of ["Alvo", "Vizinho"]) {
    const { data, error } = await db.from("organizations").insert({
      slug: `externos-${randomUUID()}`, display_name: nome, legal_name: nome,
      onboarded_at: new Date().toISOString(),
      settings: { scheduling: { providers_enabled: false, providers_google_enabled: false } },
    }).select("id").single();
    if (error) throw error;
    orgs.push(data.id);
  }
  [alvo, vizinho] = orgs as [string, string];
  const membership = await db.from("user_organizations").insert(usuarios.map((user_id) => ({
    user_id, organization_id: alvo, role: "admin", accepted_at: new Date().toISOString(),
  })));
  if (membership.error) throw membership.error;
  const plataforma = await db.from("platform_admins").insert({
    user_id: usuarios[0], granted_by: usuarios[0], scope: "full", mfa_required: false,
    reason: "Prova local de ativação de profissionais",
  });
  if (plataforma.error) throw plataforma.error;
  const prov = await db.from("providers").insert({
    organization_id: alvo, name: "Profissional da prova", active: true,
    schedule: { timezone: "America/Sao_Paulo", windows: [0, 1, 2, 3, 4, 5, 6].map((dow) => ({ dow, start: "08:00", end: "18:00" })) },
  }).select("id").single();
  if (prov.error) throw prov.error;
  profissional = prov.data.id;
  const evento = await db.from("calendar_event_types").insert({
    organization_id: alvo, name: "Consulta da prova", slug: `prova-${randomUUID()}`,
    is_active: true, duration_minutes: 30,
  }).select("id").single();
  if (evento.error) throw evento.error;
  tipo = evento.data.id;
});

test.afterAll(async () => {
  if (orgs.length) await db.from("organizations").delete().in("id", orgs);
  if (usuarios.length) await db.from("platform_admins").delete().in("user_id", usuarios);
  for (const usuario of usuarios) await db.auth.admin.deleteUser(usuario);
});

test("a plataforma decide por tenant e preserva a escolha do Google", async ({ page, browser }, info) => {
  await entrar(page, emailAdmin);
  await page.goto(`/admin/tenants/${alvo}`);
  await page.getByRole("link", { name: "Funcionalidades", exact: true }).click();
  await expect(page.getByRole("heading", { name: "Profissionais externos (dentistas sem login)", exact: true })).toBeVisible();
  const principal = page.getByRole("switch").nth(0);
  const google = page.getByRole("switch").nth(1);
  await expect(principal).toHaveAttribute("aria-checked", "false");
  await expect(google).toBeDisabled();
  const contexto = await browser.newContext({ baseURL: new URL(page.url()).origin, locale: "pt-BR" });
  contexto.on("page", esperarARevelacaoNasCargas);
  try {
    const tenant = await contexto.newPage();
    await entrar(tenant, emailTenant);
    await tenant.goto("/app/agenda/profissionais");
    await expect(tenant).toHaveURL(/\/app\/agenda\/?$/);

    await principal.click();
    await expect(principal).toHaveAttribute("aria-checked", "true");
    expect((await config(vizinho)).scheduling.providers_enabled).toBe(false);
    await tenant.goto("/app/agenda/profissionais");
    await expect(tenant.getByTestId(`profissional-${profissional}`)).toBeVisible();
    await tenant.screenshot({ path: info.outputPath("profissionais-ativados.png") });

    await google.click();
    await expect(google).toHaveAttribute("aria-checked", "true");
    await principal.click();
    await expect(principal).toHaveAttribute("aria-checked", "false");
    await tenant.goto("/app/agenda/profissionais");
    await expect(tenant).toHaveURL(/\/app\/agenda\/?$/);
    const dia = new Date(Date.now() + 3 * 86_400_000).toISOString();
    const ate = new Date(Date.now() + 4 * 86_400_000).toISOString();
    const query = new URLSearchParams({ event_type_id: tipo, provider_id: profissional, de: dia, ate });
    const horarios = await tenant.request.get(`/api/v1/agenda/horarios-livres?${query}`);
    expect(horarios.status()).toBe(422);
    const marcacao = await tenant.request.post("/api/v1/agenda/agendamentos", {
      data: { event_type_id: tipo, provider_id: profissional, starts_at: dia },
    });
    expect(marcacao.status()).toBe(422);
    expect((await marcacao.json()).error.code).toBe("agenda_profissionais_desativados");

    await page.reload();
    await expect(google).toBeDisabled();
    await expect(google).toHaveAttribute("aria-checked", "true");
    await principal.click();
    await expect(google).toBeEnabled();
    await expect(google).toHaveAttribute("aria-checked", "true");
    expect((await config(alvo)).scheduling).toMatchObject({ providers_enabled: true, providers_google_enabled: true });
    expect((await config(vizinho)).scheduling.providers_enabled).toBe(false);
  } finally {
    await contexto.close();
  }
});
