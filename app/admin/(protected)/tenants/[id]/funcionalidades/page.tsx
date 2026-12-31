import { createAdminClient } from "@/lib/supabase/admin";
import { requirePlatformAdmin } from "@/lib/auth/requirePlatformAdmin";
import { settingsDeAgendamento } from "@/lib/agenda/providers";
import { FuncionalidadesClient } from "./_client";

interface FuncionalidadesPageProps {
  params: Promise<{ id: string }>;
}

export default async function FuncionalidadesPage({ params }: FuncionalidadesPageProps) {
  const { id } = await params;
  await requirePlatformAdmin();

  const admin = createAdminClient();
  const { data: org } = await admin
    .from("organizations")
    .select("settings")
    .eq("id", id)
    .maybeSingle();

  const settings = settingsDeAgendamento(org?.settings);

  return (
    <FuncionalidadesClient
      organizationId={id}
      providersEnabled={settings.providers_enabled}
      providersGoogleEnabled={settings.providers_google_enabled}
    />
  );
}
