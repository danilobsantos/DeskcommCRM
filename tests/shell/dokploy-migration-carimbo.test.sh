#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

falhas=0
casos=0
check() {
  descricao="$1"
  shift
  casos=$((casos + 1))
  if "$@"; then
    printf '  ✓ %s\n' "$descricao"
  else
    printf '  ✗ %s\n' "$descricao"
    falhas=$((falhas + 1))
  fi
}
ausente_exato() { [ -f "$2" ] && ! grep -Fqx "$1" "$2"; }
ausente_prefixo() { [ ! -f "$2" ] || ! grep -q "^$1" "$2"; }

mkdir -p "$TMP/bin" "$TMP/migrations"
cat > "$TMP/bin/psql" <<'PSQL'
#!/usr/bin/env bash
set -u
sql=""
arquivo=""
anterior=""
transacao=""
for arg in "$@"; do
  if [ "$anterior" = "-c" ]; then sql="$arg"; fi
  if [ "$anterior" = "-f" ]; then arquivo="$arg"; fi
  if [ "$arg" = "--single-transaction" ]; then transacao=":transacao"; fi
  anterior="$arg"
done

if [ -n "$arquivo" ]; then
  printf 'apply:%s%s\n' "${arquivo##*/}" "$transacao" >> "$FAKE_PSQL_LOG"
  [ "${arquivo##*/}" != "${FAKE_FAIL_FILE:-}" ] || exit 1
  exit 0
fi

case "$sql" in
  *"SELECT to_regclass('public.organizations') IS NOT NULL;"*)
    printf '%s\n' "${FAKE_HAS_ORG:-f}" ;;
  *"SELECT count(*) FROM supabase_migrations.schema_migrations;"*)
    printf '%s\n' "${FAKE_COUNT_APPLIED:-0}" ;;
  *"SELECT name FROM supabase_migrations.schema_migrations WHERE version = '20261021000000';"*)
    [ -n "${FAKE_STALE_NAME:-}" ] && printf '%s\n' "$FAKE_STALE_NAME" ;;
  *"SELECT version FROM supabase_migrations.schema_migrations;"*)
    for versao in ${FAKE_APPLIED:-}; do
      if [ "$versao" = 20261021000000 ] && grep -q '^libera:' "$FAKE_PSQL_LOG" 2>/dev/null; then
        continue
      fi
      printf '%s\n' "$versao"
    done ;;
  *"DELETE FROM supabase_migrations.schema_migrations WHERE version = '20261021000000' AND name = '9021_rls_set_based_inbox';"*)
    printf 'libera:%s\n' "$sql" >> "$FAKE_PSQL_LOG" ;;
  *"INSERT INTO supabase_migrations.schema_migrations (version, name) VALUES ('20261230054214', '9850_rls_set_based_inbox')"*)
    printf 'carimba:9850\n' >> "$FAKE_PSQL_LOG" ;;
esac

if [ -z "$sql" ]; then cat >/dev/null; fi
PSQL
chmod +x "$TMP/bin/psql"

M9016="20261230054210_9846_indice_parcial_fila.sql"
M9017="20261230054211_9847_playbook_agenda_roteia_profissional.sql"
M9018="20261230054212_9848_edicao_troca_profissional.sql"
M9020="20261230054213_9849_recusa_da_agenda_e_do_google_sobre_a_troca_de_profissional.sql"
LEGACY="20261021000000_0693_motivo_verificacao_manual.sql"
RENAMED="20261230054214_9850_rls_set_based_inbox.sql"
printf 'select 0;\n' > "$TMP/migrations/$M9016"
printf 'select 0;\n' > "$TMP/migrations/$M9017"
printf 'select 0;\n' > "$TMP/migrations/$M9018"
printf 'select 0;\n' > "$TMP/migrations/$M9020"
printf 'select 1;\n' > "$TMP/migrations/$LEGACY"
printf 'select 2;\n' > "$TMP/migrations/$RENAMED"

rodar() {
  log="$1"; output="$2"; shift 2
  if env PATH="$TMP/bin:$PATH" \
    SUPABASE_DB_URL="postgresql://teste.invalid/db" \
    MIGRATIONS_DIR="$TMP/migrations" \
    FAKE_PSQL_LOG="$log" \
    "$@" sh "$ROOT/scripts/dokploy-migrate.sh" >"$output" 2>&1; then
    return 0
  else
    return $?
  fi
}

echo "1. a 9021 libera o timestamp original; a 9850 roda antes de ser carimbada"
log="$TMP/producao.log"
if rodar "$log" "$TMP/producao.out" \
  FAKE_HAS_ORG=t FAKE_COUNT_APPLIED=100 \
  FAKE_STALE_NAME=9021_rls_set_based_inbox \
  FAKE_APPLIED="20261021000000 20261230054210 20261230054211 20261230054212 20261230054213"; then rc=0; else rc=$?; fi
check "produção conclui" test "$rc" -eq 0
check "só o carimbo legado específico é removido" grep -q "^libera:.*20261021000000.*9021_rls_set_based_inbox" "$log"
check "0693 e 9850 rodam em ordem e o carimbo da 9850 vem depois do SQL" \
  test "$(grep -E '^(apply|carimba):' "$log" || true)" = "$(printf 'apply:%s\napply:%s\ncarimba:9850' "$LEGACY" "$RENAMED")"

echo "2. se 0693 já está carimbada, o runner executa a RLS renumerada"
log="$TMP/upstream.log"
if rodar "$log" "$TMP/upstream.out" \
  FAKE_HAS_ORG=t FAKE_COUNT_APPLIED=100 \
  FAKE_STALE_NAME=0693_motivo_verificacao_manual \
  FAKE_APPLIED="20261021000000 20261230054210 20261230054211 20261230054212 20261230054213"; then rc=0; else rc=$?; fi
check "deploy conclui" test "$rc" -eq 0
check "não remove o carimbo upstream" ausente_prefixo "libera:" "$log"
check "a RLS 9850 pendente roda" grep -qx "apply:$RENAMED" "$log"
check "a 0693 já aplicada não roda de novo" ausente_exato "apply:$LEGACY" "$log"

echo "3. banco novo aplica a cadeia em ordem e nome inesperado falha fechado"
log="$TMP/novo.log"
if rodar "$log" "$TMP/novo.out" FAKE_HAS_ORG=f FAKE_COUNT_APPLIED=0; then rc=0; else rc=$?; fi
check "banco novo conclui" test "$rc" -eq 0
ordem="$(grep '^apply:' "$log")"
check "a migration 0693 precede a cadeia renumerada" test "$ordem" = "$(printf 'apply:%s\napply:%s\napply:%s\napply:%s\napply:%s\napply:%s' "$LEGACY" "$M9016" "$M9017" "$M9018" "$M9020" "$RENAMED")"

log="$TMP/desconhecido.log"
if rodar "$log" "$TMP/desconhecido.out" \
  FAKE_HAS_ORG=t FAKE_COUNT_APPLIED=100 \
  FAKE_STALE_NAME=migration_inesperada FAKE_APPLIED=; then rc=0; else rc=$?; fi
check "carimbo desconhecido falha fechado" test "$rc" -ne 0
check "carimbo desconhecido não aplica migration" ausente_prefixo "apply:" "$log"

echo "4. falha da 9850 não grava o carimbo e o deploy pode tentar de novo"
log="$TMP/falha-9850.log"
if rodar "$log" "$TMP/falha-9850.out" \
  FAKE_HAS_ORG=t FAKE_COUNT_APPLIED=100 FAKE_STALE_NAME=0693_motivo_verificacao_manual \
  FAKE_APPLIED="20261021000000 20261230054210 20261230054211 20261230054212 20261230054213" \
  FAKE_FAIL_FILE="$RENAMED"; then rc=0; else rc=$?; fi
check "falha interrompe o deploy" test "$rc" -ne 0
check "a tentativa executou o arquivo efetivo" grep -qx "apply:$RENAMED" "$log"
check "nenhum recibo foi gravado" ausente_prefixo "carimba:" "$log"

echo "5. só a troca de índice da agenda ganha transação externa"
INDICE="20261020230856_0716_agendas_de_servicos.sql"
printf 'select 716;\n' > "$TMP/migrations/$INDICE"
log="$TMP/indice.log"
if rodar "$log" "$TMP/indice.out"; then rc=0; else rc=$?; fi
check "a cadeia conclui" test "$rc" -eq 0
check "a 0716 roda em uma transação; as demais continuam no modo anterior" \
  test "$(grep ':transacao$' "$log" || true)" = "apply:$INDICE:transacao"

if [ "$falhas" -eq 0 ]; then
  echo "dokploy-migration-carimbo: $casos casos, todos verdes"
else
  echo "dokploy-migration-carimbo: $falhas de $casos casos vermelhos"
  exit 1
fi
