#include "bench_store.h"

#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

static void copy(char *dst, size_t n, const char *src) {
    if (!src) src = "";
    size_t len = strlen(src);
    if (len >= n) len = n - 1;
    memcpy(dst, src, len);
    dst[len] = 0;
}

static void sanitize(char *s) {  // record values are single whitespace-free tokens
    for (char *p = s; *p; p++)
        if (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') *p = '_';
}

static void init_nan(BenchRun *r) {
    r->fps = r->frame_ms_median = r->frame_ms_p90 = r->frame_ms_p99 = r->frame_ms_max = NAN;
    r->work_ms_median = r->work_ms_p95 = r->cpu_ms_median = r->cpu_ms_p95 = NAN;
    r->swap_ms_median = r->swap_ms_p95 = NAN;
    r->frames = -1;
    copy(r->status, sizeof r->status, "incomplete");
}

// -- perfbench output parsing --

static double tok_after(char **tok, int n, const char *key) {  // value after key, NAN if absent/bad
    for (int i = 0; i + 1 < n; i++)
        if (!strcmp(tok[i], key)) {
            char *end;
            double v = strtod(tok[i + 1], &end);
            return end != tok[i + 1] ? v : NAN;
        }
    return NAN;
}

int bench_parse_perfbench(FILE *f, BenchRun *r) {
    memset(r, 0, sizeof *r);
    init_nan(r);
    char line[2048];
    int found = 0;
    while (fgets(line, sizeof line, f)) {
        char *tok[32];
        int n = 0;
        for (char *t = strtok(line, " \t\r\n"); t && n < 32; t = strtok(NULL, " \t\r\n")) tok[n++] = t;
        if (!n) continue;
        int i = !strcmp(tok[0], "PERFBENCH") && n > 1 ? 1 : 0;  // perfbench.txt keeps the prefix; stdout drops it
        const char *key = tok[i];
        if (!strcmp(key, "init")) {
            for (int k = i; k + 1 < n; k++)
                if (!strcmp(tok[k], "scene")) copy(r->scene, sizeof r->scene, tok[k + 1]);
        } else if (!strcmp(key, "done")) {
            if (strcmp(r->status, "failed")) copy(r->status, sizeof r->status, "complete");  // fail+done runs stay failed
        } else if (!strcmp(key, "fail")) {
            copy(r->status, sizeof r->status, "failed");
        } else if (!strcmp(key, "frames")) {  // frames N seconds S fps F
            if (i + 1 < n) {
                char *end;
                long cnt = strtol(tok[i + 1], &end, 10);
                if (end != tok[i + 1] && cnt > 0) r->frames = cnt;
            }
            double v = tok_after(tok + i, n - i, "fps");
            if (!isnan(v)) r->fps = v, found = 1;
        } else if (!strcmp(key, "frame_ms")) {
            r->frame_ms_median = tok_after(tok + i, n - i, "median");
            r->frame_ms_p90 = tok_after(tok + i, n - i, "p90");
            r->frame_ms_p99 = tok_after(tok + i, n - i, "p99");
            r->frame_ms_max = tok_after(tok + i, n - i, "max");
            found = 1;
        } else if (!strcmp(key, "work_ms") || !strcmp(key, "cpu_ms") || !strcmp(key, "swap_ms")) {
            double med = tok_after(tok + i, n - i, "median"), p95 = tok_after(tok + i, n - i, "p95");
            if (!strcmp(key, "work_ms")) r->work_ms_median = med, r->work_ms_p95 = p95;
            else if (!strcmp(key, "cpu_ms")) r->cpu_ms_median = med, r->cpu_ms_p95 = p95;
            else r->swap_ms_median = med, r->swap_ms_p95 = p95;
            found = 1;
        }
    }
    return found ? 0 : -1;
}

// -- identity stamps --

void bench_format_date(int64_t epoch, char *out, size_t n) {
    time_t t = (time_t)epoch;
    struct tm tm;
    gmtime_r(&t, &tm);
    strftime(out, n, "%Y-%m-%dT%H:%M:%SZ", &tm);
}

void bench_stamp_time(BenchRun *r, int64_t epoch) {
    static uint32_t counter;
    bench_format_date(epoch, r->date, sizeof r->date);
    time_t t = (time_t)epoch;
    struct tm tm;
    gmtime_r(&t, &tm);
    uint64_t h = 1469598103934665603ull;  // FNV-1a over epoch, pid, counter
    uint64_t mix = (uint64_t)epoch * 1099511628211ull ^ (uint64_t)getpid() << 32 ^ ++counter;
    h = (h ^ mix) * 1099511628211ull;
    h = (h ^ (mix >> 32)) * 1099511628211ull;
    snprintf(r->id, sizeof r->id, "%04d%02d%02d-%02d%02d%02d-%06x", tm.tm_year + 1900, tm.tm_mon + 1,
             tm.tm_mday, tm.tm_hour, tm.tm_min, tm.tm_sec, (unsigned)(h & 0xffffff));
}

static uint64_t fnv1a(const char *s, uint64_t h) {
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) h = (h ^ *p) * 1099511628211ull;
    return h;
}

void bench_stamp_machine(BenchRun *r) {
    char host[128] = "";
    if (gethostname(host, sizeof host) == 0) {
        host[sizeof host - 1] = 0;
        for (char *p = host; *p; p++)
            if (!((*p >= 'a' && *p <= 'z') || (*p >= 'A' && *p <= 'Z') || (*p >= '0' && *p <= '9') ||
                  *p == '.' || *p == '-' || *p == '_'))
                *p = '-';
    }
    copy(r->machine, sizeof r->machine, host[0] ? host : "unknown");
    char uuid[128] = "";
    size_t len = sizeof uuid - 1;
    if (sysctlbyname("kern.uuid", uuid, &len, NULL, 0) != 0 || !uuid[0]) {  // fallback: model + cores + cpu
        char model[64] = "", brand[128] = "";
        size_t ml = sizeof model - 1, bl = sizeof brand - 1;
        long ncpu = sysconf(_SC_NPROCESSORS_ONLN);
        sysctlbyname("hw.model", model, &ml, NULL, 0);
        sysctlbyname("machdep.cpu.brand_string", brand, &bl, NULL, 0);
        snprintf(uuid, sizeof uuid, "%s|%ld|%s", model, ncpu, brand);
    }
    uint64_t h = fnv1a(uuid, 1469598103934665603ull);
    snprintf(r->machine_id, sizeof r->machine_id, "%012llx", (unsigned long long)(h & 0xffffffffffffull));
}

// -- storage --

int bench_store_dir(char *out, size_t n) {
    const char *e = getenv("NOITAFORGE_BENCH_DIR");
    if (e && *e) return snprintf(out, n, "%s", e) >= (int)n ? -1 : 0;
    const char *home = getenv("HOME");
    if (!home || !*home) return -1;
    return snprintf(out, n, "%s/Library/Application Support/noitaforge/bench-runs", home) >= (int)n ? -1 : 0;
}

int bench_dir_inside(const char *dir, const char *cwd) {
    size_t dl = strlen(dir), cl = strlen(cwd);
    while (dl > 1 && dir[dl - 1] == '/') dl--;
    while (cl > 1 && cwd[cl - 1] == '/') cl--;
    if (dl < cl || strncmp(dir, cwd, cl) != 0) return 0;
    return dl == cl || dir[cl] == '/';
}

static int mkdir_p(const char *path) {
    char tmp[4096];
    if (strlen(path) >= sizeof tmp) return -1;
    copy(tmp, sizeof tmp, path);
    for (char *p = tmp + 1; *p; p++)
        if (*p == '/') {
            *p = 0;
            if (mkdir(tmp, 0755) && errno != EEXIST) return -1;
            *p = '/';
        }
    return mkdir(tmp, 0755) && errno != EEXIST ? -1 : 0;
}

static int fmt_metric(char *buf, size_t n, double v) { return isnan(v) ? 0 : snprintf(buf, n, "%.6f", v); }

static void put_line(FILE *f, const char *key, const char *val) {
    if (val && *val) fprintf(f, "%s %s\n", key, val);
}
static void put_num(FILE *f, const char *key, double v) {
    char buf[64];
    if (fmt_metric(buf, sizeof buf, v) > 0) fprintf(f, "%s %s\n", key, buf);
}

int bench_run_write(const BenchRun *r, const char *dir) {
    if (mkdir_p(dir)) return -1;
    BenchRun rec = *r;  // id suffixes bump on clash without mutating the caller's copy
    for (int attempt = 0; attempt < 100; attempt++) {
        char path[4400];
        snprintf(path, sizeof path, "%s/%s.txt", dir, rec.id);
        int fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0644);
        if (fd < 0) {
            if (errno != EEXIST) return -1;
            char *dash = strrchr(rec.id, '-');
            if (!dash) return -1;
            unsigned suffix = (unsigned)strtoul(dash + 1, NULL, 16) + 1;
            snprintf(dash + 1, sizeof rec.id - (size_t)(dash + 1 - rec.id), "%06x", suffix & 0xffffff);
            continue;
        }
        FILE *f = fdopen(fd, "w");
        if (!f) { close(fd); unlink(path); return -1; }
        // Record values are single tokens by construction (see bench_run_read).
        sanitize(rec.version), sanitize(rec.scene), sanitize(rec.label), sanitize(rec.binary);
        sanitize(rec.machine), sanitize(rec.machine_id), sanitize(rec.status), sanitize(rec.source);
        for (int i = 0; i < rec.nmeta; i++) sanitize(rec.meta[i]);
        fprintf(f, "noitaforge-bench-run 1\n");
        put_line(f, "id", rec.id);
        put_line(f, "date", rec.date);
        put_line(f, "version", rec.version);
        put_line(f, "scene", rec.scene);
        put_line(f, "label", rec.label);
        put_line(f, "binary", rec.binary);
        put_line(f, "machine", rec.machine);
        put_line(f, "machine_id", rec.machine_id);
        put_line(f, "status", rec.status);
        put_line(f, "source", rec.source);
        if (rec.frames >= 0) fprintf(f, "frames %ld\n", rec.frames);
        put_num(f, "fps", rec.fps);
        put_num(f, "frame_ms_median", rec.frame_ms_median);
        put_num(f, "frame_ms_p90", rec.frame_ms_p90);
        put_num(f, "frame_ms_p99", rec.frame_ms_p99);
        put_num(f, "frame_ms_max", rec.frame_ms_max);
        put_num(f, "work_ms_median", rec.work_ms_median);
        put_num(f, "work_ms_p95", rec.work_ms_p95);
        put_num(f, "cpu_ms_median", rec.cpu_ms_median);
        put_num(f, "cpu_ms_p95", rec.cpu_ms_p95);
        put_num(f, "swap_ms_median", rec.swap_ms_median);
        put_num(f, "swap_ms_p95", rec.swap_ms_p95);
        for (int i = 0; i < rec.nmeta; i++) fprintf(f, "meta.%s\n", rec.meta[i]);
        int bad = fclose(f) != 0;
        if (bad) unlink(path);
        return bad ? -1 : 0;
    }
    return -1;
}

// -- record reading --

static double *metric_slot(BenchRun *r, const char *key) {
    if (!strcmp(key, "fps")) return &r->fps;
    if (!strcmp(key, "frame_ms_median")) return &r->frame_ms_median;
    if (!strcmp(key, "frame_ms_p90")) return &r->frame_ms_p90;
    if (!strcmp(key, "frame_ms_p99")) return &r->frame_ms_p99;
    if (!strcmp(key, "frame_ms_max")) return &r->frame_ms_max;
    if (!strcmp(key, "work_ms_median")) return &r->work_ms_median;
    if (!strcmp(key, "work_ms_p95")) return &r->work_ms_p95;
    if (!strcmp(key, "cpu_ms_median")) return &r->cpu_ms_median;
    if (!strcmp(key, "cpu_ms_p95")) return &r->cpu_ms_p95;
    if (!strcmp(key, "swap_ms_median")) return &r->swap_ms_median;
    if (!strcmp(key, "swap_ms_p95")) return &r->swap_ms_p95;
    return NULL;
}

static void set_str(char *dst, size_t n, const char *val) { copy(dst, n, val); }

int bench_run_read(const char *path, BenchRun *r) {
    FILE *f = fopen(path, "r");
    if (!f) return -1;
    memset(r, 0, sizeof *r);
    init_nan(r);
    char line[2048];
    int header = 0;
    while (fgets(line, sizeof line, f)) {
        char *key = strtok(line, " \t\r\n");
        if (!key) continue;
        char *val = strtok(NULL, " \t\r\n");  // record values are single tokens (sanitized at write)
        if (!header) {
            header = !strcmp(key, "noitaforge-bench-run") && val && !strcmp(val, "1");
            continue;
        }
        if (!strncmp(key, "meta.", 5)) {  // meta lines are one token: meta.<k=v>
            if (r->nmeta < BENCH_MAX_META)
                snprintf(r->meta[r->nmeta++], sizeof r->meta[0], "%s", key + 5);
            continue;
        }
        if (!val) {  // a bare key is a corrupt line inside an otherwise headed file: skip it
            continue;
        }
        double *slot;
        if (!strcmp(key, "id")) set_str(r->id, sizeof r->id, val);
        else if (!strcmp(key, "date")) set_str(r->date, sizeof r->date, val);
        else if (!strcmp(key, "version")) set_str(r->version, sizeof r->version, val);
        else if (!strcmp(key, "scene")) set_str(r->scene, sizeof r->scene, val);
        else if (!strcmp(key, "label")) set_str(r->label, sizeof r->label, val);
        else if (!strcmp(key, "binary")) set_str(r->binary, sizeof r->binary, val);
        else if (!strcmp(key, "machine")) set_str(r->machine, sizeof r->machine, val);
        else if (!strcmp(key, "machine_id")) set_str(r->machine_id, sizeof r->machine_id, val);
        else if (!strcmp(key, "status")) set_str(r->status, sizeof r->status, val);
        else if (!strcmp(key, "source")) set_str(r->source, sizeof r->source, val);
        else if (!strcmp(key, "frames")) r->frames = strtol(val, NULL, 10);
        else if ((slot = metric_slot(r, key)) != NULL) {
            char *end;
            double v = strtod(val, &end);
            if (end != val) *slot = v;
        }
        // unknown keys are ignored: newer records stay readable by older tools
    }
    fclose(f);
    return header && r->id[0] && r->date[0] ? 0 : -1;
}

// -- diff --

const char *const BENCH_METRICS[BENCH_NMETRICS] = {"fps",          "frame_ms_median", "frame_ms_p90",
                                                   "frame_ms_p99", "frame_ms_max",    "work_ms_median",
                                                   "work_ms_p95",  "cpu_ms_median",   "cpu_ms_p95",
                                                   "swap_ms_median", "swap_ms_p95"};

double bench_metric_of(const BenchRun *r, int i) {
    switch (i) {
    case 0: return r->fps;
    case 1: return r->frame_ms_median;
    case 2: return r->frame_ms_p90;
    case 3: return r->frame_ms_p99;
    case 4: return r->frame_ms_max;
    case 5: return r->work_ms_median;
    case 6: return r->work_ms_p95;
    case 7: return r->cpu_ms_median;
    case 8: return r->cpu_ms_p95;
    case 9: return r->swap_ms_median;
    default: return r->swap_ms_p95;
    }
}

void bench_diff(const BenchRun *a, const BenchRun *b, double threshold_pct, BenchDiff *d) {
    memset(d, 0, sizeof *d);
    d->scene_mismatch = strcmp(a->scene, b->scene) != 0;
    d->machine_mismatch = a->machine_id[0] && b->machine_id[0] && strcmp(a->machine_id, b->machine_id) != 0;
    for (int i = 0; i < BENCH_NMETRICS; i++) {
        double av = bench_metric_of(a, i), bv = bench_metric_of(b, i);
        int higher_better = i == 0;  // fps only; every ms metric wants to go down
        if (isnan(av) || isnan(bv) || av == 0) {
            d->pct[i] = NAN;
            d->verdict[i] = BV_SAME;
            continue;
        }
        double pct = (bv - av) / av * 100.0;
        d->pct[i] = pct;
        double moved = higher_better ? pct : -pct;  // positive = improvement
        d->verdict[i] = moved < -threshold_pct ? BV_REGRESSION
                        : moved > threshold_pct ? BV_IMPROVEMENT
                                                : BV_SAME;
        if (d->verdict[i] == BV_REGRESSION) d->any_regression = 1;
    }
}
