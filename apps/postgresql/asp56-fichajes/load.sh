#!/bin/sh
# Fichajes de ejemplo (ASP-56), paso 3 con DRY_RUN=false: CARGAR. Contenedor
# principal del Job asp56-fichajes-carga; ver README.md, "Fichajes de ejemplo
# (ASP-56)".
#
# Repite los logs de read y plan, y después, como attendance_app (sin
# BYPASSRLS, sujeto al RLS) y con app.current_tenant puesto en la transacción,
# en UNA transacción sobre attendance_db:
#   1. si ya hay fichajes del empleado con la marca, no hace nada y sale con 0
#      (idempotente: el Job se relanza en cada sync de la app);
#   2. justo antes de insertar, vuelve a mirar los días del plan: si alguno
#      tiene ya fichajes o jornada (los que había los saltó plan.py; esto pilla
#      los que hayan aparecido después), para sin escribir;
#   3. inserta los fichajes y las jornadas del plan y comprueba los recuentos
#      antes del COMMIT. Si algo falla, ROLLBACK: o todo o nada.
# Los días que ya tenía el empleado no se tocan.
set -eu

: "${WORK:=/work}" "${CREDS_DIR:=/creds}" "${TENANT:?}" "${RANGE_FROM:?}" "${RANGE_TO:?}" "${MARKER:?}" "${DRY_RUN:?}"
export PGDATABASE=attendance_db

cat "$WORK/read.log" "$WORK/plan.log"
[ "$DRY_RUN" = false ] || { echo "ERROR: load.sh escribe y DRY_RUN=$DRY_RUN; para el dry-run está check.sh" >&2; exit 1; }
PGUSER=$(cat "$CREDS_DIR/username")
[ "$PGUSER" = attendance_app ] || { echo "ERROR: la carga va como attendance_app, no como '$PGUSER'" >&2; exit 1; }
PGPASSWORD=$(cat "$CREDS_DIR/password")
export PGUSER PGPASSWORD

emp=$(awk -F'\t' '$1 == "employee_id" {print $2}' "$WORK/context.tsv")
IFS="$(printf '\t')" read -r plan_entries plan_days < "$WORK/plan.counts"

if [ -f "$WORK/plan.skip" ]; then
  # plan.py vio fichajes con la marca y no planificó nada: se confirma en la base
  echo "== Ya cargado según plan.py; lo compruebo en attendance_db (como $PGUSER)"
  marked=$(psql -X -q -At -v ON_ERROR_STOP=1 -v t="$TENANT" -v emp="$emp" -v marker="$MARKER" <<'SQL'
BEGIN;
SELECT set_config('app.current_tenant', :'t', true) \g /dev/null
SELECT count(*) FROM time_entry WHERE tenant_id = :'t' AND employee_id = :'emp' AND note = :'marker';
COMMIT;
SQL
)
  [ "$marked" -gt 0 ] || { echo "ERROR: plan.py dijo ya cargado y no hay fichajes con la marca" >&2; exit 1; }
  echo "YA CARGADO: $marked fichajes con la marca. No hago nada."
  exit 0
fi

echo "== Carga en attendance_db (como $PGUSER, tenant $TENANT, employee_id $emp)"
{
  cat <<'SQL'
SET statement_timeout = '60s';
BEGIN;
SELECT set_config('app.current_tenant', :'t', true) \g /dev/null
SELECT pg_advisory_xact_lock(hashtext('asp56-fichajes')) \g /dev/null
SELECT count(*) AS marcados FROM time_entry
 WHERE tenant_id = :'t' AND employee_id = :'emp' AND note = :'marker' \gset
SELECT :marcados > 0 AS ya_cargado \gset
\if :ya_cargado
  \echo 'YA CARGADO:' :marcados 'fichajes con la marca. No hago nada.'
  ROLLBACK;
  \q
\endif
-- Lo que había fuera de los días del plan se respeta; se cuenta para comprobar
-- después que no ha cambiado
SELECT set_config('asp56.previos', (SELECT count(*) FROM time_entry
         WHERE tenant_id = :'t' AND employee_id = :'emp' AND work_date BETWEEN :'from' AND :'to')::text, true)
 \g /dev/null
-- Justo antes de insertar: ¿algún día del plan tiene ya fichajes o jornada?
SELECT set_config('asp56.choque_fichajes', (SELECT count(*) FROM time_entry
         WHERE tenant_id = :'t' AND employee_id = :'emp' AND work_date IN (SELECT d::date FROM (VALUES
SQL
  cut -d, -f1 "$WORK/workdays.values" | sed 's/^(\(.*\)$/(\1)/' | paste -sd, -
  cat <<'SQL'
       ) p(d)))::text, true) \g /dev/null
SELECT set_config('asp56.choque_jornadas', (SELECT count(*) FROM work_day
         WHERE tenant_id = :'t' AND employee_id = :'emp' AND work_date IN (SELECT d::date FROM (VALUES
SQL
  cut -d, -f1 "$WORK/workdays.values" | sed 's/^(\(.*\)$/(\1)/' | paste -sd, -
  cat <<'SQL'
       ) p(d)))::text, true) \g /dev/null
DO $$
BEGIN
  IF current_setting('asp56.choque_fichajes')::int > 0 OR current_setting('asp56.choque_jornadas')::int > 0 THEN
    RAISE EXCEPTION 'los días del plan ya tienen % fichajes y % jornadas (han aparecido tras la lectura): ROLLBACK, no cargo nada',
      current_setting('asp56.choque_fichajes'), current_setting('asp56.choque_jornadas');
  END IF;
END
$$;
INSERT INTO time_entry (tenant_id, employee_id, kind, occurred_at, work_date,
                        source, device_info, note, recorded_by, voided)
SELECT :'t', :'emp'::uuid, e.kind, e.occurred_at::timestamptz, e.work_date::date,
       'IMPORT', 'seed-asp56', :'marker', NULL, false
  FROM (VALUES
SQL
  cat "$WORK/entries.values"
  cat <<'SQL'
       ) e(kind, local_ts, occurred_at, work_date)
 ORDER BY e.occurred_at::timestamptz;
INSERT INTO work_day (tenant_id, employee_id, work_date, worked_minutes, break_minutes,
                      expected_minutes, balance_minutes, first_in, last_out, is_open,
                      has_anomaly, anomaly_note, computed_at)
SELECT :'t', :'emp'::uuid, w.work_date::date, w.worked, w.brk, w.expected, w.balance,
       w.first_in::timestamptz, w.last_out::timestamptz, w.is_open, w.has_anomaly, w.note, now()
  FROM (VALUES
SQL
  cat "$WORK/workdays.values"
  cat <<'SQL'
       ) w(work_date, worked, brk, expected, balance, first_in, last_out, is_open, has_anomaly, note)
 ORDER BY w.work_date::date;
SELECT set_config('asp56.fichajes', (SELECT count(*) FROM time_entry
         WHERE tenant_id = :'t' AND employee_id = :'emp' AND note = :'marker')::text, true),
       set_config('asp56.otros', (SELECT count(*) FROM time_entry
         WHERE tenant_id = :'t' AND employee_id = :'emp' AND work_date BETWEEN :'from' AND :'to'
           AND note IS DISTINCT FROM :'marker')::text, true),
       set_config('asp56.jornadas', (SELECT count(*) FROM work_day w
         WHERE w.tenant_id = :'t' AND w.employee_id = :'emp' AND w.work_date IN (
           SELECT work_date FROM time_entry
            WHERE tenant_id = :'t' AND employee_id = :'emp' AND note = :'marker'))::text, true),
       set_config('asp56.plan_fichajes', :'plan_entries', true),
       set_config('asp56.plan_jornadas', :'plan_days', true)
 \g /dev/null
DO $$
BEGIN
  IF current_setting('asp56.fichajes') <> current_setting('asp56.plan_fichajes')
     OR current_setting('asp56.jornadas') <> current_setting('asp56.plan_jornadas')
     OR current_setting('asp56.otros') <> current_setting('asp56.previos') THEN
    RAISE EXCEPTION 'tras insertar: % fichajes con la marca, % jornadas suyas y % fichajes de otro origen; esperaba %, % y %: ROLLBACK',
      current_setting('asp56.fichajes'), current_setting('asp56.jornadas'), current_setting('asp56.otros'),
      current_setting('asp56.plan_fichajes'), current_setting('asp56.plan_jornadas'), current_setting('asp56.previos');
  END IF;
END
$$;
\echo 'CARGADO:' :plan_entries 'fichajes y' :plan_days 'jornadas; COMMIT.'
COMMIT;
SQL
} | psql -X -q -v ON_ERROR_STOP=1 -v t="$TENANT" -v emp="$emp" -v from="$RANGE_FROM" -v to="$RANGE_TO" \
      -v marker="$MARKER" -v plan_entries="$plan_entries" -v plan_days="$plan_days"

echo "== Después (fuera de la transacción)"
psql -X -q -At -v ON_ERROR_STOP=1 -v t="$TENANT" -v emp="$emp" -v marker="$MARKER" <<'SQL' | sed 's/^/  /'
BEGIN;
SELECT set_config('app.current_tenant', :'t', true) \g /dev/null
SELECT 'fichajes con la marca: ' || count(*) || ' (' || min(work_date) || ' a ' || max(work_date) || ')'
  FROM time_entry WHERE tenant_id = :'t' AND employee_id = :'emp' AND note = :'marker';
SELECT 'jornadas: ' || count(*) || ', con anomalía: ' || count(*) FILTER (WHERE has_anomaly)
       || ', abiertas: ' || count(*) FILTER (WHERE is_open)
  FROM work_day WHERE tenant_id = :'t' AND employee_id = :'emp'
   AND work_date IN (SELECT work_date FROM time_entry
                      WHERE tenant_id = :'t' AND employee_id = :'emp' AND note = :'marker');
COMMIT;
SQL
