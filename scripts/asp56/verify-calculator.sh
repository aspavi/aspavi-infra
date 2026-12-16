#!/bin/sh
# ASP-56: comprueba que plan.py calcula cada work_day igual que el
# WorkDayCalculator REAL de aspavi-attendance-service. Local; no toca ninguna
# base ni el clúster, y no cambia nada en attendance-service.
#
#   1. Saca de attendance-service (git show $ATT_REF) WorkDayCalculator.java,
#      TimeEntry.java y sus dos enums, y los compila con Lombok, la API de JPA
#      y spring-context del repositorio local de Maven (~/.m2).
#   2. Genera el plan con apps/postgresql/asp56-fichajes/plan.py sobre las
#      entradas de fixture/ (calendario, ausencias y los 22 días de julio que ya
#      tienen fichajes, como en acme) con tres
#      jornadas: 37 h (L-J 7h44 y V 6h04), 40 h (L-J 8h20 y V 6h40) y 20 h
#      (4 h todos los días, sin pausa).
#   3. Pasa TODOS los días de cada plan por la clase Java, con los fichajes
#      desordenados, y compara campo a campo (CalculatorCheck.java).
#
# Uso: scripts/asp56/verify-calculator.sh
#   ATT_REPO  clon de aspavi-attendance-service (por defecto, al lado de este repo)
#   ATT_REF   commit o rama (por defecto origin/main, la imagen desplegada)
set -eu

here=$(cd "$(dirname "$0")" && pwd)
infra=$(cd "$here/../.." && pwd)
: "${ATT_REPO:=$infra/../aspavi-attendance-service}" "${ATT_REF:=origin/main}" "${M2:=$HOME/.m2/repository}"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

jar() { # jar <dir en ~/.m2> <versión mínima de la forma x.y>: el más nuevo
  ls -d "$M2/$1"/*/ 2>/dev/null | sed 's#/$##; s#.*/##' | grep -E '^[0-9]+\.[0-9]+(\.[0-9]+)?$' |
    sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1 | while read -r v; do
      f="$M2/$1/$v/$(basename "$1")-$v.jar"; [ -f "$f" ] && echo "$f"
    done
}
lombok=$(jar org/projectlombok/lombok)
jpa=$(jar jakarta/persistence/jakarta.persistence-api)
spring=$(jar org/springframework/spring-context)
for j in "$lombok" "$jpa" "$spring"; do
  [ -n "$j" ] || { echo "ERROR: falta un jar en $M2 (lombok, jakarta.persistence-api o spring-context)" >&2; exit 1; }
done

echo "== WorkDayCalculator de aspavi-attendance-service@$ATT_REF ($(git -C "$ATT_REPO" rev-parse --short "$ATT_REF"))"
src=com/aspavi/attendance
mkdir -p "$tmp/src/$src/entity" "$tmp/src/$src/service" "$tmp/classes"
for f in service/WorkDayCalculator entity/TimeEntry entity/TimeEntryKind entity/TimeEntrySource; do
  git -C "$ATT_REPO" show "$ATT_REF:src/main/java/$src/$f.java" > "$tmp/src/$src/$f.java"
done
cp "$here/CalculatorCheck.java" "$tmp/src/"
javac -J-Dsun.misc.unsafe.memory.access=allow -nowarn -proc:full -cp "$lombok:$jpa:$spring" -processorpath "$lombok" -d "$tmp/classes" \
  "$tmp/src/$src/entity/"*.java "$tmp/src/$src/service/"*.java "$tmp/src/CalculatorCheck.java"
echo "  compilado con $(basename "$lombok"), $(basename "$jpa"), $(basename "$spring")"

echo "== Hora de Madrid: plan.py (regla de la UE) contra zoneinfo, cada día de 2026 a las 08:50 y a las 18:15"
YEAR=2026 PLAN="$infra/apps/postgresql/asp56-fichajes/plan.py" python3 - <<'PY'
import datetime as dt, importlib.util, os, zoneinfo
spec = importlib.util.spec_from_file_location("plan", os.environ["PLAN"])
plan = importlib.util.module_from_spec(spec); spec.loader.exec_module(plan)
tz, y, bad, n = zoneinfo.ZoneInfo("Europe/Madrid"), int(os.environ["YEAR"]), 0, 0
d = dt.date(y, 1, 1)
while d.year == y:
    for hh, mm in ((8, 50), (18, 15)):
        mine = plan.madrid(d, hh, mm, 0)
        ref = dt.datetime(d.year, d.month, d.day, hh, mm, tzinfo=tz)
        n += 1; bad += mine.utcoffset() != ref.utcoffset()
    d += dt.timedelta(days=1)
print(f"  {n} horas comprobadas, {bad} con otro offset"); raise SystemExit(bad != 0)
PY

rc=0
for weekly in 37.00 40.00 20.00; do
  echo "== Jornada de $weekly h/semana"
  w="$tmp/work-$weekly"; mkdir -p "$w"
  cp "$here/fixture/holidays.tsv" "$here/fixture/absences.tsv" "$here/fixture/existing_days.tsv" "$w/"
  sed "s/^weekly_hours	.*/weekly_hours	$weekly/" "$here/fixture/context.tsv" > "$w/context.tsv"
  WORK="$w" RANGE_FROM=2026-01-01 RANGE_TO=2026-12-15 python3 "$infra/apps/postgresql/asp56-fichajes/plan.py" > "$w/plan.log"
  grep -E '^  (reparto|todos los días|jornadas|fichajes \(time_entry\)|total: )' "$w/plan.log"
  java -cp "$tmp/classes" CalculatorCheck "$w/plan.tsv" | sed "s#$w/##" || rc=1
done
[ "$rc" = 0 ] && echo "OK: plan.py y WorkDayCalculator coinciden en todos los días" || echo "HAY DIFERENCIAS"
exit $rc
