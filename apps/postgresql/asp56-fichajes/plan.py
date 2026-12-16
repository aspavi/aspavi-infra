#!/usr/bin/env python3
"""Fichajes de ejemplo (ASP-56), paso 2: PLANIFICAR. initContainer `plan`.

Lee lo que dejó read.sh en $WORK y genera, sin tocar ninguna base:
  entries.values   las filas de time_entry, como filas de un VALUES de SQL:
                   (kind, hora local, occurred_at con offset, work_date)
  workdays.values  las filas de work_day, igual
  plan.tsv         una línea por día laborable (para la verificación local)
  plan.log         el informe que se ve en el log del Job

Reglas (ver README.md, "Fichajes de ejemplo (ASP-56)"):
  - Lunes a viernes del rango, dentro del alta del empleado; se saltan los
    días que ya tienen fichajes o jornada (de cualquier origen: no se tocan),
    los festivos del calendario que le aplica y sus ausencias aprobadas (la
    ausencia entera, también la de medio día).
  - Si ya hay fichajes con la marca, no planifica nada (plan.skip): la carga
    ya está hecha y el Job no tiene que hacer nada.
  - Jornada esperada: la semanal del contrato. Si da 7 h o más al día, los
    viernes son más cortos: de lunes a jueves 20 min más y el viernes 80 menos,
    así cada semana suma lo del contrato. Si no, todos los días igual.
  - Día normal: IN 08:50-09:05, BREAK_START 14:00 +-6 min, BREAK_END 30-45 min
    después, OUT para que lo trabajado sea lo esperado -6..+12 min (y, si cabe,
    entre 17:50 y 18:15).
  - 3 días "por debajo": salen 2.5-3.3 h antes, sin pausa.
  - 3 días con anomalía, de las que marca WorkDayCalculator y que no dejan la
    jornada abierta: sin BREAK_START, dos IN seguidos y sin IN.
  - Aleatoriedad con semilla fija por día ("ASP-56/<fecha>"): mismos datos de
    entrada, mismos fichajes.
  - Hora de Europe/Madrid con la regla de la UE (último domingo de marzo y de
    octubre). La imagen no trae tzdata; check.sh lo contrasta con el tzdb de
    Postgres antes de dar nada por bueno.
  - work_day: compute() es una copia fiel de WorkDayCalculator.compute de
    aspavi-attendance-service; scripts/asp56/ lo comprueba contra la clase Java.

Sale con 1 si los datos de entrada no cuadran.
"""
import datetime as dt
import os
import random
import re
import sys
from typing import NamedTuple, Optional

WORK = os.environ.get("WORK", "/work")
MARKER = os.environ.get("MARKER", "Datos de ejemplo (ASP-56)")
SEED = "ASP-56"
UUID_RE = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
TENANT_RE = re.compile(r"^[a-z][a-z0-9-]{1,29}$")

# Días especiales: el primer laborable de lunes a jueves a partir de cada fecha
ANOMALY_TARGETS = [
    ("2026-03-11", "NO_BREAK_START"),  # olvida iniciar la pausa
    ("2026-06-17", "DOUBLE_IN"),       # ficha la entrada dos veces
    ("2026-10-21", "NO_IN"),           # olvida fichar la entrada
]
BELOW_TARGETS = ["2026-02-18", "2026-05-13", "2026-11-18"]
FRIDAY_SHIFT_MIN = 20       # de lunes a jueves, cuánto más; el viernes, 4 veces menos
FRIDAY_SHIFT_FROM = 7 * 60  # solo si la jornada diaria media llega a 7 h


# ── WorkDayCalculator.compute, copia fiel ─────────────────────────────
class Entry(NamedTuple):
    kind: str
    at: dt.datetime  # con offset
    id: Optional[str] = None
    replaces_entry_id: Optional[str] = None
    voided: bool = False


class Result(NamedTuple):
    worked_minutes: int
    break_minutes: int
    first_in: Optional[dt.datetime]
    last_out: Optional[dt.datetime]
    open: bool
    anomaly: bool
    anomaly_note: Optional[str]


def effective_entries(entries):
    """WorkDayCalculator.effectiveEntries: fuera las sustituidas y las anulaciones."""
    replaced = {e.replaces_entry_id for e in entries if e.replaces_entry_id is not None}
    live = [e for e in entries if e.id not in replaced and not e.voided]
    # List.sort de Java es estable, sorted también
    return sorted(live, key=lambda e: e.at)


def compute(entries):
    """WorkDayCalculator.compute, línea a línea."""
    live = effective_entries(entries)
    if not live:
        return Result(0, 0, None, None, False, False, None)
    worked_s = 0
    break_s = 0
    first_in = last_out = open_in = open_break = None
    anomaly = None
    for e in live:
        at = e.at
        if e.kind == "IN":
            if open_in is not None and anomaly is None:
                anomaly = "Dos entradas seguidas sin salida intermedia"
            if first_in is None:
                first_in = at
            open_in = at
        elif e.kind == "OUT":
            if open_in is None:
                if anomaly is None:
                    anomaly = "Salida sin entrada previa"
                continue
            if open_break is not None:
                break_s += seconds_between(open_break, at)
                open_break = None
            worked_s += seconds_between(open_in, at)
            open_in = None
            last_out = at
        elif e.kind == "BREAK_START":
            if open_in is None and anomaly is None:
                anomaly = "Pausa iniciada sin estar fichado"
            open_break = at
        elif e.kind == "BREAK_END":
            if open_break is None:
                if anomaly is None:
                    anomaly = "Fin de pausa sin pausa iniciada"
                continue
            break_s += seconds_between(open_break, at)
            open_break = None
        else:
            raise ValueError(e.kind)
    is_open = open_in is not None
    if is_open and anomaly is None:
        anomaly = "Jornada sin fichaje de salida"
    net = max(0, worked_s - break_s)
    # (int) (x / 60) en Java trunca hacia cero; aquí x >= 0, así que es //
    return Result(net // 60, break_s // 60, first_in, last_out, is_open, anomaly is not None, anomaly)


def seconds_between(a, b):
    """Duration.between(a, b).getSeconds(): segundos enteros, hacia abajo."""
    return (b - a) // dt.timedelta(seconds=1)


def balance(worked, expected):
    return None if expected is None else worked - expected


# ── Europe/Madrid ─────────────────────────────────────────────────────
def last_sunday(year, month):
    nxt = dt.date(year + (month == 12), month % 12 + 1, 1)
    d = nxt - dt.timedelta(days=1)
    return d - dt.timedelta(days=(d.weekday() - 6) % 7)


def madrid(day, hh, mm, ss):
    """Hora local de Madrid de un día laborable, con su offset.

    Verano (+02:00) desde el último domingo de marzo hasta el último de
    octubre. Los cambios son en domingo de madrugada y aquí solo hay horas de
    08:00 a 19:00 de lunes a viernes, así que basta con la fecha.
    """
    summer = last_sunday(day.year, 3) <= day < last_sunday(day.year, 10)
    tz = dt.timezone(dt.timedelta(hours=2 if summer else 1))
    return dt.datetime(day.year, day.month, day.day, hh, mm, ss, tzinfo=tz)


def at_minute(day, minute_of_day_s):
    """Segundos desde medianoche local -> datetime con offset."""
    s = int(minute_of_day_s)
    return madrid(day, s // 3600, (s // 60) % 60, s % 60)


# ── Generación ────────────────────────────────────────────────────────
DIAS = ["lunes", "martes", "miércoles", "jueves", "viernes", "sábado", "domingo"]


def wd(day, full=False):
    return DIAS[day.weekday()] if full else DIAS[day.weekday()][:3]


def hm(minutes):
    if minutes is None:
        return "-"
    sign = "-" if minutes < 0 else ""
    m = abs(minutes)
    return f"{sign}{m // 60}h {m % 60:02d}m"


def day_rng(day):
    return random.Random(f"{SEED}/{day.isoformat()}")


def gen_day(day, expected, kind):
    """Los fichajes de un día. kind: NORMAL, BELOW o una anomalía."""
    r = day_rng(day)
    sec = lambda lo_min, hi_min: r.randint(int(lo_min * 60), int(hi_min * 60))  # noqa: E731
    t_in = sec(8 * 60 + 50, 9 * 60 + 5)
    out = []
    if kind == "BELOW":
        # Sale antes (médico, gestiones): 2.5-3.3 h menos, sin pausa
        worked = expected * 60 - sec(150, 200)
        out += [("IN", t_in), ("OUT", t_in + worked)]
        return out
    t_bs = sec(14 * 60 - 6, 14 * 60 + 6)
    brk = sec(30, 45)
    t_be = t_bs + brk
    target = expected * 60 + sec(-6, 12)
    t_out = t_in + target + brk
    # Si cabe, que la salida caiga entre 17:50 y 18:15 sin salirse de -6..+12
    lo = max(t_in + brk + expected * 60 - 6 * 60, (17 * 60 + 50) * 60)
    hi = min(t_in + brk + expected * 60 + 12 * 60, (18 * 60 + 15) * 60)
    if lo < hi:
        t_out = r.randint(lo, hi)
    if t_be + 30 * 60 >= t_out:
        # Jornada corta: la pausa no cabe a las 14:00, va a mitad de jornada
        t_bs = t_in + (t_out - t_in - brk) // 2
        t_be = t_bs + brk
    with_break = expected > 6 * 60 and t_be + 30 * 60 < t_out
    if kind == "NORMAL":
        out.append(("IN", t_in))
        if with_break:
            out += [("BREAK_START", t_bs), ("BREAK_END", t_be)]
        out.append(("OUT", t_out))
    elif kind == "NO_BREAK_START":
        out += [("IN", t_in), ("BREAK_END", t_be), ("OUT", t_out)]
    elif kind == "DOUBLE_IN":
        out += [("IN", t_in), ("IN", t_in + sec(1, 3)),
                ("BREAK_START", t_bs), ("BREAK_END", t_be), ("OUT", t_out)]
    elif kind == "NO_IN":
        out += [("BREAK_START", t_bs), ("BREAK_END", t_be), ("OUT", t_out)]
    else:
        raise ValueError(kind)
    return out


def read_tsv(name):
    path = os.path.join(WORK, name)
    with open(path, encoding="utf-8") as f:
        return [line.rstrip("\n").split("\t") for line in f if line.strip()]


def die(msg):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(1)


def sql_str(s):
    return "NULL" if s is None else "'" + str(s).replace("'", "''") + "'"


def ts(x):
    return None if x is None else x.isoformat(sep=" ")


def build(ctx, holidays, absences, rng_from, rng_to, existing=None):
    """Devuelve (días, saltados, info). Pura: la usa también la verificación.

    existing: {fecha: (fichajes, tiene work_day)} de lo que ya hay en
    attendance_db; esos días se respetan y no se generan.
    """
    existing = existing or {}
    weekly_min = round(float(ctx["weekly_hours"]) * 60)
    daily = round(weekly_min / 5)
    if daily <= 0:
        die(f"jornada de {ctx['weekly_hours']} h/semana: no se puede generar")
    if daily >= FRIDAY_SHIFT_FROM:
        exp = {wd: daily + FRIDAY_SHIFT_MIN for wd in range(4)}
        exp[4] = weekly_min - 4 * (daily + FRIDAY_SHIFT_MIN)
    else:
        exp = {wd: daily for wd in range(5)}

    lo = max(rng_from, dt.date.fromisoformat(ctx["hire_date"]))
    hi = rng_to
    if ctx.get("termination_date"):
        hi = min(hi, dt.date.fromisoformat(ctx["termination_date"]) - dt.timedelta(days=1))

    hol = {}
    for row in holidays:
        hol.setdefault(dt.date.fromisoformat(row[0]), []).append(row)
    absent = {}
    for row in absences:
        a, b = dt.date.fromisoformat(row[0]), dt.date.fromisoformat(row[1])
        d = a
        while d <= b:
            absent.setdefault(d, row)
            d += dt.timedelta(days=1)

    workdays, skipped = [], {"existing": [], "holiday": [], "absence": [], "outside": 0}
    d = rng_from
    while d <= rng_to:
        if d.weekday() < 5:
            if d < lo or d > hi:
                skipped["outside"] += 1
            elif d in existing:
                skipped["existing"].append(d)
            elif d in hol:
                skipped["holiday"].append(d)
            elif d in absent:
                skipped["absence"].append(d)
            else:
                workdays.append(d)
        d += dt.timedelta(days=1)

    special = {}

    def pick(target):
        t = dt.date.fromisoformat(target)
        for w in workdays:
            if w >= t and w.weekday() < 4 and w not in special \
                    and (w - dt.timedelta(days=1)) not in special:
                return w
        return None

    moves = []
    for target, kind in ANOMALY_TARGETS + [(t, "BELOW") for t in BELOW_TARGETS]:
        w = pick(target)
        if w:
            special[w] = kind
            t = dt.date.fromisoformat(target)
            # el primer laborable de L-J desde el objetivo ya tenía fichajes: se movió
            skipped_on_way = [e for e in skipped["existing"] if t <= e < w and e.weekday() < 4]
            moves.append((kind, target, w, skipped_on_way))

    days = []
    for w in workdays:
        kind = special.get(w, "NORMAL")
        expected = exp[w.weekday()]
        punches = [(k, at_minute(w, s)) for k, s in gen_day(w, expected, kind)]
        res = compute([Entry(k, at) for k, at in punches])
        days.append({"date": w, "kind": kind, "expected": expected, "punches": punches,
                     "result": res, "balance": balance(res.worked_minutes, expected)})
    overlap = [x["date"] for x in days if x["date"] in existing]
    if overlap:
        die(f"el plan pisa días que ya existen: {overlap[:5]}")
    info = {"weekly_min": weekly_min, "daily": daily, "exp": exp, "lo": lo, "hi": hi,
            "hol": hol, "absent": absent, "moves": moves}
    return days, skipped, info


def main():
    ctx = dict(read_tsv("context.tsv"))
    for k in ("tenant", "employee_id", "hire_date", "weekly_hours"):
        if not ctx.get(k):
            die(f"falta {k} en context.tsv")
    if not TENANT_RE.match(ctx["tenant"]):
        die("tenant no válido")
    if not UUID_RE.match(ctx["employee_id"]):
        die("employee_id no es un uuid")
    rng_from = dt.date.fromisoformat(os.environ["RANGE_FROM"])
    rng_to = dt.date.fromisoformat(os.environ["RANGE_TO"])
    holidays = read_tsv("holidays.tsv")
    absences = read_tsv("absences.tsv")
    existing = {dt.date.fromisoformat(r[0]): (int(r[1]), r[2] == "t")
                for r in read_tsv("existing_days.tsv")}
    p = print
    p(f"== Plan: tenant {ctx['tenant']}, employee_id {ctx['employee_id']}")
    marked = int(ctx.get("existing_marker") or 0)
    if marked > 0:
        # Ya cargado: lo que hay en el rango es, al menos en parte, nuestro. No se
        # planifica nada; load.sh lo vuelve a comprobar en la base y no hace nada.
        p(f"  YA CARGADO: hay {marked} fichajes con la marca '{MARKER}'. No planifico nada.")
        for name in ("entries.values", "workdays.values", "plan.tsv"):
            open(os.path.join(WORK, name), "w").close()
        with open(os.path.join(WORK, "plan.counts"), "w", encoding="utf-8") as f:
            f.write("0\t0\n")
        open(os.path.join(WORK, "plan.skip"), "w").close()
        p("== Plan hecho (vacío)")
        return
    days, skipped, info = build(ctx, holidays, absences, rng_from, rng_to, existing)
    if not days:
        die("no sale ningún día laborable en el rango")

    p(f"  rango pedido: {rng_from} a {rng_to}; con el alta/baja del empleado: {info['lo']} a {info['hi']}")
    if ctx.get("contract_start") and dt.date.fromisoformat(ctx["contract_start"]) > info["lo"]:
        p(f"  AVISO: el contrato empieza el {ctx['contract_start']}, después del inicio del rango;"
          " se usa su jornada para todo el rango")
    exp = info["exp"]
    p(f"== Jornada: {ctx['weekly_hours']} h/semana = {info['weekly_min']} min ({ctx['weekly_source']})")
    p(f"  media diaria: {info['daily']} min ({hm(info['daily'])})")
    if exp[0] != exp[4]:
        p(f"  reparto: lunes a jueves {exp[0]} min ({hm(exp[0])}), viernes {exp[4]} min ({hm(exp[4])});"
          f" 4 x {exp[0]} + {exp[4]} = {4 * exp[0] + exp[4]} min/semana")
    else:
        p(f"  todos los días {exp[0]} min ({hm(exp[0])}); viernes igual (no llega a 7 h/día)")
    p(f"  expected_minutes de cada work_day: el de su día de la semana")

    p(f"== Festivos ({ctx['holiday_source']})")
    for d in sorted(info["hol"]):
        if rng_from <= d <= rng_to:
            for row in info["hol"][d]:
                wk = "se salta" if d.weekday() < 5 else "fin de semana"
                p(f"  {d} {wd(d)}  {row[1]:<10} {row[2] if len(row) > 2 else ''}  ({wk})")
    p(f"  laborables que se saltan por festivo: {len(skipped['holiday'])}")

    p("== Días que ya tienen fichajes o jornada: se respetan, no se rellenan")
    if not existing:
        p("  ninguno")
    else:
        by_month = {}
        for d, (n, has_day) in sorted(existing.items()):
            m = by_month.setdefault(d.strftime("%Y-%m"), [0, 0, 0, 0])
            m[0] += 1
            m[1] += n
            m[2] += has_day
            m[3] += d in skipped["existing"]
        p(f"  {'mes':<8} {'días':>5} {'fichajes':>9} {'work_day':>9} {'laborables que se saltan':>25}")
        for m, (nd, ne, nw, nl) in by_month.items():
            p(f"  {m:<8} {nd:>5} {ne:>9} {nw:>9} {nl:>25}")
        p(f"  total: {len(existing)} días, {sum(n for n, _ in existing.values())} fichajes;"
          f" laborables que se saltan por esto: {len(skipped['existing'])}")

    p("== Ausencias aprobadas en el rango")
    if not absences:
        p("  ninguna")
    for row in absences:
        start, end, code, hs, he, ndays = row
        half = " (medio día: se salta el día entero)" if "t" in (hs, he) else ""
        p(f"  {start} a {end}  tipo {code}, {ndays} días{half}")
    p(f"  laborables que se saltan por ausencia: {len(skipped['absence'])}")

    n_entries = sum(len(d["punches"]) for d in days)
    by_kind = {}
    for d in days:
        for k, _ in d["punches"]:
            by_kind[k] = by_kind.get(k, 0) + 1
    p("== Qué se insertaría")
    p(f"  jornadas (work_day): {len(days)}")
    p(f"  fichajes (time_entry): {n_entries}  "
      + ", ".join(f"{k} {by_kind.get(k, 0)}" for k in ("IN", "BREAK_START", "BREAK_END", "OUT")))
    p(f"  laborables fuera del alta: {skipped['outside']}")
    p(f"  todos con source=IMPORT, note='{MARKER}', device_info='seed-asp56', recorded_by NULL")
    tot_w = sum(d["result"].worked_minutes for d in days)
    tot_e = sum(d["expected"] for d in days)
    p(f"  total trabajado {hm(tot_w)}, esperado {hm(tot_e)}, saldo {hm(tot_w - tot_e)}")
    p("  días especiales (objetivo -> día elegido):")
    for kind, target, w, way in info["moves"]:
        note = f"  movido: {', '.join(map(str, way))} ya tenía(n) fichajes" if way else ""
        p(f"    {kind:<15} {target} -> {w}{note}")
    p("  y quedan así:")
    for d in days:
        if d["kind"] != "NORMAL":
            r = d["result"]
            what = r.anomaly_note if r.anomaly else "por debajo de la jornada"
            p(f"    {d['date']} {wd(d['date'])}  {d['kind']:<15} trabajado {hm(r.worked_minutes)},"
              f" saldo {hm(d['balance'])}: {what}")
    dst = [d for d in days if d["punches"][0][1].utcoffset() == dt.timedelta(hours=2)]
    p(f"  días en horario de verano (+02:00): {len(dst)}, de {dst[0]['date'] if dst else '-'}"
      f" a {dst[-1]['date'] if dst else '-'}")

    # 3 días de muestra: uno de invierno, un viernes de verano y una anomalía
    samples = []
    winter = next((d for d in days if d["kind"] == "NORMAL" and d["date"].weekday() < 4), None)
    summer_fri = next((d for d in days if d["kind"] == "NORMAL" and d["date"].weekday() == 4
                       and d in dst), None)
    anomaly = next((d for d in days if d["result"].anomaly), None)
    for s in (winter, summer_fri, anomaly):
        if s and s not in samples:
            samples.append(s)
    p("== Días de muestra")
    for d in samples:
        r = d["result"]
        p(f"  {d['date']} {wd(d['date'], True)} ({d['kind']})")
        for k, at in d["punches"]:
            p(f"    {k:<12} {at.isoformat()}")
        p(f"    work_day: worked_minutes={r.worked_minutes} ({hm(r.worked_minutes)}),"
          f" break_minutes={r.break_minutes}, expected_minutes={d['expected']},"
          f" balance_minutes={d['balance']}")
        p(f"              first_in={ts(r.first_in)}, last_out={ts(r.last_out)},"
          f" is_open={str(r.open).lower()}, has_anomaly={str(r.anomaly).lower()},"
          f" anomaly_note={r.anomaly_note!r}, computed_at=now()")

    with open(os.path.join(WORK, "entries.values"), "w", encoding="utf-8") as f:
        rows = []
        for d in days:
            for k, at in d["punches"]:
                rows.append(f"({sql_str(k)}, {sql_str(at.replace(tzinfo=None).isoformat(sep=' '))},"
                            f" {sql_str(at.isoformat(sep=' '))}, {sql_str(d['date'].isoformat())})")
        f.write(",\n".join(rows) + "\n")
    with open(os.path.join(WORK, "workdays.values"), "w", encoding="utf-8") as f:
        rows = []
        for d in days:
            r = d["result"]
            rows.append("(" + ", ".join([
                sql_str(d["date"].isoformat()), str(r.worked_minutes), str(r.break_minutes),
                str(d["expected"]), str(d["balance"]), sql_str(ts(r.first_in)), sql_str(ts(r.last_out)),
                str(r.open).lower(), str(r.anomaly).lower(), sql_str(r.anomaly_note)]) + ")")
        f.write(",\n".join(rows) + "\n")
    with open(os.path.join(WORK, "plan.tsv"), "w", encoding="utf-8") as f:
        for d in days:
            r = d["result"]
            f.write("\t".join([
                d["date"].isoformat(), d["kind"], str(d["expected"]),
                ";".join(f"{k}@{at.isoformat()}" for k, at in d["punches"]),
                str(r.worked_minutes), str(r.break_minutes), ts(r.first_in) or "", ts(r.last_out) or "",
                str(r.open).lower(), str(r.anomaly).lower(), r.anomaly_note or "", str(d["balance"])]) + "\n")
    with open(os.path.join(WORK, "plan.counts"), "w", encoding="utf-8") as f:
        f.write(f"{n_entries}\t{len(days)}\n")
    p("== Plan hecho")


if __name__ == "__main__":
    main()
