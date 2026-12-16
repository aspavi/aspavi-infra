#!/bin/sh
# Comprobación previa de ASP-55, SOLO LECTURA. La ejecuta
# asp55-employee-email-precheck-job.yaml; ver README.md, "Comprobación previa
# de V21 de employee (ASP-55)".
#
# V21 de employee-service (aspavi-employee-service, V21__access_email_source.sql)
# para con RAISE EXCEPTION si, dentro de un tenant, hay emails corporativos que
# solo se diferencian en mayúsculas o espacios: tendrían el mismo email de
# acceso y el índice único nuevo los rechazaría. Aquí se lanza esa misma
# consulta antes de desplegar.
#
# - Entra como el superusuario (PGHOST/PGUSER/PGPASSWORD): salta el RLS y el
#   FORCE de employees, así que ve las filas de todos los tenants.
# - Transacción READ ONLY, y la sesión con default_transaction_read_only=on:
#   una escritura o un DDL daría error.
# - El log solo lleva tenant_id y recuentos; ni emails ni ids de empleado.
#
# Sale con 0 si V21 no parará (0 grupos y la última migración es la 20).
# Sale con 1 si hay grupos, si la última migración no es la 20 o si alguna
# consulta falla (la app `postgresql` sale Degraded; el log dice por qué).
set -eu

export PGOPTIONS="-c default_transaction_read_only=on"
export PGDATABASE=employee_db

# q <sql>: una consulta en una transacción READ ONLY, salida sin adornos.
q() {
  printf 'BEGIN TRANSACTION READ ONLY;\n%s\nCOMMIT;\n' "$1" |
    psql -X -q -At -F'|' -v ON_ERROR_STOP=1
}

echo "Servidor $(psql -X -Atc 'SHOW server_version'), como $(psql -X -Atc 'SELECT current_user')," \
  "base $(psql -X -Atc 'SELECT current_database()')," \
  "default_transaction_read_only=$(psql -X -Atc 'SHOW default_transaction_read_only')"

echo "== 1. Grupos de emails corporativos iguales salvo mayúsculas/espacios, por tenant"
echo "   (los que harían parar V21)"
groups_by_tenant=$(q "
SELECT tenant_id, count(*) AS grupos, sum(n) AS filas
  FROM (SELECT tenant_id, count(*) AS n
          FROM employees
         WHERE NULLIF(lower(btrim(email)), '') IS NOT NULL
         GROUP BY tenant_id, lower(btrim(email))
        HAVING count(*) > 1) dup
 GROUP BY tenant_id ORDER BY tenant_id;")
groups=0
if [ -z "$groups_by_tenant" ]; then
  echo "  ninguno"
else
  printf '  %-36s %8s %8s\n' tenant_id grupos filas
  printf '%s\n' "$groups_by_tenant" | while IFS='|' read -r t g n; do
    printf '  %-36s %8s %8s\n' "$t" "$g" "$n"
  done
  groups=$(printf '%s\n' "$groups_by_tenant" | awk -F'|' '{s += $2} END {print s + 0}')
fi

echo "== 2. Filas con el email corporativo con mayúsculas o espacios, por tenant"
echo "   (informativo: V21 no para por esto; access_email ya sale normalizado)"
mixed_by_tenant=$(q "
SELECT tenant_id, count(*) AS filas
  FROM employees
 WHERE email <> lower(btrim(email))
 GROUP BY tenant_id ORDER BY tenant_id;")
if [ -z "$mixed_by_tenant" ]; then
  echo "  ninguna"
else
  printf '  %-36s %8s\n' tenant_id filas
  printf '%s\n' "$mixed_by_tenant" | while IFS='|' read -r t n; do
    printf '  %-36s %8s\n' "$t" "$n"
  done
fi

echo "== 3. flyway_schema_history"
last_ok=$(q "SELECT coalesce(max(version::int)::text, '-') FROM flyway_schema_history WHERE success AND version IS NOT NULL;")
echo "  última migración aplicada con éxito: V$last_ok (tiene que ser V20)"
echo "  últimas 3 filas (installed_rank|version|success):"
q "SELECT installed_rank, version, success FROM flyway_schema_history ORDER BY installed_rank DESC LIMIT 3;" |
  sed 's/^/    /'

echo "== Resumen"
rc=0
if [ "$groups" -eq 0 ]; then
  echo "OK: V21 no parará (0 grupos de emails corporativos que choquen)."
else
  echo "PARARÍA: $groups grupos de emails corporativos que solo se diferencian en mayúsculas o espacios."
  rc=1
fi
if [ "$last_ok" != "20" ]; then
  echo "AVISO: la última migración es V$last_ok, no V20; esta comprobación está escrita para el esquema de V20."
  rc=1
fi
exit $rc
