#!/bin/sh
# Fichajes de ejemplo (ASP-56), paso 3 en modo DRY_RUN: COMPROBAR, sin escribir.
# Contenedor principal del Job asp56-fichajes-dry-run; ver README.md,
# "Fichajes de ejemplo (ASP-56)".
#
# Primero repite los logs de read y plan (así `kubectl logs job/<nombre>` lo
# enseña todo). Después, como backup_reader y en una transacción READ ONLY
# sobre attendance_db:
#   - pasa las filas planificadas por el tzdb de Postgres: la hora local de
#     Europe/Madrid de cada occurred_at tiene que ser la que calculó plan.py, y
#     su fecha, el work_date;
#   - comprueba lo que exigen las restricciones de time_entry y work_day
#     (tipos, minutos >= 0, una jornada por día);
#   - vuelve a contar los fichajes que ya tiene en el rango (se respetan) y
#     comprueba que ninguno cae en un día del plan.
# Sale con 0 solo si todo cuadra y el plan no pisa ningún día que ya exista.
# No escribe nada: no hay ni un INSERT en este script.
set -eu

: "${WORK:=/work}" "${TENANT:?}" "${RANGE_FROM:?}" "${RANGE_TO:?}" "${MARKER:?}" "${DRY_RUN:?}"
export PGOPTIONS="-c default_transaction_read_only=on"
export PGDATABASE=attendance_db

cat "$WORK/read.log" "$WORK/plan.log"
[ "$DRY_RUN" = true ] || { echo "ERROR: check.sh es el paso del dry-run y DRY_RUN=$DRY_RUN" >&2; exit 1; }

emp=$(awk -F'\t' '$1 == "employee_id" {print $2}' "$WORK/context.tsv")
IFS="$(printf '\t')" read -r plan_entries plan_days < "$WORK/plan.counts"
if [ -f "$WORK/plan.skip" ]; then
  echo "== Resultado (DRY_RUN=true: no se ha escrito nada)"
  echo "YA CARGADO: hay fichajes con la marca; la carga no haría nada."
  exit 0
fi

echo "== Comprobación en attendance_db (solo lectura, como $(psql -X -At -c 'SELECT current_user'))"
res=$({
  cat <<'SQL'
BEGIN TRANSACTION READ ONLY;
WITH e(kind, local_ts, occurred_at, work_date) AS (VALUES
SQL
  cat "$WORK/entries.values"
  cat <<'SQL'
), w(work_date, worked, brk, expected, balance, first_in, last_out, is_open, has_anomaly, note) AS (VALUES
SQL
  cat "$WORK/workdays.values"
  cat <<'SQL'
)
SELECT (SELECT count(*) FROM e),
       (SELECT count(*) FROM e WHERE (occurred_at::timestamptz AT TIME ZONE 'Europe/Madrid') <> local_ts::timestamp),
       (SELECT count(*) FROM e WHERE (occurred_at::timestamptz AT TIME ZONE 'Europe/Madrid')::date <> work_date::date),
       (SELECT count(*) FROM e WHERE kind NOT IN ('IN', 'OUT', 'BREAK_START', 'BREAK_END')),
       (SELECT count(*) FROM e WHERE extract(isodow FROM work_date::date) > 5),
       (SELECT count(*) FROM w),
       (SELECT count(*) - count(DISTINCT work_date) FROM w),
       (SELECT count(*) FROM w WHERE worked < 0 OR brk < 0 OR balance <> worked - expected),
       (SELECT count(*) FROM e WHERE work_date::date NOT IN (SELECT work_date::date FROM w)),
       (SELECT count(*) FROM w WHERE is_open),
       (SELECT count(*) FROM w WHERE has_anomaly),
       (SELECT count(*) FROM time_entry WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND work_date BETWEEN :'from' AND :'to'),
       (SELECT count(*) FROM work_day WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND work_date BETWEEN :'from' AND :'to'),
       (SELECT count(*) FROM time_entry WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND note = :'marker'),
       (SELECT count(*) FROM time_entry WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND work_date IN (SELECT work_date::date FROM w)),
       (SELECT count(*) FROM work_day WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND work_date IN (SELECT work_date::date FROM w));
COMMIT;
SQL
} | psql -X -q -At -F '|' -v ON_ERROR_STOP=1 \
      -v t="$TENANT" -v emp="$emp" -v from="$RANGE_FROM" -v to="$RANGE_TO" -v marker="$MARKER")
IFS='|' read -r n_e bad_local bad_date bad_kind weekend n_w dup_days bad_min orphan open anom \
  ex_entries ex_days ex_marker clash_e clash_d <<EOF
$res
EOF
echo "  fichajes planificados: $n_e (plan.py: $plan_entries); jornadas: $n_w (plan.py: $plan_days)"
echo "  hora local distinta según el tzdb de Postgres (Europe/Madrid): $bad_local"
echo "  fecha local distinta del work_date: $bad_date"
echo "  tipos no válidos: $bad_kind; en fin de semana: $weekend"
echo "  jornadas repetidas: $dup_days; minutos negativos o saldo mal calculado: $bad_min"
echo "  fichajes sin su jornada: $orphan; jornadas abiertas: $open; con anomalía: $anom"
echo "  ya en attendance_db: $ex_entries fichajes y $ex_days jornadas en el rango;" \
  "$ex_marker fichajes con la marca"
echo "  en los días del plan: $clash_e fichajes y $clash_d jornadas (tienen que ser 0)"

echo "== Resultado (DRY_RUN=true: no se ha escrito nada)"
rc=0
fail() { echo "ABORTARÍA: $*"; rc=1; }
[ "$n_e" = "$plan_entries" ] && [ "$n_w" = "$plan_days" ] || fail "los recuentos no cuadran con plan.py"
[ "$bad_local" = 0 ] && [ "$bad_date" = 0 ] || fail "plan.py y el tzdb de Postgres no coinciden en la hora de Madrid"
[ "$bad_kind" = 0 ] && [ "$weekend" = 0 ] && [ "$dup_days" = 0 ] && [ "$bad_min" = 0 ] && [ "$orphan" = 0 ] ||
  fail "las filas planificadas no cumplen lo que piden las tablas"
[ "$open" = 0 ] || fail "hay jornadas abiertas en el plan"
[ "$ex_marker" = 0 ] || echo "AVISO: ya hay $ex_marker fichajes con la marca: la carga no haría nada (es idempotente)"
[ "$clash_e" = 0 ] && [ "$clash_d" = 0 ] || fail "el plan pisa días que ya tienen fichajes o jornada"
if [ "$rc" = 0 ]; then
  echo "OK: la carga insertaría $n_e fichajes y $n_w jornadas para el employee_id $emp en '$TENANT'," \
    "en una transacción; respeta los $ex_entries fichajes y $ex_days jornadas que ya tiene en el rango."
fi
exit $rc
