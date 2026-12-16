#include <dirent.h>
#include <errno.h>
#include <fnmatch.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#include "hle.h"
#include "host.h"
#include "kernel32.h"
#include "proc.h"

enum { INVALID_HANDLE = 0xffffffffu, INVALID_ATTRIBUTES = 0xffffffffu };
enum { FILE_ATTRIBUTE_READONLY = 0x1, FILE_ATTRIBUTE_DIRECTORY = 0x10, FILE_ATTRIBUTE_NORMAL = 0x80 };
enum {
    ERROR_FILE_NOT_FOUND = 2, ERROR_PATH_NOT_FOUND = 3, ERROR_ACCESS_DENIED = 5, ERROR_INVALID_HANDLE = 6,
    ERROR_NO_MORE_FILES = 18, ERROR_FILE_EXISTS = 80, ERROR_ALREADY_EXISTS = 183, ERROR_DIR_NOT_EMPTY = 145,
    ERROR_INVALID_PARAMETER = 87,
};
enum { MOVEFILE_REPLACE_EXISTING = 0x1 };

static void set_error(CPU *c, uint32_t e) { wr32(c->fs_base + TEB_LAST_ERROR, e); }

static uint32_t win_error(int e) {  // host errno -> Windows error code
    switch (e) {
    case ENOENT: return ERROR_FILE_NOT_FOUND;
    case ENOTDIR: return ERROR_PATH_NOT_FOUND;
    case EACCES: case EPERM: return ERROR_ACCESS_DENIED;
    case EEXIST: return ERROR_ALREADY_EXISTS;
    case ENOTEMPTY: return ERROR_DIR_NOT_EMPTY;
    case EINVAL: return ERROR_INVALID_PARAMETER;
    default: return ERROR_ACCESS_DENIED;
    }
}

static int path_w(uint32_t ws, char *host, size_t n) {
    char win[4096];
    return ws && utf16_to_utf8(ws, win, sizeof win) && host_path(win, host, n);
}
static int path_a(uint32_t s, char *host, size_t n) { return s && host_path((const char *)P(s), host, n); }

static uint32_t attributes(const struct stat *st) {
    uint32_t a = S_ISDIR(st->st_mode) ? FILE_ATTRIBUTE_DIRECTORY : 0;
    if (!(st->st_mode & S_IWUSR)) a |= FILE_ATTRIBUTE_READONLY;
    return a ? a : FILE_ATTRIBUTE_NORMAL;
}

static uint64_t filetime(struct timespec t) {  // 100 ns units since 1601
    return ((uint64_t)t.tv_sec + 11644473600u) * 10000000 + t.tv_nsec / 100;
}

typedef struct { DIR *dir; char path[4096], pattern[1024]; } Find;

static int find_next(Find *f, uint32_t fd) {
    for (struct dirent *e; (e = readdir(f->dir));) {
        if (fnmatch(f->pattern, e->d_name, FNM_CASEFOLD)) continue;
        char full[4096 + 256];
        struct stat st;
        snprintf(full, sizeof full, "%s/%s", f->path, e->d_name);
        if (stat(full, &st)) continue;  // e.g. a dangling symlink
        memset(P(fd), 0, 592);
        wr32(fd, attributes(&st));
        wr64(fd + 4, filetime(st.st_birthtimespec));
        wr64(fd + 12, filetime(st.st_atimespec));
        wr64(fd + 20, filetime(st.st_mtimespec));
        wr32(fd + 28, (uint64_t)st.st_size >> 32);
        wr32(fd + 32, (uint32_t)st.st_size);
        if (utf8_to_utf16(e->d_name, fd + 44, 260) > 259) continue;  // too long for cFileName
        return 1;
    }
    return 0;
}

static uint32_t find_first(CPU *c, const char *host, uint32_t fd) {
    Find *f = calloc(1, sizeof *f);
    const char *slash = strrchr(host, '/');
    if (slash) {
        snprintf(f->path, sizeof f->path, "%.*s", (int)(slash - host), host);
        if (!f->path[0]) strcpy(f->path, "/");
    } else strcpy(f->path, ".");
    snprintf(f->pattern, sizeof f->pattern, "%s", slash ? slash + 1 : host);
    if (!strcmp(f->pattern, "*.*")) strcpy(f->pattern, "*");
    uint32_t h;
    if (!(f->dir = opendir(f->path))) set_error(c, errno == ENOENT ? ERROR_PATH_NOT_FOUND : win_error(errno)), h = 0;
    else if (!find_next(f, fd)) set_error(c, ERROR_FILE_NOT_FOUND), h = 0;
    else if (!(h = handle_new(HK_FIND, (uintptr_t)f))) set_error(c, ERROR_ACCESS_DENIED);
    if (h) return h;
    if (f->dir) closedir(f->dir);
    free(f);
    return INVALID_HANDLE;
}

HOST_STDCALL(kernel32, FindFirstFileW, 8) {  // (pattern, WIN32_FIND_DATAW *)
    char host[4096];
    if (!path_w(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, INVALID_HANDLE);
    ret_i32(c, find_first(c, host, ARG(1)));
}

HOST_STDCALL(kernel32, FindFirstFileExW, 24) {
    char host[4096];
    if (!path_w(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, INVALID_HANDLE);
    ret_i32(c, find_first(c, host, ARG(2)));
}

HOST_STDCALL(kernel32, FindNextFileW, 8) {
    uint64_t f;
    if (!handle_get(ARG(0), HK_FIND, &f)) return set_error(c, ERROR_INVALID_HANDLE), ret_i32(c, 0);
    if (!find_next((Find *)(uintptr_t)f, ARG(1))) return set_error(c, ERROR_NO_MORE_FILES), ret_i32(c, 0);
    ret_i32(c, 1);
}

HOST_STDCALL(kernel32, FindClose, 4) {
    uint64_t f;
    if (!handle_get(ARG(0), HK_FIND, &f) || !handle_close(ARG(0)))
        return set_error(c, ERROR_INVALID_HANDLE), ret_i32(c, 0);
    closedir(((Find *)(uintptr_t)f)->dir);
    free((Find *)(uintptr_t)f);
    ret_i32(c, 1);
}

static uint32_t get_attributes(CPU *c, const char *host) {
    struct stat st;
    if (stat(host, &st)) return set_error(c, win_error(errno)), INVALID_ATTRIBUTES;
    return attributes(&st);
}
HOST_STDCALL(kernel32, GetFileAttributesA, 4) {
    char host[4096];
    if (!path_a(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, INVALID_ATTRIBUTES);
    ret_i32(c, get_attributes(c, host));
}
HOST_STDCALL(kernel32, GetFileAttributesW, 4) {
    char host[4096];
    if (!path_w(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, INVALID_ATTRIBUTES);
    ret_i32(c, get_attributes(c, host));
}

static uint32_t check(CPU *c, int failed) {
    if (failed) set_error(c, win_error(errno));
    return !failed;
}

HOST_STDCALL(kernel32, CreateDirectoryA, 8) {  // (path, security)
    char host[4096];
    if (!path_a(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, 0);
    ret_i32(c, check(c, mkdir(host, 0755) != 0));
}
HOST_STDCALL(kernel32, CreateDirectoryW, 8) {
    char host[4096];
    if (!path_w(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, 0);
    ret_i32(c, check(c, mkdir(host, 0755) != 0));
}

HOST_STDCALL(kernel32, DeleteFileW, 4) {
    char host[4096];
    if (!path_w(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, 0);
    ret_i32(c, check(c, unlink(host) != 0));
}

HOST_STDCALL(kernel32, MoveFileExW, 12) {
    char from[4096], to[4096];
    struct stat st;
    if (!path_w(ARG(0), from, sizeof from) || !path_w(ARG(1), to, sizeof to))
        return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, 0);
    if (!(ARG(2) & MOVEFILE_REPLACE_EXISTING) && !stat(to, &st)) return set_error(c, ERROR_ALREADY_EXISTS), ret_i32(c, 0);
    ret_i32(c, check(c, rename(from, to) != 0));
}

static uint32_t copy_file(CPU *c, const char *from, const char *to, int fail_if_exists) {
    FILE *in = fopen(from, "rb");
    if (!in) return check(c, 1);
    FILE *out = fopen(to, fail_if_exists ? "wbx" : "wb");
    if (!out) {
        int e = errno;
        fclose(in);
        errno = e;
        return set_error(c, e == EEXIST ? ERROR_FILE_EXISTS : win_error(e)), 0;
    }
    char buf[65536];
    size_t n;
    int ok = 1;
    while ((n = fread(buf, 1, sizeof buf, in))) ok &= fwrite(buf, 1, n, out) == n;
    ok &= !ferror(in);
    fclose(in);
    ok &= !fclose(out);
    if (!ok) set_error(c, ERROR_ACCESS_DENIED);
    return ok;
}
HOST_STDCALL(kernel32, CopyFileA, 12) {
    char from[4096], to[4096];
    if (!path_a(ARG(0), from, sizeof from) || !path_a(ARG(1), to, sizeof to)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, 0);
    ret_i32(c, copy_file(c, from, to, ARG(2)));
}
HOST_STDCALL(kernel32, CopyFileW, 12) {
    char from[4096], to[4096];
    if (!path_w(ARG(0), from, sizeof from) || !path_w(ARG(1), to, sizeof to)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, 0);
    ret_i32(c, copy_file(c, from, to, ARG(2)));
}

/* Minimal synchronous file IO (cont.33 game-path smoke blocker: FMOD
 * calls CreateFileW during/after Initialize to load banks). Sync-only:
 * overlapped!=NULL fails closed; access/disposition subset covers the
 * open/read/write/seek patterns FMOD's file layer uses. Handles own
 * their fd (closed by CloseHandle). */
#include <fcntl.h>
/* Cont34 (Terra-S3): unsupported CreateFile parameters are REJECTED
 * explicitly (ERROR_INVALID_PARAMETER) instead of being silently
 * downgraded: access must be GENERIC_READ/WRITE/RW exactly (no 0, no
 * EXECUTE/DELETE/SYNCHRONIZE bits), share bits must be within the
 * FILE_SHARE_* mask, flags must stay within the supported subset
 * (attribute byte + BACKUP_SEMANTICS/SEQUENTIAL_SCAN/RANDOM_ACCESS;
 * OVERLAPPED/NO_BUFFERING/DELETE_ON_CLOSE/etc. fail closed), and a
 * template handle is unsupported. Guest buffers are range-validated
 * (no wrap past the 4 GiB guest window) before any host transfer.
 * SUBSET LIMITS (cont36, honest labeling): accepted share modes are
 * NOT enforced (host fd sharing semantics are not modeled) and the
 * security descriptor is accepted-but-ignored (never dereferenced);
 * unsupported VALUES still fail closed with 87 above. */
static uint32_t create_file_common(CPU *c, const char *host, uint32_t access, uint32_t share,
                                   uint32_t disposition, uint32_t flags, uint32_t templ) {
    if (templ) return set_error(c, ERROR_INVALID_PARAMETER), INVALID_HANDLE;
    if (access != 0x80000000u && access != 0x40000000u && access != 0xc0000000u)
        return set_error(c, ERROR_INVALID_PARAMETER), INVALID_HANDLE;
    if (share & ~7u) return set_error(c, ERROR_INVALID_PARAMETER), INVALID_HANDLE;
    if (flags & ~(0x000000ffu | 0x02000000u | 0x08000000u | 0x10000000u))
        return set_error(c, ERROR_INVALID_PARAMETER), INVALID_HANDLE;
    int rd = (access & 0x80000000u) != 0, wr = (access & 0x40000000u) != 0;
    int mode = rd && wr ? O_RDWR : wr ? O_WRONLY : O_RDONLY;
    switch (disposition) {
    case 1: mode |= O_CREAT | O_EXCL; break;   // CREATE_NEW
    case 2: mode |= O_CREAT | O_TRUNC; break;  // CREATE_ALWAYS
    case 3: break;                             // OPEN_EXISTING
    case 4: mode |= O_CREAT; break;            // OPEN_ALWAYS
    case 5:                                    // TRUNCATE_EXISTING
        if (!wr) return set_error(c, ERROR_ACCESS_DENIED), INVALID_HANDLE;
        mode |= O_TRUNC; break;
    default: return set_error(c, ERROR_INVALID_PARAMETER), INVALID_HANDLE;
    }
    int fd = open(host, mode, 0666);
    if (fd < 0) return set_error(c, win_error(errno)), INVALID_HANDLE;
    uint32_t h = handle_new(HK_FILE, (uint64_t)(uintptr_t)(intptr_t)fd);
    if (!h) { close(fd); return set_error(c, ERROR_ACCESS_DENIED), INVALID_HANDLE; }
    return h;
}
HOST_STDCALL(kernel32, CreateFileW, 28) {  // (name, access, share, security, disposition, flags, template)
    char host[4096];
    if (!path_w(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, INVALID_HANDLE);
    ret_i32(c, create_file_common(c, host, ARG(1), ARG(2), ARG(4), ARG(5), ARG(6)));
}
HOST_STDCALL(kernel32, CreateFileA, 28) {
    char host[4096];
    if (!path_a(ARG(0), host, sizeof host)) return set_error(c, ERROR_PATH_NOT_FOUND), ret_i32(c, INVALID_HANDLE);
    ret_i32(c, create_file_common(c, host, ARG(1), ARG(2), ARG(4), ARG(5), ARG(6)));
}
static int file_fd(CPU *c, uint32_t h, int *fd_out) {
    uint64_t d;
    if (!handle_get(h, HK_FILE, &d)) { set_error(c, ERROR_INVALID_HANDLE); return 0; }
    *fd_out = (int)(uintptr_t)d;
    return 1;
}
/* Guest range check (SUBSET, cont36 Terra-S3 honest labeling): len==0
 * always ok; otherwise ptr must be nonzero and ptr+len must not wrap
 * past the 4 GiB guest window. In-window does NOT imply dereferenceable:
 * guest guard pages (thread-stack guards are PROT_NONE, proc.c) and any
 * unmapped guest ranges inside the window will fault host-side exactly
 * like guest code touching them (crash hook) — page-level validation
 * against a mapping table is NOT implemented. Do not claim fail-closed
 * enforcement beyond null/wrap. */
static int guest_range_ok(uint32_t ptr, uint32_t len) {
    if (!len) return 1;
    return ptr != 0 && (uint64_t)ptr + len <= 0x100000000ull;
}
HOST_STDCALL(kernel32, ReadFile, 20) {  // (handle, buf, nbytes, *read, overlapped)
    int fd;
    if (ARG(4)) { set_error(c, ERROR_INVALID_PARAMETER); return ret_i32(c, 0); }  // sync-only subset
    if (!file_fd(c, ARG(0), &fd)) return ret_i32(c, 0);
    if (!guest_range_ok(ARG(1), ARG(2)) || (ARG(3) && !guest_range_ok(ARG(3), 4))) {
        set_error(c, ERROR_INVALID_PARAMETER);
        return ret_i32(c, 0);
    }
    ssize_t n = read(fd, P(ARG(1)), ARG(2));
    if (n < 0) { set_error(c, win_error(errno)); return ret_i32(c, 0); }
    if (ARG(3)) wr32(ARG(3), (uint32_t)n);
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, WriteFile, 20) {
    int fd;
    if (ARG(4)) { set_error(c, ERROR_INVALID_PARAMETER); return ret_i32(c, 0); }
    if (!file_fd(c, ARG(0), &fd)) return ret_i32(c, 0);
    if (!guest_range_ok(ARG(1), ARG(2)) || (ARG(3) && !guest_range_ok(ARG(3), 4))) {
        set_error(c, ERROR_INVALID_PARAMETER);
        return ret_i32(c, 0);
    }
    uint32_t left = ARG(2);
    const uint8_t *p = P(ARG(1));
    while (left) {
        ssize_t n = write(fd, p, left);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) { set_error(c, win_error(errno)); return ret_i32(c, 0); }
        p += n; left -= (uint32_t)n;
    }
    if (ARG(3)) wr32(ARG(3), ARG(2));
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, SetFilePointer, 16) {  // (handle, dist_lo, *dist_hi, method)
    int fd;
    if (!file_fd(c, ARG(0), &fd)) return ret_i32(c, 0xffffffffu);
    if (ARG(3) > 2 || (ARG(2) && !guest_range_ok(ARG(2), 4))) {
        set_error(c, ERROR_INVALID_PARAMETER);
        return ret_i32(c, 0xffffffffu);
    }
    // With a high-word pointer: unsigned compose, reinterpret signed
    // (correct for lo bit31 set + positive hi). Without one (cont35
    // Terra-S3): the 32-bit displacement is SIGN-extended.
    uint64_t u = ARG(2) ? (((uint64_t)rd32(ARG(2)) << 32) | ARG(1)) : (uint64_t)(int64_t)(int32_t)ARG(1);
    int64_t dist = (int64_t)u;
    off_t r = lseek(fd, (off_t)dist, (int)ARG(3));
    if (r < 0) { set_error(c, win_error(errno)); return ret_i32(c, 0xffffffffu); }
    if (ARG(2)) wr32(ARG(2), (uint32_t)((uint64_t)r >> 32));
    ret_i32(c, (uint32_t)r);
}
HOST_STDCALL(kernel32, GetFileSize, 8) {  // (handle, *size_hi)
    int fd = -1;
    struct stat st;
    if (!file_fd(c, ARG(0), &fd) || fstat(fd, &st)) { if (fd >= 0) set_error(c, win_error(errno)); return ret_i32(c, 0xffffffffu); }
    if (ARG(1)) {
        if (!guest_range_ok(ARG(1), 4)) { set_error(c, ERROR_INVALID_PARAMETER); return ret_i32(c, 0xffffffffu); }
        wr32(ARG(1), (uint32_t)((uint64_t)st.st_size >> 32));
    }
    ret_i32(c, (uint32_t)st.st_size);
}
HOST_STDCALL(kernel32, GetFileSizeEx, 8) {  // (handle, *LARGE_INTEGER)
    int fd = -1;
    struct stat st;
    if (!ARG(1) || !guest_range_ok(ARG(1), 8)) { set_error(c, ERROR_INVALID_PARAMETER); return ret_i32(c, 0); }
    if (!file_fd(c, ARG(0), &fd) || fstat(fd, &st)) { if (fd >= 0) set_error(c, win_error(errno)); return ret_i32(c, 0); }
    wr64(ARG(1), (uint64_t)st.st_size);
    ret_i32(c, 1);
}
HOST_STDCALL(kernel32, GetFileType, 4) {
    int fd;
    if (!file_fd(c, ARG(0), &fd)) return ret_i32(c, 0);
    ret_i32(c, 1);  // FILE_TYPE_DISK
}
HOST_STDCALL(kernel32, FlushFileBuffers, 4) {
    int fd;
    if (!file_fd(c, ARG(0), &fd)) return ret_i32(c, 0);
    if (fsync(fd) < 0) { set_error(c, win_error(errno)); return ret_i32(c, 0); }  // propagate (cont34; was swallowed)
    ret_i32(c, 1);
}
