#!/bin/sh
set -e

# Resolve a URL de conexão (prioriza admin com permissão de DDL)
DB_URL="${SUPABASE_DB_ADMIN_URL:-$SUPABASE_DB_URL}"

if [ -z "$DB_URL" ]; then
  echo "❌ [db-migrate] Nenhuma URL de banco configurada em SUPABASE_DB_ADMIN_URL ou SUPABASE_DB_URL."
  exit 1
fi

MIGRATIONS_DIR="${MIGRATIONS_DIR:-/migrations}"
if [ ! -d "$MIGRATIONS_DIR" ]; then
  # Fallback se executado fora do container Docker
  MIGRATIONS_DIR="./supabase/migrations"
fi

echo "🚀 [db-migrate] Conectando ao banco de dados..."

# 1. Garante schema e tabela de rastreamento de migrations
psql "$DB_URL" -v ON_ERROR_STOP=1 << 'EOSQL'
CREATE SCHEMA IF NOT EXISTS supabase_migrations;
CREATE TABLE IF NOT EXISTS supabase_migrations.schema_migrations (
    version text PRIMARY KEY,
    name text
);
ALTER TABLE supabase_migrations.schema_migrations ADD COLUMN IF NOT EXISTS applied_at timestamptz DEFAULT now();

-- Tenta unificar o owner das tabelas públicas para o usuário da conexão atual caso tenha privilégio
DO $$
DECLARE
  r RECORD;
BEGIN
  FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' AND tableowner <> current_user LOOP
    BEGIN
      EXECUTE format('ALTER TABLE public.%I OWNER TO %I', r.tablename, current_user);
    EXCEPTION WHEN OTHERS THEN
      NULL;
    END;
  END LOOP;
END $$;
EOSQL

# 2. Se o banco já possui tabelas (ex: public.organizations existe), mas a tabela de migrations
# tem poucas migrations registradas (< 50), significa que foi criado via baseline.sql/dump.
# Registramos as migrations do snapshot inicial (< 20260906020000 / migration 0222) como aplicadas
# para não tentar reexecutar DDLs de 2024 que já estão no schema inicial.
HAS_ORG=$(psql "$DB_URL" -t -A -c "SELECT to_regclass('public.organizations') IS NOT NULL;")
COUNT_APPLIED=$(psql "$DB_URL" -t -A -c "SELECT count(*) FROM supabase_migrations.schema_migrations;")

if [ "$HAS_ORG" = "t" ] && [ "$COUNT_APPLIED" -lt 50 ]; then
  echo "📦 [db-migrate] Banco existente detectado. Carimbando migrations do baseline inicial (< 0222)..."
  (
    echo "INSERT INTO supabase_migrations.schema_migrations (version, name) VALUES "
    FIRST=1
    for f in "$MIGRATIONS_DIR"/*.sql; do
      fname=$(basename "$f")
      ver=$(echo "$fname" | cut -d'_' -f1)
      if [ "$ver" \< "20260906020000" ]; then
        name=$(echo "$fname" | sed "s/^${ver}_//" | sed 's/\.sql$//')
        if [ "$FIRST" -eq 1 ]; then
          FIRST=0
        else
          echo ","
        fi
        printf "('%s', '%s')" "$ver" "$name"
      fi
    done
    echo " ON CONFLICT (version) DO NOTHING;"
  ) | psql "$DB_URL" >/dev/null
fi

# 2b. Remediação do merge main→dev de 2026-09-11 (colisão de timestamp):
# a 9003 da dev nasceu com o mesmo timestamp da 0233 do upstream
# (20260907120000) e o carimbo é por timestamp — instalações que já aplicaram
# a 9003 têm essa versão registrada e PULARIAM a 0233 (schema da voz ausente).
# A 9003 foi renumerada para 20260911130000; apaga-se o carimbo obsoleto para
# as duas reaplicarem (ambas idempotentes: if-not-exists / drop-if-exists).
STALE_9003=$(psql "$DB_URL" -t -A -c "SELECT name FROM supabase_migrations.schema_migrations WHERE version = '20260907120000';")
if [ "$STALE_9003" = "9003_agenda_profissionais_externos" ]; then
  echo "🔧 [db-migrate] Carimbo obsoleto da 9003 detectado — liberando 0233 + 9003 renumerada..."
  psql "$DB_URL" -c "DELETE FROM supabase_migrations.schema_migrations WHERE version = '20260907120000';" >/dev/null
fi

# 2c. A 9021 antiga dividia o carimbo 20261021000000 com a 0693 upstream.
# Libera a 0693 sem carimbar a 9850: o SQL renumerado mudou as policies
# depois da 9021. A 9850 só recebe carimbo após executar o próprio arquivo.
STAMP_9021=$(psql "$DB_URL" -t -A -c "SELECT name FROM supabase_migrations.schema_migrations WHERE version = '20261021000000';")
case "$STAMP_9021" in
  9021_rls_set_based_inbox)
    echo "🔧 [db-migrate] Carimbo legado da 9021 detectado — liberando 0693 e 9850..."
    psql "$DB_URL" -v ON_ERROR_STOP=1 -c "DELETE FROM supabase_migrations.schema_migrations WHERE version = '20261021000000' AND name = '9021_rls_set_based_inbox';" >/dev/null
    ;;
  0693_motivo_verificacao_manual|"")
    ;;
  *)
    echo "❌ [db-migrate] Carimbo inesperado em 20261021000000: '$STAMP_9021'. Não vou escolher qual migration já rodou."
    exit 1
    ;;
esac

# 3. Busca lista de versões já aplicadas no banco
APPLIED=$(psql "$DB_URL" -t -A -c "SELECT version FROM supabase_migrations.schema_migrations;")

echo "🔎 [db-migrate] Verificando migrations pendentes..."

PENDING=0
for f in $(ls -1 "$MIGRATIONS_DIR"/*.sql 2>/dev/null | sort); do
  fname=$(basename "$f")
  ver=$(echo "$fname" | cut -d'_' -f1)

  # Pula se já estiver registrada no banco
  if echo "$APPLIED" | grep -qx "$ver"; then
    continue
  fi

  name=$(echo "$fname" | sed "s/^${ver}_//" | sed 's/\.sql$//')
  echo "⏳ [db-migrate] Aplicando migration pendente: $fname"

  # Na 0716, uma falha na recriação do índice deve desfazer o DROP.
  set -- -v ON_ERROR_STOP=1 -f "$f"
  if [ "$fname" = "20261020230856_0716_agendas_de_servicos.sql" ]; then
    set -- --single-transaction "$@"
  fi
  if psql "$DB_URL" "$@"; then
    psql "$DB_URL" -c "INSERT INTO supabase_migrations.schema_migrations (version, name) VALUES ('$ver', '$name') ON CONFLICT (version) DO NOTHING;" >/dev/null
    echo "✅ [db-migrate] Migration $fname aplicada com sucesso."
    PENDING=$((PENDING + 1))
  else
    echo "❌ [db-migrate] Falha ao aplicar migration $fname. Interrompendo deploy."
    exit 1
  fi
done

if [ "$PENDING" -eq 0 ]; then
  echo "✨ [db-migrate] Todas as migrations já estão aplicadas! Nenhuma ação necessária."
else
  echo "🎉 [db-migrate] Concluído: $PENDING migration(s) pendente(s) aplicada(s) com sucesso!"
fi
