import com.aspavi.attendance.entity.TimeEntry;
import com.aspavi.attendance.entity.TimeEntryKind;
import com.aspavi.attendance.service.WorkDayCalculator;

import java.nio.file.Files;
import java.nio.file.Path;
import java.time.OffsetDateTime;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Objects;
import java.util.Random;
import java.util.UUID;

/**
 * ASP-56: pasa cada día de un plan.tsv de plan.py por el WorkDayCalculator
 * REAL de aspavi-attendance-service y compara campo a campo con lo que calculó
 * plan.py (worked, break, first_in, last_out, is_open, has_anomaly,
 * anomaly_note y balance).
 *
 * Los fichajes de cada día se le pasan desordenados (barajados con semilla
 * fija), como podría devolverlos la base: el cálculo tiene que ordenarlos.
 *
 * Uso: java CalculatorCheck plan.tsv
 */
public class CalculatorCheck {

    private static final DateTimeFormatter PG = DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm:ssxxx");

    public static void main(String[] args) throws Exception {
        WorkDayCalculator calculator = new WorkDayCalculator();
        Random shuffle = new Random(56);
        int days = 0, entries = 0, failures = 0, anomalies = 0;
        for (String line : Files.readAllLines(Path.of(args[0]))) {
            if (line.isBlank()) continue;
            String[] f = line.split("\t", -1);
            String date = f[0];
            int expected = Integer.parseInt(f[2]);

            List<TimeEntry> list = new ArrayList<>();
            for (String p : f[3].split(";")) {
                String[] kv = p.split("@", 2);
                list.add(TimeEntry.builder()
                    .id(UUID.randomUUID())
                    .kind(TimeEntryKind.valueOf(kv[0]))
                    .occurredAt(OffsetDateTime.parse(kv[1]))
                    .voided(false)
                    .build());
            }
            Collections.shuffle(list, shuffle);
            entries += list.size();

            WorkDayCalculator.Result r = calculator.compute(list);
            Integer balance = calculator.balance(r.workedMinutes(), expected);

            List<String> diffs = new ArrayList<>();
            cmp(diffs, "worked_minutes", String.valueOf(r.workedMinutes()), f[4]);
            cmp(diffs, "break_minutes", String.valueOf(r.breakMinutes()), f[5]);
            cmp(diffs, "first_in", fmt(r.firstIn()), f[6]);
            cmp(diffs, "last_out", fmt(r.lastOut()), f[7]);
            cmp(diffs, "is_open", String.valueOf(r.open()), f[8]);
            cmp(diffs, "has_anomaly", String.valueOf(r.anomaly()), f[9]);
            cmp(diffs, "anomaly_note", r.anomalyNote() == null ? "" : r.anomalyNote(), f[10]);
            cmp(diffs, "balance_minutes", String.valueOf(balance), f[11]);
            days++;
            if (r.anomaly()) anomalies++;
            if (!diffs.isEmpty()) {
                failures++;
                System.out.println("DIFERENTE " + date + " (" + f[1] + "): " + String.join("; ", diffs));
            }
        }
        System.out.printf("%s: %d días, %d fichajes, %d con anomalía; %d días distintos%n",
            args[0], days, entries, anomalies, failures);
        System.exit(failures == 0 && days > 0 ? 0 : 1);
    }

    private static String fmt(OffsetDateTime t) {
        return t == null ? "" : t.format(PG);
    }

    private static void cmp(List<String> diffs, String field, String java, String python) {
        if (!Objects.equals(java, python)) {
            diffs.add(field + " java=" + java + " plan.py=" + python);
        }
    }
}
