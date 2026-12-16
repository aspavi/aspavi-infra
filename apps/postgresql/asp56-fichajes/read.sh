#!/bin/sh
# Fichajes de ejemplo (ASP-56), paso 1: LEER. initContainer `read` del Job
# asp56-fichajes-*; ver README.md, "Fichajes de ejemplo (ASP-56)".
#
# Entra como backup_reader: BYPASSRLS (también salta el FORCE de employees),
# solo SELECT (pg_read_all_data) y default_transaction_read_only=on. Además,
# cada consulta va en una transacción READ ONLY. Lee:
#   employee_db              el empleado (nombre normalizado, sin tildes ni
#                            mayúsculas), su alta/baja, su centro y su
#                            asignación de calendario
#   contract_db              su contrato: horas semanales
#   collective_agreements_db el calendario laboral que le aplica y sus festivos;
#                            las horas del convenio si el contrato no las trae
#   organization_db          el calendario de su centro, si no tiene asignación
#   absence_db               sus ausencias APROBADAS en el rango
#   attendance_db            los días del rango en que ya tiene fichajes o
#                            jornada (de cualquier origen: plan.py los salta),
#                            y si ya hay fichajes con la marca
# y deja en $WORK (emptyDir) lo que necesita plan.py: context.tsv,
# holidays.tsv, absences.tsv, existing.tsv, existing_days.tsv.
#
# El log solo lleva el tenant, el employee_id, fechas y recuentos: ni nombres
# (salvo el nombre buscado, que ya está en el manifiesto) ni emails.
# Sale con 1 si no hay exactamente un empleado con ese nombre en el tenant, si
# no se puede sacar la jornada o si una consulta falla.
set -eu

: "${WORK:=/work}" "${TENANT:?}" "${TARGET_NAME:?}" "${RANGE_FROM:?}" "${RANGE_TO:?}" "${MARKER:?}"
export PGOPTIONS="-c default_transaction_read_only=on"
umask 077
mkdir -p "$WORK"
# Todo el log también a $WORK/read.log, que el contenedor principal repite:
# así `kubectl logs job/<nombre>` lo enseña entero
if [ -z "${ASP56_LOGGED:-}" ]; then
  rc=0; ASP56_LOGGED=1 sh "$0" "$@" > "$WORK/read.log" 2>&1 || rc=$?
  cat "$WORK/read.log"; exit "$rc"
fi

die() { echo "ERROR: $*" >&2; exit 1; }

# q <db>: el SQL de la entrada estándar, en una transacción READ ONLY, con las
# variables de psql t (tenant), name, from, to, marker y las que se pasen.
# Columnas separadas por |: el read del shell junta los tabuladores seguidos y
# se comería los campos vacíos. qtab, igual pero con tabuladores, para los
# ficheros de plan.py.
q() { sep='|'; _q "$@"; }
qtab() { sep="$(printf '\t')"; _q "$@"; }
_q() {
  db=$1; shift
  { printf 'BEGIN TRANSACTION READ ONLY;\n'; cat; printf '\nCOMMIT;\n'; } |
    psql -X -q -At -F "$sep" -v ON_ERROR_STOP=1 -d "$db" \
      -v t="$TENANT" -v name="$TARGET_NAME" -v from="$RANGE_FROM" -v to="$RANGE_TO" \
      -v marker="$MARKER" "$@"
}
ctx() { printf '%s\t%s\n' "$1" "$2" >> "$WORK/context.tsv"; }

echo "$TENANT" | grep -Eq '^[a-z][a-z0-9-]{1,29}$' || die "TENANT no válido: '$TENANT'"
: > "$WORK/context.tsv"

echo "== Conexión"
who=$(q postgres <<'SQL'
SELECT current_user || ' (bypassrls=' || rolbypassrls || ', super=' || rolsuper || ')'
  FROM pg_roles WHERE rolname = current_user;
SQL
)
echo "  $who, servidor $(q postgres <<'SQL'
SHOW server_version;
SQL
), default_transaction_read_only=$(q postgres <<'SQL'
SHOW default_transaction_read_only;
SQL
)"
case "$who" in
  *"bypassrls=true, super=false"*) ;;
  *) die "hay que entrar con un rol BYPASSRLS y no superusuario (backup_reader); sin BYPASSRLS el RLS devolvería 0 filas sin avisar" ;;
esac

echo "== 1. Tenant"
n_tenant=$(q employee_db <<'SQL'
SELECT count(*) FROM employees WHERE tenant_id = :'t';
SQL
)
[ "$n_tenant" -gt 0 ] || die "el tenant '$TENANT' no tiene ningún empleado en employee_db"
echo "  tenant_id: $TENANT ($n_tenant empleados en employee_db)"
ctx tenant "$TENANT"

echo "== 2. Empleado (nombre sin tildes, sin mayúsculas y con los espacios normalizados)"
# norm(x): minúsculas, sin tildes ni diéresis, espacios colapsados
matches=$(q employee_db <<'SQL'
WITH norm AS (
  SELECT id, hire_date, termination_date, status, work_center_id,
         regexp_replace(lower(translate(btrim(first_name) || ' ' || btrim(last_name),
                                        'ÁÉÍÓÚÜÑÀÈÌÒÙÂÊÎÔÛÇáéíóúüñàèìòùâêîôûç',
                                        'AEIOUUNAEIOUAEIOUCaeiouunaeiouaeiouc')), '\s+', ' ', 'g') AS n
    FROM employees WHERE tenant_id = :'t')
SELECT id, hire_date, coalesce(termination_date::text, ''), coalesce(status, ''),
       coalesce(work_center_id::text, '')
  FROM norm
 WHERE n = regexp_replace(lower(translate(btrim(:'name'),
                                          'ÁÉÍÓÚÜÑÀÈÌÒÙÂÊÎÔÛÇáéíóúüñàèìòùâêîôûç',
                                          'AEIOUUNAEIOUAEIOUCaeiouunaeiouaeiouc')), '\s+', ' ', 'g')
 ORDER BY id;
SQL
)
n_match=$(printf '%s' "$matches" | grep -c . || true)
echo "  coincidencias con el nombre buscado: $n_match"
[ "$n_match" -eq 1 ] || die "tiene que haber exactamente 1 empleado con ese nombre en '$TENANT' y hay $n_match; no sigo"
IFS='|' read -r emp hire term status wc <<EOF
$matches
EOF
echo "  employee_id: $emp"
echo "  alta: $hire; baja: ${term:-ninguna}; estado: $status; centro de trabajo: ${wc:-ninguno}"
ctx employee_id "$emp"; ctx hire_date "$hire"; ctx termination_date "$term"; ctx status "$status"

echo "== 3. Contrato y jornada (contract_db)"
contracts=$(q contract_db -v emp="$emp" <<'SQL'
SELECT id, start_date, coalesce(end_date::text, ''), is_current,
       coalesce(weekly_hours::text, ''), coalesce(fte::text, ''),
       coalesce(collective_agreement_id::text, '')
  FROM contracts
 WHERE tenant_id = :'t' AND employee_id = :'emp'
 ORDER BY is_current DESC, (start_date <= :'to'::date) DESC, start_date DESC;
SQL
)
n_contracts=$(printf '%s' "$contracts" | grep -c . || true)
[ "$n_contracts" -gt 0 ] || die "el empleado no tiene ningún contrato en contract_db; no puedo sacar la jornada"
IFS='|' read -r c_id c_start c_end c_current c_weekly c_fte c_agreement <<EOF
$(printf '%s\n' "$contracts" | head -n 1)
EOF
echo "  contratos: $n_contracts; uso $c_id (vigente: $c_current, desde $c_start hasta ${c_end:-sin fin})"
echo "  weekly_hours: ${c_weekly:-NULL}; fte: ${c_fte:-NULL}; convenio: ${c_agreement:-ninguno}"
ctx contract_id "$c_id"; ctx contract_start "$c_start"; ctx contract_end "$c_end"
if [ -n "$c_weekly" ]; then
  weekly="$c_weekly"; weekly_src="contrato $c_id, weekly_hours"
else
  # Sin horas en el contrato: las del convenio, por el fte (1.0 o 100 = completa)
  [ -n "$c_agreement" ] || die "el contrato no trae weekly_hours ni convenio; no puedo sacar la jornada"
  a_weekly=$(q collective_agreements_db -v ag="$c_agreement" <<'SQL'
SELECT coalesce(weekly_hours::text, '') FROM collective_agreement WHERE tenant_id = :'t' AND id = :'ag';
SQL
)
  [ -n "$a_weekly" ] || die "ni el contrato ni su convenio traen horas semanales"
  fte_frac=$(awk -v f="${c_fte:-1}" 'BEGIN { if (f > 1.5) f = f / 100; printf "%.4f", f }')
  weekly=$(awk -v w="$a_weekly" -v f="$fte_frac" 'BEGIN { printf "%.2f", w * f }')
  weekly_src="convenio $c_agreement, weekly_hours $a_weekly x fte $fte_frac (el contrato no trae weekly_hours)"
fi
echo "  jornada: $weekly h/semana ($weekly_src)"
ctx weekly_hours "$weekly"; ctx weekly_source "$weekly_src"

echo "== 4. Calendario laboral y festivos"
cal=''; cal_src=''
assign=$(q employee_db -v emp="$emp" <<'SQL'
SELECT coalesce(work_calendar_id::text, '-') FROM work_calendar_assignment
 WHERE tenant_id = :'t' AND employee_id = :'emp' AND removed_at IS NULL;
SQL
)
if [ "$assign" = "-" ]; then
  echo "  asignación propia: desvinculada de todo calendario"
elif [ -n "$assign" ]; then
  cal="$assign"; cal_src="asignación del empleado (employee_db.work_calendar_assignment)"
elif [ -n "$wc" ]; then
  cal=$(q organization_db -v wc="$wc" <<'SQL'
SELECT coalesce(work_calendar_id::text, '') FROM work_centers WHERE tenant_id = :'t' AND id = :'wc';
SQL
)
  [ -z "$cal" ] || cal_src="calendario de su centro de trabajo (organization_db.work_centers)"
fi
if [ -n "$cal" ]; then
  echo "  calendario: $cal (de: $cal_src)"
  info=$(q collective_agreements_db -v cal="$cal" <<'SQL'
SELECT year, status, locality_id, coalesce(collective_agreement_id::text, '')
  FROM work_calendar WHERE tenant_id = :'t' AND id = :'cal';
SQL
)
  if [ -z "$info" ]; then
    echo "  AVISO: ese calendario no existe en collective_agreements_db"; cal=''
  else
    IFS='|' read -r cal_year cal_status cal_loc cal_ag <<EOF
$info
EOF
    echo "  año $cal_year, estado $cal_status"
    year=$(echo "$RANGE_FROM" | cut -c1-4)
    if [ "$cal_year" != "$year" ]; then
      # El calendario es de otro año: el de $year de la misma localidad y convenio
      other=$(q collective_agreements_db -v loc="$cal_loc" -v ag="$cal_ag" -v y="$year" <<'SQL'
SELECT id FROM work_calendar
 WHERE tenant_id = :'t' AND year = :'y'::int AND status = 'ACTIVE' AND locality_id = :'loc'
   AND collective_agreement_id IS NOT DISTINCT FROM NULLIF(:'ag', '')::uuid;
SQL
)
      if [ "$(printf '%s' "$other" | grep -c . || true)" -eq 1 ]; then
        cal="$other"; cal_src="$cal_src, su equivalente de $year (misma localidad y convenio)"
        echo "  es de $cal_year: uso el de $year de la misma localidad y convenio, $cal"
      else
        echo "  AVISO: es de $cal_year y no hay uno único de $year con la misma localidad y convenio"; cal=''
      fi
    fi
  fi
fi
: > "$WORK/holidays.tsv"
if [ -n "$cal" ]; then
  qtab collective_agreements_db -v cal="$cal" > "$WORK/holidays.tsv" <<'SQL'
SELECT date, scope, name FROM holiday
 WHERE tenant_id = :'t' AND work_calendar_id = :'cal' AND date BETWEEN :'from' AND :'to'
 ORDER BY date, scope;
SQL
  if [ -s "$WORK/holidays.tsv" ]; then
    hol_src="calendario laboral $cal, $cal_src"
  else
    echo "  AVISO: el calendario no tiene festivos en el rango"
  fi
fi
if [ ! -s "$WORK/holidays.tsv" ]; then
  hol_src="lista fija de festivos nacionales de 2026 (no hay calendario laboral que aplique)"
  # 1/11 cae en domingo y se traslada al lunes 2; 6/12 cae en domingo y se
  # traslada al lunes 7 (trasladados en muchas comunidades; se toman ambos)
  cat > "$WORK/holidays.tsv" <<'EOF'
2026-01-01	NACIONAL	Año Nuevo
2026-01-06	NACIONAL	Epifanía del Señor
2026-04-03	NACIONAL	Viernes Santo
2026-05-01	NACIONAL	Fiesta del Trabajo
2026-08-15	NACIONAL	Asunción de la Virgen
2026-10-12	NACIONAL	Fiesta Nacional de España
2026-11-02	NACIONAL	Lunes siguiente a Todos los Santos (1/11 en domingo)
2026-12-07	NACIONAL	Lunes siguiente al Día de la Constitución (6/12 en domingo)
2026-12-08	NACIONAL	Inmaculada Concepción
2026-12-25	NACIONAL	Natividad del Señor
EOF
fi
echo "  festivos: $hol_src"
ctx holiday_source "$hol_src"

echo "== 5. Ausencias aprobadas en el rango (absence_db)"
qtab absence_db -v emp="$emp" > "$WORK/absences.tsv" <<'SQL'
SELECT r.start_date, r.end_date, t.code, r.half_day_start, r.half_day_end, r.days
  FROM absence_request r JOIN absence_type t ON t.id = r.absence_type_id
 WHERE r.tenant_id = :'t' AND r.employee_id = :'emp' AND r.status = 'APPROVED'
   AND r.start_date <= :'to' AND r.end_date >= :'from'
 ORDER BY r.start_date;
SQL
pending=$(q absence_db -v emp="$emp" <<'SQL'
SELECT count(*) FROM absence_request
 WHERE tenant_id = :'t' AND employee_id = :'emp' AND status = 'PENDING'
   AND start_date <= :'to' AND end_date >= :'from';
SQL
)
echo "  aprobadas: $(grep -c . "$WORK/absences.tsv" || true) (el detalle, en el plan); pendientes, que no se saltan: $pending"

echo "== 6. Lo que ya hay en attendance_db"
qtab attendance_db -v emp="$emp" > "$WORK/existing.tsv" <<'SQL'
SELECT to_char(work_date, 'YYYY-MM'), source, count(*) FROM time_entry
 WHERE tenant_id = :'t' AND employee_id = :'emp' AND work_date BETWEEN :'from' AND :'to'
 GROUP BY 1, 2 ORDER BY 1, 2;
SQL
counts=$(q attendance_db -v emp="$emp" <<'SQL'
SELECT (SELECT count(*) FROM time_entry WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND work_date BETWEEN :'from' AND :'to'),
       (SELECT count(*) FROM work_day WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND work_date BETWEEN :'from' AND :'to'),
       (SELECT count(*) FROM time_correction WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND work_date BETWEEN :'from' AND :'to'),
       (SELECT count(*) FROM time_entry WHERE tenant_id = :'t' AND employee_id = :'emp'
           AND note = :'marker');
SQL
)
IFS='|' read -r ex_entries ex_days ex_corr ex_marker <<EOF
$counts
EOF
echo "  fichajes en el rango: $ex_entries; jornadas (work_day): $ex_days; correcciones: $ex_corr"
echo "  fichajes con la marca '$MARKER' (cualquier fecha): $ex_marker"
# Por día: los que ya tienen fichajes o jornada (work_day), y cuántos fichajes
qtab attendance_db -v emp="$emp" > "$WORK/existing_days.tsv" <<'SQL'
SELECT d, sum(entries), bool_or(has_day) FROM (
  SELECT work_date AS d, count(*) AS entries, false AS has_day FROM time_entry
   WHERE tenant_id = :'t' AND employee_id = :'emp' AND work_date BETWEEN :'from' AND :'to'
   GROUP BY work_date
  UNION ALL
  SELECT work_date, 0, true FROM work_day
   WHERE tenant_id = :'t' AND employee_id = :'emp' AND work_date BETWEEN :'from' AND :'to') x
 GROUP BY d ORDER BY d;
SQL
echo "  días del rango con fichajes o jornada, que se respetan y no se rellenan: $(grep -c . "$WORK/existing_days.tsv" || true)"
if [ -s "$WORK/existing.tsv" ]; then
  echo "  fichajes en el rango por mes y origen:"
  sed 's/^/    /' "$WORK/existing.tsv"
fi
ctx existing_entries "$ex_entries"; ctx existing_work_days "$ex_days"
ctx existing_corrections "$ex_corr"; ctx existing_marker "$ex_marker"
echo "== Lectura hecha"
