// The crash reporter. See crash.h.
//
// One report format, two ways in:
//   - a fatal host signal (SIGSEGV/SIGBUS/SIGILL/SIGFPE) from recompiled code: the handler
//     records the guest CPU state, the fault address attributed to guest space, and the
//     recompiled frame's F_ symbol, then restores the default disposition and re-raises, so
//     the process still dies by signal and macOS still writes its own report;
//   - an honest exit (rt_crash_hook): the message and the guest CPU at the call site.
//
// The signal path is async-signal-safe: open/write/close and manual formatting only, no stdio,
// no malloc, no guest-heap reads. It writes the raw report first and rewrites it with dladdr
// symbolication second, so a pathological symbolication can never take the artifact with it.

#include "crash.h"

#include <dirent.h>
#include <dlfcn.h>  // dladdr, Dl_info (macOS declares them here, not in a dladdr.h)
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/ucontext.h>
#include <time.h>
#include <unistd.h>

#include "heap.h"

// rt.c: the most recently entered import thunk, "dll!name", for the report.
extern const char *rt_last_import(char *buf, size_t n);
#include "proc.h"
#include "rt.h"

#if defined(__arm64__)
#include <mach/arm/thread_status.h>
#endif

// msvcr120.c: the guest's unhandled-exception filter, if it registered one through
// __crtSetUnhandledExceptionFilter. The report names it, so a crash never again loses the
// game's own crash handler in silence.
extern uint32_t crt_ue_filter;

enum { REPORT_MAX = 4096, PATH_MAX_LEN = 4400 };
static char BUF[REPORT_MAX];
static int LEN;
static char CRASHDIR[4096];
static char PATH[PATH_MAX_LEN];
static char ALTSTACK[SIGSTKSZ * 2];

// -- formatting: signal-safe, no stdio, no malloc --

static void putn(const char *s, int n) {
    if (LEN + n < REPORT_MAX - 1) { memcpy(BUF + LEN, s, n); LEN += n; }
}
static void put(const char *s) { putn(s, (int)strlen(s)); }
static void putx(uint64_t v, int digits) {
    static const char H[] = "0123456789abcdef";
    char t[16];
    for (int i = 0; i < digits; i++) t[digits - 1 - i] = H[(v >> (4 * i)) & 15];
    putn(t, digits);
}
static void putoff(uint64_t v) {  // hex offset, unpadded: truncating a big frame offset would mislead
    static const char H[] = "0123456789abcdef";
    char t[17];
    int n = 0;
    do { t[n++] = H[v & 15]; v >>= 4; } while (v);
    while (n) putn(&t[--n], 1);
}
static void puti(int64_t v, int width) {  // signed decimal, zero-padded to width
    char t[24], d[24];
    int n = 0, k = 0;
    uint64_t u = v < 0 ? -(uint64_t)v : (uint64_t)v;
    do { d[k++] = (char)('0' + u % 10); u /= 10; } while (u);
    if (v < 0) t[n++] = '-';
    while (n + k < width) t[n++] = '0';
    while (k) t[n++] = d[--k];
    putn(t, n);
}
static void put_utc(int64_t epoch) {  // civil_from_days; no libc time formatting in here
    int64_t days = epoch / 86400, secs = epoch % 86400;
    if (secs < 0) { secs += 86400; days--; }
    int64_t z = days + 719468;
    int64_t era = (z >= 0 ? z : z - 146096) / 146097;
    int64_t doe = z - era * 146097;
    int64_t yoe = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    int64_t y = yoe + era * 400;
    int64_t doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    int64_t mp = (5 * doy + 2) / 153;
    int64_t d = doy - (153 * mp + 2) / 5 + 1;
    int64_t m = mp + (mp < 10 ? 3 : -9);
    y += m <= 2;
    put("time ");
    puti(y, 4); put("-"); puti(m, 2); put("-"); puti(d, 2); put(" ");
    puti(secs / 3600, 2); put(":"); puti((secs / 60) % 60, 2); put(":"); puti(secs % 60, 2);
    put(" UTC ("); puti(epoch, 0); put(")\n");
}

static void crash_dir(void) {
    if (CRASHDIR[0]) return;
    const char *e = getenv("NOITAFORGE_CRASH_DIR");
    if (e && *e) {
        int n = (int)strlen(e);
        if (n >= (int)sizeof CRASHDIR) n = (int)sizeof CRASHDIR - 1;
        memcpy(CRASHDIR, e, n);
        CRASHDIR[n] = 0;
    } else {
        const char *home = getenv("HOME");
        static const char SUF[] = "/Library/Logs/noitaforge";
        int n = home ? (int)strlen(home) : 0;
        if (n + (int)sizeof SUF < (int)sizeof CRASHDIR) {
            memcpy(CRASHDIR, home ? home : "", n);
            memcpy(CRASHDIR + n, SUF, sizeof SUF);
        }
    }
    mkdir(CRASHDIR, 0755);  // EEXIST is fine
}

static void report_path(int64_t epoch) {
    int n = 0;
    for (const char *p = CRASHDIR; *p && n < (int)sizeof PATH - 32; ) PATH[n++] = *p++;
    if (n && PATH[n - 1] != '/') PATH[n++] = '/';
    static const char PRE[] = "crash-";
    for (const char *p = PRE; *p; ) PATH[n++] = *p++;
    char t[16];
    int k = 0;
    uint32_t pid = getpid();
    do { t[k++] = (char)('0' + pid % 10); pid /= 10; } while (pid);
    while (k) PATH[n++] = t[--k];
    PATH[n++] = '-';
    int64_t u = epoch < 0 ? -epoch : epoch;
    k = 0;
    do { t[k++] = (char)('0' + u % 10); u /= 10; } while (u);
    while (k) PATH[n++] = t[--k];
    static const char SUF[] = ".txt";
    for (const char *p = SUF; *p; ) PATH[n++] = *p++;
    PATH[n] = 0;
}

// -- report rotation (init / honest-exit paths only; see crash.h) --

// name must hold any legal filename (NAME_MAX is 255): at 64 bytes a longer
// report name truncated on copy, and rotation then unlinked a nonexistent
// path while the real file stayed forever. 256 covers every filename.
typedef struct { char name[256]; int64_t mtime, size; } CrashEnt;

static int crash_name(const char *s) {  // report_path's shape: crash-<pid>-<epoch>.txt
    size_t n = strlen(s);
    return n > 13 && strncmp(s, "crash-", 6) == 0 && strcmp(s + n - 4, ".txt") == 0;
}

static int crash_ent_cmp(const void *a, const void *b) {  // oldest first; name breaks ties
    const CrashEnt *x = a, *y = b;
    if (x->mtime != y->mtime) return x->mtime < y->mtime ? -1 : 1;
    return strcmp(x->name, y->name);
}

void crash_rotate_dir(const char *dir, int max_files, int64_t max_bytes) {
    if (!dir || !*dir) return;
    if (max_files < 0) max_files = 0;
    if (max_bytes < 0) max_bytes = 0;
    DIR *d = opendir(dir);
    if (!d) return;  // no directory yet: nothing to bound
    CrashEnt *ents = NULL;
    size_t n = 0, cap = 0;
    int64_t total = 0;
    for (struct dirent *e; (e = readdir(d));) {
        if (!crash_name(e->d_name)) continue;
        char path[4400];
        snprintf(path, sizeof path, "%s/%s", dir, e->d_name);
        struct stat st;
        if (stat(path, &st) || !S_ISREG(st.st_mode)) continue;
        if (n == cap) {
            CrashEnt *ne = realloc(ents, (cap = cap ? 2 * cap : 32) * sizeof *ents);
            if (!ne) break;
            ents = ne;
        }
        snprintf(ents[n].name, sizeof ents[n].name, "%s", e->d_name);
        ents[n].mtime = (int64_t)st.st_mtime;
        ents[n].size = (int64_t)st.st_size;
        total += ents[n].size;
        n++;
    }
    closedir(d);
    if (n > 1) qsort(ents, n, sizeof *ents, crash_ent_cmp);
    for (size_t i = 0; i < n && ((int64_t)i < (int64_t)n - max_files || total > max_bytes); i++) {
        char path[4400];
        snprintf(path, sizeof path, "%s/%s", dir, ents[i].name);
        if (unlink(path) == 0) total -= ents[i].size;
    }
    free(ents);
}

static void crash_rotate_reserved(void) {  // leave room for the one report about to be written
    int files = CRASH_KEEP_FILES;
    int64_t bytes = CRASH_KEEP_BYTES;
    const char *e = getenv("NOITAFORGE_CRASH_KEEP_FILES");
    if (e && *e) { long v = strtol(e, NULL, 10); if (v >= 1 && v < 100000) files = (int)v; }
    e = getenv("NOITAFORGE_CRASH_KEEP_BYTES");
    if (e && *e) { long long v = strtoll(e, NULL, 10); if (v >= 0 && v < (1ll << 40)) bytes = v; }
    crash_rotate_dir(CRASHDIR, files > 0 ? files - 1 : 0, bytes > REPORT_MAX ? bytes - REPORT_MAX : 0);
}

static void flush(void) {
    int fd = open(PATH, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return;
    int off = 0;
    while (off < LEN) {
        ssize_t w = write(fd, BUF + off, LEN - off);
        if (w <= 0) break;
        off += (int)w;
    }
    close(fd);
}

// -- the report --

static const char *sig_name(int sig) {
    switch (sig) {
    case SIGSEGV: return "SIGSEGV";
    case SIGBUS: return "SIGBUS";
    case SIGILL: return "SIGILL";
    case SIGFPE: return "SIGFPE";
    default: return "signal";
    }
}

static void put_attribution(uint32_t g) {
    if (g >= HEAP_LO && g < HEAP_HI) { put("guest heap"); return; }
    if (g >= STACKS_LO && g < STACKS_LO + STACK_SLOT * MAX_THREADS) { put("a guest thread stack"); return; }
    if (g >= TEBS_LO && g < TEBS_LO + TEB_SLOT * MAX_THREADS) { put("a guest TEB/TLS page"); return; }
    if (g >= THUNK_BASE && g < THUNK_BASE + THUNK_STRIDE * (1 << 16)) { put("an import thunk"); return; }
    uint32_t msvcp = rt_module_base("msvcp120.dll");
    if (msvcp && g >= msvcp) put("msvcp120.dll");
    else put("noita.exe's image space");
}

static void put_fsym(const char *name, uint64_t rip, uint64_t saddr) {
    (void)rip; (void)saddr;  // the host offset is already on the rip line
    const char *p = name[0] == '_' ? name + 1 : name;  // dladdr may keep the leading underscore
    if (strncmp(p, "F_", 2)) return;
    p += 2;
    uint32_t a = 0;
    for (int i = 0; i < 8; i++) {
        char ch = p[i];
        int d = ch >= '0' && ch <= '9' ? ch - '0'
              : ch >= 'a' && ch <= 'f' ? ch - 'a' + 10
              : ch >= 'A' && ch <= 'F' ? ch - 'A' + 10 : -1;
        if (d < 0) return;
        a = a * 16 + (uint32_t)d;
    }
    put(" = guest function ");
    putx(a, 8);
}

static void dump_cpu(CPU *c) {
    if (!c) {
        put("guest registers: none (the fault was outside recompiled code)\n");
        return;
    }
    uint32_t tid = rd32(c->fs_base + TEB_TID);
    put("guest thread slot "); puti(THREAD_SLOT(tid), 0); put(", tid "); puti(tid, 0); put("\n");
    const struct { const char *n; uint32_t v; } R[] = {
        {"eax", c->eax}, {"ecx", c->ecx}, {"edx", c->edx}, {"ebx", c->ebx},
        {"esp", c->esp}, {"ebp", c->ebp}, {"esi", c->esi}, {"edi", c->edi},
    };
    for (int i = 0; i < 4; i++) {
        put("  "); put(R[2 * i].n); put(" "); putx(R[2 * i].v, 8);
        put("  "); put(R[2 * i + 1].n); put(" "); putx(R[2 * i + 1].v, 8);
        put("\n");
    }
    put("  fs_base "); putx(c->fs_base, 8); put("\n");
    for (int i = 0; i < 8; i++) {
        put("  xmm"); puti(i, 0); put(" ");
        const uint8_t *b = c->xmm[i].b;
        for (int k = 0; k < 16; k++) putx(b[k], 2);
        put("\n");
    }
    put("  st_top "); puti(c->st_top, 0); put("  fpu_cw "); putx(c->fpu_cw, 4);
    put("  fpu_sw "); putx(c->fpu_sw, 4); put("\n");
    for (int i = 0; i < 8; i++) {
        double d = c->st[(c->st_top + i) & 7];
        uint64_t bits;
        memcpy(&bits, &d, 8);
        put("  st"); puti(i, 0); put(" "); putx(bits, 16); put("\n");
    }
    if (crt_ue_filter) {
        put("unhandled-exception filter "); putx(crt_ue_filter, 8);
        put(" registered, never invoked\n");
    }
}

// symbolize: run dladdr on the host rip (not signal-safe; the signal path writes the raw
// report first and only then tries this).
static void emit(const char *what, CPU *c, uint32_t caller, int sig, int si_code, uint64_t fault,
                 uint64_t rip, int symbolize) {
    LEN = 0;
    struct timespec ts;
    clock_gettime(CLOCK_REALTIME, &ts);
    report_path(ts.tv_sec);
    put("noitaforge crash report\n");
    put_utc(ts.tv_sec);
    put("pid "); puti(getpid(), 0); put("\n");
    put("reason: "); put(what); put("\n");
    if (sig) {
        put("signal "); put(sig_name(sig)); put(" ("); puti(sig, 0); put("), si_code "); puti(si_code, 0); put("\n");
        if (fault) {
            put("fault host "); putx(fault, 16);
            if (fault >= MEM_HOST_BASE && fault < MEM_HOST_BASE + (1ull << 32)) {
                put(" = guest "); putx((uint32_t)(fault - MEM_HOST_BASE), 8); put(" (");
                put_attribution((uint32_t)(fault - MEM_HOST_BASE));
                put(")\n");
            } else {
                put(" (outside the guest map)\n");
            }
        }
    }
    if (caller) {
        put("called from guest "); putx(caller, 8); put("\n");
        char imp[128];
        if (rt_last_import(imp, sizeof imp)) { put("last import: "); put(imp); put("\n"); }
        // EBP may be a general register. Only follow frames within this stack.
        if (c && c->esp >= STACKS_LO && c->esp < STACKS_LO + STACK_SLOT * MAX_THREADS) {
            put("guest stack:");
            uint32_t top = STACKS_LO + ((c->esp - STACKS_LO) / STACK_SLOT + 1) * STACK_SLOT;
            uint32_t ebp = c->ebp;
            for (int k = 0; k < 10 && ebp >= c->esp && ebp >= top - STACK_SIZE &&
                            ebp <= top - 8 && !(ebp & 3); k++) {
                uint32_t ra = rd32(ebp + 4);
                uint32_t next = rd32(ebp);
                put(" "); putx(ra, 8);
                if (next <= ebp) break;
                ebp = next;
            }
            put("\n");
        }
    }
    if (rip) {
        put("host rip "); putx(rip, 16);
        if (symbolize) {
            Dl_info di;
            if (dladdr((void *)(uintptr_t)rip, &di) && di.dli_sname) {
                put(" in "); put(di.dli_sname);
                if (di.dli_saddr) { put("+"); putoff(rip - (uint64_t)(uintptr_t)di.dli_saddr); }
                put_fsym(di.dli_sname, rip, di.dli_saddr ? (uint64_t)(uintptr_t)di.dli_saddr : 0);
            }
        }
        put("\n");
    }
    dump_cpu(c);
}

// -- the two ways in --

static void note(const char *what, CPU *c, uint32_t caller) {  // rt_crash_hook
    crash_dir();
    crash_rotate_reserved();  // honest-exit path: full stdio/dirent is safe here
    emit(what, c ? c : rt_thread_cpu, caller, 0, 0, 0, 0, 1);
    flush();
}

__attribute__((constructor)) static void install_hook(void) { rt_crash_hook = note; }

static void crash_handler(int sig, siginfo_t *si, void *uc) {
    ucontext_t *u = uc;
    uint64_t rip = 0;
#if defined(__arm64__)
    rip = arm_thread_state64_get_pc(u->uc_mcontext->__ss);
#elif defined(__x86_64__)
    rip = u->uc_mcontext->__ss.__rip;
#else
#error "crash.c: no program-counter extraction for this architecture"
#endif
    uint64_t fault = sig == SIGILL || sig == SIGSEGV || sig == SIGBUS ? (uint64_t)(uintptr_t)si->si_addr : 0;
    if (rt_signal_mute_hook) rt_signal_mute_hook();  // audio hard-mute (atomic-only hook)
    crash_dir();
    emit(sig_name(sig), rt_thread_cpu, 0, sig, si->si_code, fault, rip, 0);
    flush();
    emit(sig_name(sig), rt_thread_cpu, 0, sig, si->si_code, fault, rip, 1);
    flush();
    struct sigaction dfl;
    memset(&dfl, 0, sizeof dfl);
    dfl.sa_handler = SIG_DFL;
    sigaction(sig, &dfl, NULL);
    // The kernel blocks the caught signal during the handler; without unblocking it here the
    // re-raise stays pending forever and the _exit below runs instead of dying by signal.
    sigset_t unblock;
    sigemptyset(&unblock);
    sigaddset(&unblock, sig);
    pthread_sigmask(SIG_UNBLOCK, &unblock, NULL);
    raise(sig);  // the process still dies by signal; the macOS report still happens
    _exit(128 + sig);
}

void crash_init(void) {
    crash_dir();
    crash_rotate_reserved();  // bound reports a previous process died with (signal path never rotates)
    if (access(CRASHDIR, W_OK))  // say so once, at startup, instead of silently losing every report
        fprintf(stderr, "[noitaforge] crash: reports cannot be written to %s: %s\n", CRASHDIR, strerror(errno));
    stack_t ss;
    memset(&ss, 0, sizeof ss);
    ss.ss_sp = ALTSTACK;
    ss.ss_size = sizeof ALTSTACK;
    sigaltstack(&ss, NULL);  // a stack-overflow fault still gets its report
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_sigaction = crash_handler;
    sa.sa_flags = SA_SIGINFO | SA_ONSTACK;
    sigemptyset(&sa.sa_mask);
    static const int SIGS[] = {SIGSEGV, SIGBUS, SIGILL, SIGFPE};
    for (size_t i = 0; i < sizeof SIGS / sizeof *SIGS; i++) sigaction(SIGS[i], &sa, NULL);
}
