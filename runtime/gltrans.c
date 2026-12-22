// GLSL 1.10 (Noita's dialect) to MSL: see gltrans.h and docs/GL-SURFACE.md.
// Preprocess (the dialect's whole preprocessor: #version/#define/#ifdef/#ifndef/#else/#endif
// plus object-like #define NAME VALUE token substitution), parse to an AST, emit MSL.
// Unsupported syntax fails with a message instead of compiling something wrong.
#include "gltrans.h"

#include <ctype.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
    char *s;
    size_t n, cap;
} Str;

static void str_add(Str *b, const char *s, size_t n) {
    if (b->n + n + 1 > b->cap) {
        b->cap = b->cap ? b->cap * 2 : 512;
        while (b->cap < b->n + n + 1) b->cap *= 2;
        b->s = realloc(b->s, b->cap);
    }
    memcpy(b->s + b->n, s, n), b->n += n, b->s[b->n] = 0;
}
static void str_str(Str *b, const char *s) { str_add(b, s, strlen(s)); }
static void str_fmt(Str *b, const char *fmt, ...) {
    char buf[1024];
    va_list a;
    va_start(a, fmt);
    vsnprintf(buf, sizeof buf, fmt, a);
    va_end(a);
    str_str(b, buf);
}
static void str_ch(Str *b, char c) { str_add(b, &c, 1); }

static void *xmalloc(size_t n) {
    void *p = calloc(1, n);
    if (!p) exit(2);
    return p;
}
static char *xstrdup(const char *s) {
    char *p = strdup(s);
    if (!p) exit(2);
    return p;
}

// ---- preprocessor ---------------------------------------------------------
typedef struct {
    char *name, *val;
} Macro;

static char *pp_process(const char *src) {
    Str clean = {0}, out = {0};
    for (const char *p = src;;) {
        if (!*p) break;
        if (p[0] == '/' && p[1] == '/') {
            while (*p && *p != '\n') p++;
            continue;
        }
        if (p[0] == '/' && p[1] == '*') {
            p += 2;
            while (*p && !(*p == '*' && p[1] == '/')) {
                if (*p == '\n') str_ch(&clean, '\n');
                p++;
            }
            p += 2;
            continue;
        }
        str_ch(&clean, *p++);
    }
    Macro macros[64];
    int nmacro = 0;
    int live[32], taken[32], sp = 0;
    const char *line = clean.s;
    while (*line) {
        const char *eol = strchr(line, '\n');
        size_t len = eol ? (size_t)(eol - line) : strlen(line);
        const char *t = line;
        while (t < line + len && isspace((unsigned char)*t)) t++;
        int inblock = sp == 0 || live[sp - 1];
        if (t < line + len && *t == '#') {
            const char *arg = t + 1;
            while (*arg == ' ' || *arg == '\t') arg++;
            char kw[32] = {0}, word[64] = {0};
            int nk = 0, nw = 0;
            while (nk < 31 && isalpha((unsigned char)*arg)) kw[nk++] = *arg++;
            while (*arg == ' ' || *arg == '\t') arg++;
            while (nw < 63 && (isalnum((unsigned char)*arg) || *arg == '_')) word[nw++] = *arg++;
            if (!strcmp(kw, "version") || !strcmp(kw, "extension") || !strcmp(kw, "line")) {
                // ignored: the translator owns versioning
            } else if (!strcmp(kw, "define") && inblock && nmacro < 64) {
                while (*arg == ' ' || *arg == '\t') arg++;
                const char *ve = arg;
                while (*ve && *ve != '\n') ve++;
                while (ve > arg && (ve[-1] == ' ' || ve[-1] == '\t' || ve[-1] == '\r')) ve--;
                char *val = xmalloc((size_t)(ve - arg) + 1);
                memcpy(val, arg, (size_t)(ve - arg)), val[ve - arg] = 0;
                macros[nmacro++] = (Macro){xstrdup(word), val};
            } else if ((!strcmp(kw, "ifdef") || !strcmp(kw, "ifndef")) && sp < 32) {
                int have = 0;
                for (int i = 0; i < nmacro; i++)
                    if (!strcmp(macros[i].name, word)) have = 1;
                if (!strcmp(kw, "ifndef")) have = !have;
                live[sp] = inblock && have, taken[sp] = inblock && have, sp++;
            } else if (!strcmp(kw, "else") && sp) {
                int parent = sp > 1 ? live[sp - 2] : 1;
                live[sp - 1] = parent && !taken[sp - 1], taken[sp - 1] = 1;
            } else if (!strcmp(kw, "endif") && sp) {
                sp--;
            } else if (inblock) {
                // non-directive lines pass through with object-like macro substitution
                const char *p = t;
                while (p < line + len) {
                    if (isalpha((unsigned char)*p) || *p == '_') {
                        const char *s = p;
                        while (p < line + len && (isalnum((unsigned char)*p) || *p == '_')) p++;
                        int sub = 0;
                        for (int i = 0; i < nmacro; i++)
                            if ((size_t)(p - s) == strlen(macros[i].name) &&
                                !strncmp(s, macros[i].name, (size_t)(p - s))) {
                                str_str(&out, macros[i].val), sub = 1;
                                break;
                            }
                        if (!sub) str_add(&out, s, (size_t)(p - s));
                    } else {
                        str_ch(&out, *p++);
                    }
                }
                str_ch(&out, '\n');
            }
        } else if (inblock) {
            // object-like macro token substitution
            const char *p = line;
            while (p < line + len) {
                if (isalpha((unsigned char)*p) || *p == '_') {
                    const char *s = p;
                    while (p < line + len && (isalnum((unsigned char)*p) || *p == '_')) p++;
                    int sub = 0;
                    for (int i = 0; i < nmacro; i++)
                        if ((size_t)(p - s) == strlen(macros[i].name) &&
                            !strncmp(s, macros[i].name, (size_t)(p - s))) {
                            str_str(&out, macros[i].val), sub = 1;
                            break;
                        }
                    if (!sub) str_add(&out, s, (size_t)(p - s));
                } else {
                    str_ch(&out, *p++);
                }
            }
            str_ch(&out, '\n');
        }
        if (!eol) break;
        line = eol + 1;
    }
    for (int i = 0; i < nmacro; i++) free(macros[i].name), free(macros[i].val);
    free(clean.s);
    return out.s ? out.s : xstrdup("");
}

// ---- tokens ----------------------------------------------------------------
enum { TK_END, TK_ID, TK_NUM, TK_PUNCT };
typedef struct {
    int kind;
    char text[80];
} Tok;

typedef struct {
    Tok *v;
    int n, cap, i;
} Toks;

static void toks_init(Toks *tk, const char *s) {
    tk->cap = 1024, tk->n = 0;
    tk->v = xmalloc(tk->cap * sizeof *tk->v);
    const char *p = s;
    while (*p) {
        if (isspace((unsigned char)*p)) { p++; continue; }
        Tok t = {0};
        if (isalpha((unsigned char)*p) || *p == '_') {
            int n = 0;
            while (isalnum((unsigned char)*p) || *p == '_') {
                if (n < 79) t.text[n++] = *p;
                p++;
            }
            t.kind = TK_ID;
        } else if (isdigit((unsigned char)*p) || (*p == '.' && isdigit((unsigned char)p[1]))) {
            int n = 0;
            while (isdigit((unsigned char)*p)) {
                if (n < 79) t.text[n++] = *p;
                p++;
            }
            if (*p == '.') {
                if (n < 79) t.text[n++] = *p++;
                while (isdigit((unsigned char)*p)) {
                    if (n < 79) t.text[n++] = *p;
                    p++;
                }
            }
            if (*p == 'e' || *p == 'E') {
                const char *q = p + 1;
                if (*q == '+' || *q == '-') q++;
                if (isdigit((unsigned char)*q)) {
                    p = q;
                    while (isdigit((unsigned char)*p)) {
                        if (n < 79) t.text[n++] = *p;
                        p++;
                    }
                }
            }
            t.kind = TK_NUM;
        } else {
            static const char *two[] = {"<<", ">>", "<=", ">=", "==", "!=", "&&", "||", "++", "--", "+=",
                                        "-=", "*=", "/=", 0};
            const char *m = 0;
            for (int i = 0; two[i]; i++)
                if (!strncmp(p, two[i], 2)) m = two[i];
            if (m) {
                strcpy(t.text, m), p += 2;
            } else {
                t.text[0] = *p++, t.text[1] = 0;
            }
            t.kind = TK_PUNCT;
        }
        if (tk->n == tk->cap) {
            tk->cap *= 2;
            tk->v = realloc(tk->v, tk->cap * sizeof *tk->v);
        }
        tk->v[tk->n++] = t;
    }
    tk->v[tk->n++] = (Tok){TK_END, ""};
    tk->i = 0;
}
static Tok *tk_peek(Toks *tk) { return &tk->v[tk->i]; }
static Tok *tk_next(Toks *tk) { return &tk->v[tk->i++]; }
static int tk_is(Tok *t, const char *s) { return t->kind == TK_PUNCT && !strcmp(t->text, s); }
static int tk_id(Tok *t, const char *s) { return t->kind == TK_ID && !strcmp(t->text, s); }

// ---- AST --------------------------------------------------------------------
enum {
    E_NUM, E_ID, E_CALL, E_BIN, E_UN, E_POST, E_TERN, E_SWIZ, E_ASSIGN,
    S_BLOCK, S_IF, S_FOR, S_RETURN, S_DECL, S_EXPR, S_BREAK, S_CONTINUE, S_EMPTY
};

typedef struct Expr Expr;
struct Expr {
    int kind;
    char *text;   // number text, identifier, operator
    char *swiz;   // swizzle
    Expr *a, *b, *c;
    struct Expr **args;
    int nargs;
};
typedef struct Stmt Stmt;
struct Stmt {
    int kind;
    Expr *e;
    // a/b/body carry per-kind meaning (S_IF: a=else; S_FOR: a=init, b=increment;
    // S_DECL: b=next comma declarator). `next` is the block statement chain only —
    // kept separate so the chain never collides with an if's else or a for's init.
    Stmt *a, *b, *body, *next;
    char *name, *type;
};
typedef struct {
    char *ret, *name;
    char *ptypes[8], *pnames[8];
    int np;
    char samp[8][80];  // sampler uniforms referenced by the body, in order
    int nsamp;
    Stmt *body;
} Func;

typedef struct {
    int fail;
    char err[256];
    const char *where;
} Parse;

typedef struct {
    char *name, *type;
    Expr *e;
} GConst;

static void p_fail(Parse *p, const char *fmt, ...) {
    if (p->fail) return;
    p->fail = 1;
    va_list a;
    va_start(a, fmt);
    vsnprintf(p->err, sizeof p->err, fmt, a);
    va_end(a);
}

static int type_from_name(const char *n) {
    if (!strcmp(n, "float")) return TY_FLOAT;
    if (!strcmp(n, "void")) return TY_VOID;
    if (!strcmp(n, "mat2")) return TY_MAT2;
    if (!strcmp(n, "mat3")) return TY_MAT3;
    if (!strcmp(n, "mat4")) return TY_MAT4;
    if (!strcmp(n, "vec2")) return TY_VEC2;
    if (!strcmp(n, "vec3")) return TY_VEC3;
    if (!strcmp(n, "vec4")) return TY_VEC4;
    if (!strcmp(n, "int")) return TY_INT;
    if (!strcmp(n, "bool")) return TY_BOOL;
    if (!strcmp(n, "mat4")) return TY_MAT4;
    if (!strcmp(n, "sampler2D")) return TY_SAMP;
    return -1;
}
static const char *msl_type(int ty) {
    switch (ty) {
    case TY_FLOAT: return "float";
    case TY_VEC2: return "float2";
    case TY_VEC3: return "float3";
    case TY_VEC4: return "float4";
    case TY_INT: return "int";
    case TY_BOOL: return "bool";
    case TY_MAT2: return "float2x2";
    case TY_MAT3: return "float3x3";
    case TY_MAT4: return "float4x4";
    case TY_SAMP: return "texture2d<float>";
    case TY_VOID: return "void";
    }
    return "?";
}

// MSL struct layout for a uniform, verified at runtime (qwen-subq/runtime_layout.m): each member
// takes the MSL size, aligned to the MSL alignment, so the blob offsets equal the UV/UF struct
// offsetof. float 4/4, vec2 8/8, vec3 16/16, vec4 16/16, int 4/4, bool 1/1, mat2 16/8,
// mat3 48/16, mat4 64/16. (float3 is 16 B in MSL, not 12; int/bool are not 16.)
static void uniform_layout(int ty, int *sz, int *al) {
    switch (ty) {
    case TY_FLOAT: *sz = 4;  *al = 4;  break;
    case TY_VEC2:  *sz = 8;  *al = 8;  break;
    case TY_VEC3:  *sz = 16; *al = 16; break;
    case TY_VEC4:  *sz = 16; *al = 16; break;
    case TY_INT:   *sz = 4;  *al = 4;  break;
    case TY_BOOL:  *sz = 1;  *al = 1;  break;
    case TY_MAT2:  *sz = 16; *al = 8;  break;
    case TY_MAT3:  *sz = 48; *al = 16; break;
    case TY_MAT4:  *sz = 64; *al = 16; break;
    default:       *sz = 16; *al = 16; break;  // sampler (never in blob) / void / unknown
    }
}

static Expr *parse_expr(Parse *p, Toks *tk);
static Stmt *parse_stmt(Parse *p, Toks *tk);

static Expr *expr_new(int kind) {
    Expr *e = xmalloc(sizeof *e);
    e->kind = kind;
    return e;
}

static Expr *parse_primary_base(Parse *p, Toks *tk);

// swizzles chain and apply to call results too: f(...).xy
static Expr *parse_primary(Parse *p, Toks *tk) {
    Expr *e = parse_primary_base(p, tk);
    while (tk_is(tk_peek(tk), ".")) {
        tk_next(tk);
        Tok *sw = tk_peek(tk);
        if (sw->kind != TK_ID) {
            p_fail(p, "expected swizzle");
            break;
        }
        Expr *s = expr_new(E_SWIZ);
        s->a = e;
        s->swiz = xstrdup(tk_next(tk)->text);
        e = s;
    }
    return e;
}

static Expr *parse_primary_base(Parse *p, Toks *tk) {
    Tok *t = tk_peek(tk);
    if (t->kind == TK_NUM) {
        Expr *e = expr_new(E_NUM);
        e->text = xstrdup(tk_next(tk)->text);
        return e;
    }
    if (tk_is(t, "(")) {
        tk_next(tk);
        Expr *e = parse_expr(p, tk);
        if (!tk_is(tk_peek(tk), ")")) p_fail(p, "expected )");
        else tk_next(tk);
        return e;
    }
    if (t->kind == TK_ID) {
        char *name = xstrdup(tk_next(tk)->text);
        if (tk_is(tk_peek(tk), "(")) {
            tk_next(tk);
            Expr *e = expr_new(E_CALL);
            e->text = name;
            while (!tk_is(tk_peek(tk), ")")) {
                if (e->nargs == 8) p_fail(p, "too many call args");
                e->args = realloc(e->args, (e->nargs + 1) * sizeof *e->args);
                e->args[e->nargs++] = parse_expr(p, tk);
                if (tk_is(tk_peek(tk), ",")) tk_next(tk);
                else break;
            }
            if (!tk_is(tk_peek(tk), ")")) p_fail(p, "expected ) after call");
            else tk_next(tk);
            return e;
        }
        // gl_TexCoord[i]: the index is part of the built-in's name, not an array subscript
        if (tk_is(tk_peek(tk), "[")) {
            tk_next(tk);
            Tok *ix = tk_peek(tk);
            char full[80];
            if (ix->kind == TK_NUM && ix->text[0] >= '0' && ix->text[0] <= '3' && !ix->text[1] &&
                !strncmp(name, "gl_TexCoord", 12)) {
                snprintf(full, sizeof full, "%s[%c]", name, ix->text[0]);
                tk_next(tk);
                if (!tk_is(tk_peek(tk), "]")) p_fail(p, "expected ]");
                else tk_next(tk);
                free(name), name = xstrdup(full);
            } else {
                p_fail(p, "unsupported subscript on %s", name);
                return expr_new(E_NUM);
            }
        }
        if (tk_is(tk_peek(tk), ".")) {
            tk_next(tk);
            Tok *sw = tk_peek(tk);
            if (sw->kind != TK_ID) p_fail(p, "expected swizzle");
            Expr *e = expr_new(E_SWIZ);
            e->a = expr_new(E_ID), e->a->text = name;
            e->swiz = xstrdup(tk_next(tk)->text);
            return e;
        }
        Expr *e = expr_new(E_ID);
        e->text = name;
        return e;
    }
    p_fail(p, "unexpected token '%s'", t->text);
    return expr_new(E_NUM);
}

static Expr *parse_postfix(Parse *p, Toks *tk) {
    Expr *e = parse_primary(p, tk);
    while (tk_is(tk_peek(tk), "++") || tk_is(tk_peek(tk), "--")) {
        if (e->kind != E_ID && e->kind != E_SWIZ) {
            p_fail(p, "bad increment target");
            break;
        }
        Expr *s = expr_new(E_POST);
        s->text = xstrdup(tk_next(tk)->text);
        s->a = e;
        e = s;
    }
    return e;
}

static Expr *parse_unary(Parse *p, Toks *tk) {
    Tok *t = tk_peek(tk);
    if (tk_is(t, "!") || tk_is(t, "-") || tk_is(t, "+") || tk_is(t, "~") ||
        tk_is(t, "++") || tk_is(t, "--")) {
        tk_next(tk);
        Expr *e = expr_new(E_UN);
        e->text = xstrdup(t->text);
        e->a = parse_unary(p, tk);
        if (tk_is(t, "++") || tk_is(t, "--")) {
            if (e->a->kind != E_ID && e->a->kind != E_SWIZ) p_fail(p, "bad increment target");
        }
        return e;
    }
    return parse_postfix(p, tk);
}

#define BIN_LEVEL(fn, next, pred)                                            \
    static Expr *fn(Parse *p, Toks *tk) {                                     \
        Expr *a = next(p, tk);                                                \
        while (pred(tk_peek(tk))) {                                           \
            Expr *e = expr_new(E_BIN);                                        \
            e->text = xstrdup(tk_next(tk)->text);                             \
            e->a = a;                                                         \
            e->b = next(p, tk);                                               \
            a = e;                                                            \
        }                                                                     \
        return a;                                                             \
    }

#define P_MUL(t) (tk_is(t, "*") || tk_is(t, "/"))
#define P_ADD(t) (tk_is(t, "+") || tk_is(t, "-"))
#define P_REL(t) (tk_is(t, "<") || tk_is(t, ">") || tk_is(t, "<=") || tk_is(t, ">="))
#define P_EQ(t) (tk_is(t, "==") || tk_is(t, "!="))
#define P_AND(t) tk_is(t, "&&")
#define P_OR(t) tk_is(t, "||")

BIN_LEVEL(parse_mul, parse_unary, P_MUL)
BIN_LEVEL(parse_add, parse_mul, P_ADD)
BIN_LEVEL(parse_rel, parse_add, P_REL)
BIN_LEVEL(parse_eq, parse_rel, P_EQ)
BIN_LEVEL(parse_and, parse_eq, P_AND)
BIN_LEVEL(parse_or, parse_and, P_OR)

#undef BIN_LEVEL
#undef P_MUL
#undef P_ADD
#undef P_REL
#undef P_EQ
#undef P_AND
#undef P_OR

static Expr *parse_ternary(Parse *p, Toks *tk) {
    Expr *a = parse_or(p, tk);
    if (tk_is(tk_peek(tk), "?")) {
        tk_next(tk);
        Expr *e = expr_new(E_TERN);
        e->a = a;
        e->b = parse_ternary(p, tk);
        if (tk_is(tk_peek(tk), ":")) tk_next(tk);
        e->c = parse_ternary(p, tk);
        return e;
    }
    return a;
}

static Expr *parse_assign(Parse *p, Toks *tk) {
    static const char *ops[] = {"=", "+=", "-=", "*=", "/=", 0};
    Expr *a = parse_ternary(p, tk);
    Tok *t = tk_peek(tk);
    for (int i = 0; ops[i]; i++)
        if (tk_is(t, ops[i])) {
            // assignment target must be an identifier or a swizzle of one
            if (a->kind != E_ID && a->kind != E_SWIZ) p_fail(p, "bad assignment target");
            tk_next(tk);
            Expr *e = expr_new(E_ASSIGN);
            e->text = xstrdup(ops[i]);
            e->a = a;
            e->b = parse_assign(p, tk);
            return e;
        }
    return a;
}

static Expr *parse_expr(Parse *p, Toks *tk) { return parse_assign(p, tk); }

static Stmt *stmt_new(int kind) {
    Stmt *s = xmalloc(sizeof *s);
    s->kind = kind;
    return s;
}

static Stmt *parse_stmt(Parse *p, Toks *tk) {
    Tok *t = tk_peek(tk);
    if (tk_is(t, "{")) {
        tk_next(tk);
        Stmt *s = stmt_new(S_BLOCK);
        while (!tk_is(tk_peek(tk), "}") && !p->fail) {
            Stmt *st = parse_stmt(p, tk);
            if (s->body) {
                Stmt *b = s->body;
                while (b->next) b = b->next;
                b->next = st;
            } else {
                s->body = st;
            }
        }
        if (!tk_is(tk_peek(tk), "}")) p_fail(p, "expected }");
        else tk_next(tk);
        return s;
    }
    if (tk_is(t, ";")) {
        tk_next(tk);
        return stmt_new(S_EMPTY);
    }
    if (tk_id(t, "if")) {
        tk_next(tk);
        Stmt *s = stmt_new(S_IF);
        if (tk_is(tk_peek(tk), "(")) tk_next(tk);
        s->e = parse_expr(p, tk);
        if (tk_is(tk_peek(tk), ")")) tk_next(tk);
        s->body = parse_stmt(p, tk);
        if (tk_id(tk_peek(tk), "else")) {
            tk_next(tk);
            s->a = parse_stmt(p, tk);
        }
        return s;
    }
    if (tk_id(t, "for")) {
        tk_next(tk);
        Stmt *s = stmt_new(S_FOR);
        if (tk_is(tk_peek(tk), "(")) tk_next(tk);
        // init: declaration or expression statement
        if (tk_peek(tk)->kind == TK_ID && type_from_name(tk_peek(tk)->text) >= 0) {
            Stmt *d = stmt_new(S_DECL);
            d->type = xstrdup(tk_next(tk)->text);
            d->name = xstrdup(tk_next(tk)->text);
            if (tk_is(tk_peek(tk), "=")) {
                tk_next(tk);
                d->e = parse_expr(p, tk);
            }
            if (tk_is(tk_peek(tk), ";")) tk_next(tk);
            s->a = d;
        } else {
            Stmt *e = stmt_new(S_EXPR);
            e->e = parse_expr(p, tk);
            if (tk_is(tk_peek(tk), ";")) tk_next(tk);
            s->a = e;
        }
        if (!tk_is(tk_peek(tk), ";")) s->e = parse_expr(p, tk);  // condition
        if (tk_is(tk_peek(tk), ";")) tk_next(tk);
        if (!tk_is(tk_peek(tk), ")")) {  // increment
            Stmt *in = stmt_new(S_EXPR);
            in->e = parse_expr(p, tk);
            s->b = in;
        }
        if (tk_is(tk_peek(tk), ")")) tk_next(tk);
        s->body = parse_stmt(p, tk);
        return s;
    }
    if (tk_id(t, "return")) {
        tk_next(tk);
        Stmt *s = stmt_new(S_RETURN);
        if (!tk_is(tk_peek(tk), ";")) s->e = parse_expr(p, tk);
        if (tk_is(tk_peek(tk), ";")) tk_next(tk);
        return s;
    }
    if (tk_id(t, "break") || tk_id(t, "continue")) {
        int is_continue = tk_id(t, "continue");
        tk_next(tk);
        if (tk_is(tk_peek(tk), ";")) tk_next(tk);
        Stmt *s = stmt_new(is_continue ? S_CONTINUE : S_BREAK);
        return s;
    }
    if (t->kind == TK_ID && (tk_id(t, "const") || tk_id(t, "uniform") || tk_id(t, "varying") ||
                             tk_id(t, "attribute"))) {
        while (tk_peek(tk)->kind == TK_ID &&
               (tk_id(tk_peek(tk), "const") || tk_id(tk_peek(tk), "uniform") ||
                tk_id(tk_peek(tk), "varying") || tk_id(tk_peek(tk), "attribute")))
            tk_next(tk);
        t = tk_peek(tk);
    }
    if (t->kind == TK_ID && type_from_name(t->text) >= 0) {
        Stmt *s = stmt_new(S_DECL);
        s->type = xstrdup(tk_next(tk)->text);
        s->name = xstrdup(tk_next(tk)->text);
        Stmt *cur = s;
        for (;;) {  // float c = cos(a), s = sin(a);
            if (tk_is(tk_peek(tk), "=")) {
                tk_next(tk);
                cur->e = parse_expr(p, tk);
            }
            if (tk_is(tk_peek(tk), ",")) {
                tk_next(tk);
                Stmt *d = stmt_new(S_DECL);
                d->type = xstrdup(cur->type);
                d->name = xstrdup(tk_next(tk)->text);
                cur->b = d;
                cur = d;
                continue;
            }
            break;
        }
        if (tk_is(tk_peek(tk), ";")) tk_next(tk);
        return s;
    }
    Stmt *s = stmt_new(S_EXPR);
    s->e = parse_expr(p, tk);
    if (tk_is(tk_peek(tk), ";")) tk_next(tk);
    return s;
}

typedef struct {
    Func *f;
    int n;
    GConst consts[32];
    int nconst;
} Funcs;

static void walk_samp(Expr *x, GlUniform *un, int nun, Func *f) {
    if (!x) return;
    if (x->kind == E_ID)
        for (int i = 0; i < nun; i++)
            if (un[i].type == TY_SAMP && !strcmp(un[i].name, x->text)) {
                for (int k = 0; k < f->nsamp; k++)
                    if (!strcmp(f->samp[k], x->text)) return;
                if (f->nsamp < 8) snprintf(f->samp[f->nsamp++], 80, "%s", x->text);
                return;
            }
    walk_samp(x->a, un, nun, f);
    walk_samp(x->b, un, nun, f);
    walk_samp(x->c, un, nun, f);
    for (int i = 0; i < x->nargs; i++) walk_samp(x->args[i], un, nun, f);
}

static void add_samp(Func *f, const char *name) {
    for (int k = 0; k < f->nsamp; k++)
        if (!strcmp(f->samp[k], name)) return;
    if (f->nsamp < 8) snprintf(f->samp[f->nsamp++], 80, "%s", name);
}

static void pass_calls(Expr *x, Func *list, int n, Func *caller) {
    if (!x) return;
    if (x->kind == E_CALL)
        for (int i = 0; i < n; i++)
            if (!strcmp(list[i].name, x->text)) {
                for (int k = 0; k < list[i].nsamp; k++) add_samp(caller, list[i].samp[k]);
                break;
            }
    pass_calls(x->a, list, n, caller);
    pass_calls(x->b, list, n, caller);
    pass_calls(x->c, list, n, caller);
    for (int i = 0; i < x->nargs; i++) pass_calls(x->args[i], list, n, caller);
}

static void pass_stmt_calls(Stmt *s, Func *list, int n, Func *caller) {
    for (; s; s = s->next) {
        switch (s->kind) {
        case S_BLOCK: pass_stmt_calls(s->body, list, n, caller); break;
        case S_IF: pass_calls(s->e, list, n, caller), pass_stmt_calls(s->body, list, n, caller),
                   pass_stmt_calls(s->a, list, n, caller); break;
        case S_FOR: pass_stmt_calls(s->a, list, n, caller), pass_calls(s->e, list, n, caller),
                    pass_stmt_calls(s->b, list, n, caller), pass_stmt_calls(s->body, list, n, caller); break;
        default: pass_calls(s->e, list, n, caller); break;
        }
    }
}

static void pass_samps(Func *list, int n) {
    for (int i = 0; i < n; i++)
        for (Stmt *st = list[i].body; st; st = st->a) pass_stmt_calls(st, list, n, &list[i]);
}

static void walk_stmt_samp(Stmt *s, GlUniform *un, int nun, Func *f) {
    for (; s; s = s->next) {
        switch (s->kind) {
        case S_BLOCK: walk_stmt_samp(s->body, un, nun, f); break;
        case S_IF: walk_samp(s->e, un, nun, f), walk_stmt_samp(s->body, un, nun, f), walk_stmt_samp(s->a, un, nun, f); break;
        case S_FOR: walk_stmt_samp(s->a, un, nun, f), walk_samp(s->e, un, nun, f),
                    walk_stmt_samp(s->b, un, nun, f), walk_stmt_samp(s->body, un, nun, f); break;
        default: walk_samp(s->e, un, nun, f); break;
        }
    }
}

static Funcs parse_program(Parse *p, Toks *tk) {
    Funcs fs = {0};
    fs.f = xmalloc(64 * sizeof *fs.f);
    while (tk_peek(tk)->kind != TK_END && !p->fail) {
        int is_const = 0;
        while (tk_peek(tk)->kind == TK_ID &&
               (tk_id(tk_peek(tk), "uniform") || tk_id(tk_peek(tk), "varying") ||
                tk_id(tk_peek(tk), "const") || tk_id(tk_peek(tk), "attribute"))) {
            is_const |= tk_id(tk_peek(tk), "const");
            tk_next(tk);
        }
        Tok *t = tk_peek(tk);
        if (t->kind != TK_ID || type_from_name(t->text) < 0) {
            p_fail(p, "unexpected '%s' at top level", t->text);
            break;
        }
        char *rtype = xstrdup(t->text);
        tk_next(tk);
        char *tname = xstrdup(tk_next(tk)->text);
        if (tk_is(tk_peek(tk), "(")) {
            if (fs.n == 64) p_fail(p, "too many functions");
            Func *f = &fs.f[fs.n++];
            f->name = tname;
            f->ret = xstrdup(msl_type(type_from_name(rtype)));
            tk_next(tk);
            while (!tk_is(tk_peek(tk), ")") && f->np < 8) {
                if (tk_peek(tk)->kind != TK_ID || type_from_name(tk_peek(tk)->text) < 0)
                    p_fail(p, "bad parameter type %s", tk_peek(tk)->text);
                f->ptypes[f->np] = xstrdup(tk_next(tk)->text);
                f->pnames[f->np++] = xstrdup(tk_next(tk)->text);
                if (tk_is(tk_peek(tk), ",")) tk_next(tk);
            }
            if (tk_is(tk_peek(tk), ")")) tk_next(tk);
            if (tk_is(tk_peek(tk), "{")) f->body = parse_stmt(p, tk);
            continue;
        }
        // declaration(s): global consts keep their initializer, others are skipped
        for (;;) {
            if (is_const && fs.nconst < 32) {
                fs.consts[fs.nconst++] = (GConst){xstrdup(tname), xstrdup(rtype), NULL};
                if (tk_is(tk_peek(tk), "=")) {
                    tk_next(tk);
                    fs.consts[fs.nconst - 1].e = parse_expr(p, tk);
                }
                if (tk_is(tk_peek(tk), ";")) tk_next(tk);
                tname = NULL, rtype = NULL;
                break;
            }
            while (tk_peek(tk)->kind == TK_ID) tk_next(tk);
            if (tk_is(tk_peek(tk), ",")) {
                tk_next(tk);
                continue;
            }
            break;
        }
        if (!is_const) {
            if (tk_is(tk_peek(tk), "=")) {
                tk_next(tk);
                parse_expr(p, tk);
            }
            if (tk_is(tk_peek(tk), ";")) tk_next(tk);
        }
        free(tname), free(rtype);
    }
    return fs;
}

// ---- emission -----------------------------------------------------------------
// Local/parameter name scopes. GLSL resolves a name to the innermost declaration, so a local or
// parameter shadows a same-named uniform/varying; the emitter must check the scope stack BEFORE
// the uniform/varying tables or `float time` (local) silently reads `uniform float time`.
typedef struct Scope {
    char **names;
    int n, cap;
    struct Scope *parent;
} Scope;

static Scope *scope_push(Scope *parent) {
    Scope *s = xmalloc(sizeof *s);
    s->parent = parent;
    return s;
}
static void scope_add(Scope *s, const char *name) {
    if (!s) return;
    if (s->n == s->cap) {
        s->cap = s->cap ? s->cap * 2 : 8;
        s->names = realloc(s->names, (size_t)s->cap * sizeof *s->names);
    }
    s->names[s->n++] = xstrdup(name);
}
static int scope_find(Scope *s, const char *name) {
    for (; s; s = s->parent)
        for (int i = 0; i < s->n; i++)
            if (!strcmp(s->names[i], name)) return 1;
    return 0;
}
static Scope *scope_pop(Scope *s) {  // free one scope, return its parent
    if (!s) return NULL;
    Scope *p = s->parent;
    for (int i = 0; i < s->n; i++) free(s->names[i]);
    free(s->names);
    free(s);
    return p;
}

typedef struct {
    int vert;  // 1 vertex, 2 fragment
    Parse *p;
    // name resolution tables
    GlUniform *un;
    int nun;
    GlVary *vy;
    int nv;
    Funcs fs;
    Scope *scope;  // innermost local/parameter scope during emission (NULL at global scope)
} Emit;

static GlUniform *un_find(Emit *e, const char *n) {
    for (int i = 0; i < e->nun; i++)
        if (!strcmp(e->un[i].name, n)) return &e->un[i];
    return NULL;
}
static GlVary *vy_find(Emit *e, const char *n) {
    for (int i = 0; i < e->nv; i++)
        if (!strcmp(e->vy[i].name, n)) return &e->vy[i];
    return NULL;
}

// gl_TexCoord[i] and the color built-ins map to fixed user indices; custom varyings follow.
static int builtin_vary_user(const char *name, int *is_texcoord) {
    if (!strncmp(name, "gl_TexCoord[", 12) && name[12] >= '0' && name[12] <= '3' && name[13] == ']') {
        *is_texcoord = 1;
        return name[12] - '0';
    }
    *is_texcoord = 0;
    if (!strcmp(name, "gl_FrontColor") || !strcmp(name, "gl_Color")) return 4;
    return -1;
}
static int is_user_func(Emit *e, const char *n) {
    for (int i = 0; i < e->fs.n; i++)
        if (!strcmp(e->fs.f[i].name, n) && strcmp(n, "main")) return 1;
    return 0;
}
static Func *func_find(Emit *e, const char *n) {
    for (int i = 0; i < e->fs.n; i++)
        if (!strcmp(e->fs.f[i].name, n) && strcmp(n, "main")) return &e->fs.f[i];
    return NULL;
}
static int samp_slot(Emit *e, const char *n) {
    GlUniform *u = un_find(e, n);
    return u ? u->slot : 0;
}

static void emit_expr(Emit *e, Expr *x, Str *o);

static void emit_target(Emit *e, Expr *x, Str *o) {
    if (x->kind == E_SWIZ) {
        emit_target(e, x->a, o);
        str_fmt(o, ".%s", x->swiz);
        return;
    }
    emit_expr(e, x, o);
}

static void emit_num(const char *text, Str *o) {
    char buf[96];
    int n = 0, has = 0;
    const char *p = text;
    if (*p == '.') buf[n++] = '0';
    while (*p && n < 90) buf[n++] = *p++;
    for (int i = 0; i < n; i++)
        if (buf[i] == '.' || buf[i] == 'e' || buf[i] == 'E') has = 1;
    if (has && buf[n - 1] == '.') buf[n++] = '0';
    buf[n] = 0;
    if (has) str_fmt(o, "%sf", buf);
    else str_str(o, buf);
}

static void emit_expr(Emit *e, Expr *x, Str *o) {
    switch (x->kind) {
    case E_NUM:
        emit_num(x->text, o);
        return;
    case E_ID: {
        if (!strcmp(x->text, "true") || !strcmp(x->text, "false")) {
            str_str(o, x->text);
            return;
        }
        if (!strcmp(x->text, "gl_Vertex")) { str_str(o, "in.pos"); return; }
        if (!strcmp(x->text, "gl_Position") && e->vert == 1) { str_str(o, "nf_out.pos"); return; }
        if (!strcmp(x->text, "gl_Color")) { str_str(o, e->vert == 1 ? "in.col" : "in.vcol"); return; }
        if (!strcmp(x->text, "gl_MultiTexCoord0")) { str_str(o, "in.uv0"); return; }
        if (!strcmp(x->text, "gl_MultiTexCoord1")) { str_str(o, "in.uv1"); return; }
        if (!strcmp(x->text, "gl_ProjectionMatrix")) { str_str(o, "U.u_proj"); return; }
        if (!strcmp(x->text, "gl_ModelViewMatrix")) { str_str(o, "U.u_mv"); return; }
        // gl_ModelViewProjectionMatrix = projection * modelview (vertex-only; in a fragment stage
        // U.u_proj/u_mv do not exist, so MSL fails the link loudly, matching GLSL).
        if (!strcmp(x->text, "gl_ModelViewProjectionMatrix")) { str_str(o, "(U.u_proj * U.u_mv)"); return; }
        if (!strcmp(x->text, "gl_FragColor")) { str_str(o, "nf_out.color"); return; }
        int is_tc = 0;
        int u = builtin_vary_user(x->text, &is_tc);
        if (is_tc) {
            str_fmt(o, e->vert == 1 ? "nf_out.vtex_%d" : "in.vtex_%d", u);
            return;
        }
        if (u >= 0) {  // gl_FrontColor: written in vertex, read as gl_Color in fragment
            str_str(o, e->vert == 1 ? "nf_out.vcol" : "in.vcol");
            return;
        }
        // A local/parameter shadows a same-named uniform/varying: check the scope stack first.
        if (scope_find(e->scope, x->text)) { str_str(o, x->text); return; }
        GlUniform *un = un_find(e, x->text);
        if (un) {
            if (un->type == TY_SAMP) str_fmt(o, "st_%d", un->slot);
            else str_fmt(o, "U.u%d", un->loc);
            return;
        }
        GlVary *vy = vy_find(e, x->text);
        if (vy) {
            str_fmt(o, e->vert == 1 ? "nf_out.%s" : "in.%s", vy->name);
            return;
        }
        if (is_user_func(e, x->text)) {
            str_fmt(o, "nf_%s", x->text);
            return;
        }
        str_str(o, x->text);  // locals, parameters, constants
        return;
    }
    case E_SWIZ:
        emit_expr(e, x->a, o);
        str_fmt(o, ".%s", x->swiz);
        return;
    case E_UN:
        str_fmt(o, "(%s", x->text);
        emit_expr(e, x->a, o);
        str_ch(o, ')');
        return;
    case E_POST:
        str_ch(o, '(');
        emit_target(e, x->a, o);
        str_fmt(o, "%s)", x->text);
        return;
    case E_BIN:
        str_ch(o, '(');
        emit_expr(e, x->a, o);
        str_fmt(o, " %s ", x->text);
        emit_expr(e, x->b, o);
        str_ch(o, ')');
        return;
    case E_TERN:
        str_ch(o, '(');
        emit_expr(e, x->a, o);
        str_str(o, " ? ");
        emit_expr(e, x->b, o);
        str_str(o, " : ");
        emit_expr(e, x->c, o);
        str_ch(o, ')');
        return;
    case E_ASSIGN:
        emit_target(e, x->a, o);
        str_fmt(o, " %s ", x->text);
        emit_expr(e, x->b, o);
        return;
    case E_CALL: {
        if (!strcmp(x->text, "texture2D")) {
            GlUniform *un = un_find(e, x->args[0]->kind == E_ID ? x->args[0]->text : "");
            if (!un || un->type != TY_SAMP) {
                p_fail(e->p, "texture2D on non-sampler");
                return;
            }
            // Only the 2-arg form maps. The 3-arg GLSL form texture2D(s, uv, bias) adds `bias` to
            // the computed LOD; MSL exposes LOD bias as sampler state / lod_options, and the
            // per-call sample(s, uv, float) overload is not a verified GLSL-bias equivalent, so
            // passing it through could compile to the wrong LOD. Fail loudly rather than silently
            // drop the bias (the old behaviour) or emit unverified semantics. Also guards <2 args.
            if (x->nargs != 2) {
                p_fail(e->p, "texture2D with %d args: only texture2D(sampler, coord) is supported "
                             "(bias form unsupported)", x->nargs);
                return;
            }
            str_fmt(o, "st_%d.sample(sm_%d, (", un->slot, un->slot);
            emit_expr(e, x->args[1], o);
            str_str(o, ").xy)");
            return;
        }
        int ty = type_from_name(x->text);
        if (ty >= 0 && ty != TY_SAMP) {
            str_fmt(o, "%s(", msl_type(ty));
            for (int i = 0; i < x->nargs; i++) {
                if (i) str_str(o, ", ");
                // int literals inside float constructors become floats (MSL: no implicit conversion)
                if (ty != TY_INT && ty != TY_BOOL && x->args[i]->kind == E_NUM &&
                    !strpbrk(x->args[i]->text, ".eE"))
                    str_fmt(o, "%s.0f", x->args[i]->text);
                else
                    emit_expr(e, x->args[i], o);
            }
            str_ch(o, ')');
            return;
        }
        if (!strcmp(x->text, "mod") && x->nargs == 2) {  // GLSL mod keeps the sign of the divisor
            str_ch(o, '(');
            emit_expr(e, x->args[0], o);
            str_str(o, ") - (");
            emit_expr(e, x->args[1], o);
            str_str(o, ") * floor((");
            emit_expr(e, x->args[0], o);
            str_str(o, ") / (");
            emit_expr(e, x->args[1], o);
            str_str(o, "))");
            return;
        }
        Func *cf = func_find(e, x->text);
        if (cf) str_fmt(o, "nf_%s", x->text);
        else if (!strcmp(x->text, "atan") && x->nargs == 2) str_str(o, "atan2");
        else str_str(o, x->text);  // MSL built-ins share GLSL names
        str_ch(o, '(');
        for (int i = 0; i < x->nargs; i++) {
            if (i) str_str(o, ", ");
            emit_expr(e, x->args[i], o);
            // a uniform is a float4 slot; narrow it to the parameter's width (MSL: no implicit
            // conversion). A local/parameter shadowing the uniform name is not a uniform slot.
            if (cf && i < cf->np && x->args[i]->kind == E_ID) {
                GlUniform *un = scope_find(e->scope, x->args[i]->text)
                                   ? NULL
                                   : un_find(e, x->args[i]->text);
                int pt = type_from_name(cf->ptypes[i]);
                if (un && un->type != TY_SAMP) {
                    int uw = un->type == TY_FLOAT ? 1 : un->type == TY_VEC2 ? 2 : un->type == TY_VEC3 ? 3 : 4;
                    int pw = pt == TY_FLOAT ? 1 : pt == TY_VEC2 ? 2 : pt == TY_VEC3 ? 3 : 4;
                    if (pw < uw) str_fmt(o, ".%.*s", pw, "xyzw");
                }
            }
        }
        if (cf) {
            for (int k = 0; k < cf->nsamp; k++)
                str_fmt(o, ", st_%d, sm_%d", samp_slot(e, cf->samp[k]), samp_slot(e, cf->samp[k]));
            str_str(o, ", U");  // the uniform struct threads through
        }
        str_ch(o, ')');
        return;
    }
    }
}

static void emit_stmt(Emit *e, Stmt *s, Str *o) {
    switch (s->kind) {
    case S_EMPTY:
        return;
    case S_BLOCK: {
        Scope *saved = e->scope;
        e->scope = scope_push(saved);
        str_str(o, "{\n");
        for (Stmt *b = s->body; b && !e->p->fail; b = b->next) emit_stmt(e, b, o);
        str_str(o, "}\n");
        e->scope = scope_pop(e->scope);
        return;
    }
    case S_IF:
        str_str(o, "if (");
        emit_expr(e, s->e, o);
        str_str(o, ") ");
        emit_stmt(e, s->body, o);
        if (s->a) {
            str_str(o, " else ");
            emit_stmt(e, s->a, o);
        }
        return;
    case S_FOR: {
        Scope *saved = e->scope;
        e->scope = scope_push(saved);  // the init declarator is scoped to the loop
        str_str(o, "for (");
        if (s->a->kind == S_DECL) {
            str_fmt(o, "%s %s", msl_type(type_from_name(s->a->type)), s->a->name);
            if (s->a->e) {
                str_str(o, " = ");
                emit_expr(e, s->a->e, o);
            }
            scope_add(e->scope, s->a->name);
        } else if (s->a->e) {
            emit_expr(e, s->a->e, o);
        }
        str_str(o, "; ");
        if (s->e) emit_expr(e, s->e, o);
        str_str(o, "; ");
        if (s->b && s->b->e) emit_expr(e, s->b->e, o);
        str_str(o, ") ");
        emit_stmt(e, s->body, o);
        e->scope = scope_pop(e->scope);
        return;
    }
    case S_RETURN:
        str_str(o, "return");
        if (s->e) {
            str_ch(o, ' ');
            emit_expr(e, s->e, o);
        }
        str_str(o, ";\n");
        return;
    case S_BREAK:
        str_str(o, "break;\n");
        return;
    case S_CONTINUE:
        str_str(o, "continue;\n");
        return;
    case S_DECL:
        for (Stmt *d = s; d; d = d->b) {
            str_fmt(o, "%s %s", msl_type(type_from_name(d->type)), d->name);
            if (d->e) {
                str_str(o, " = ");
                emit_expr(e, d->e, o);
            }
            str_str(o, ";\n");
            scope_add(e->scope, d->name);  // in scope from here on (initializer saw the outer name)
        }
        return;
    case S_EXPR:
        emit_expr(e, s->e, o);
        str_str(o, ";\n");
        return;
    }
}

// ---- the two passes' shared bookkeeping ---------------------------------------
static void collect_decls(const char *src, int stage, GlUniform **un, int *nun, GlVary **vy, int *nv, Parse *p) {
    Toks tk;
    toks_init(&tk, src);
    while (tk_peek(&tk)->kind != TK_END && !p->fail) {
        int is_u = 0, is_v = 0;
        while (tk_peek(&tk)->kind == TK_ID &&
               (tk_id(tk_peek(&tk), "uniform") || tk_id(tk_peek(&tk), "varying") ||
                tk_id(tk_peek(&tk), "const") || tk_id(tk_peek(&tk), "attribute"))) {
            is_u |= tk_id(tk_peek(&tk), "uniform");
            is_v |= tk_id(tk_peek(&tk), "varying");
            tk_next(&tk);
        }
        if (tk_peek(&tk)->kind != TK_ID || type_from_name(tk_peek(&tk)->text) < 0) break;
        int ty = type_from_name(tk_next(&tk)->text);
        if (tk_peek(&tk)->kind == TK_ID && tk_is(tk_peek(&tk) + 1, "(")) {
            // function definition/prototype: skip name, parameters and body
            tk_next(&tk);
            int depth = 0;
            while (tk_peek(&tk)->kind != TK_END) {
                if (tk_is(tk_peek(&tk), "{")) depth++, tk_next(&tk);
                else if (tk_is(tk_peek(&tk), "}")) {
                    tk_next(&tk);
                    if (--depth <= 0) break;
                } else if (depth == 0 && tk_is(tk_peek(&tk), ";")) {
                    tk_next(&tk);
                    break;
                } else tk_next(&tk);
            }
            continue;
        }
        for (;;) {
            if (tk_peek(&tk)->kind != TK_ID) break;
            char *name = xstrdup(tk_next(&tk)->text);
            if (is_u) {
                *un = realloc(*un, (*nun + 1) * sizeof **un);
                (*un)[*nun] = (GlUniform){name, ty, -1, -1, stage, {-1, -1}};
                (*nun)++;
            } else if (is_v) {
                *vy = realloc(*vy, (*nv + 1) * sizeof **vy);
                (*vy)[*nv] = (GlVary){name, ty, -1, stage};
                (*nv)++;
            }
            if (tk_is(tk_peek(&tk), ",")) { tk_next(&tk); continue; }
            break;
        }
        if (tk_is(tk_peek(&tk), "=")) {
            tk_next(&tk);
            parse_expr(p, &tk);
        }
        if (tk_is(tk_peek(&tk), ";")) tk_next(&tk);
    }
}

int gltrans_translate(const char *vert_src, const char *frag_src, char **msl_vert, char **msl_frag,
                      GlProgramIr *ir) {
    Parse p = {0};
    char *vs = pp_process(vert_src), *fs = pp_process(frag_src);
    GlUniform *un = NULL;
    GlVary *vy = NULL;
    int nun = 0, nv = 0;
    collect_decls(vs, 1, &un, &nun, &vy, &nv, &p);
    collect_decls(fs, 2, &un, &nun, &vy, &nv, &p);
    if (p.fail) goto fail;
    // merge same-name uniforms/varyings across stages, assign locations and slots
    for (int i = 0; i < nun;) {
        int dup = 0;
        for (int j = 0; j < i; j++)
            if (!strcmp(un[j].name, un[i].name)) {
                un[j].stage |= un[i].stage;
                dup = 1;
                break;
            }
        if (dup) {
            free(un[i].name);
            memmove(&un[i], &un[i + 1], (nun - i - 1) * sizeof *un), nun--;
            continue;
        }
        i++;
    }
    for (int i = 0; i < nv;) {
        int dup = 0;
        for (int j = 0; j < i; j++)
            if (!strcmp(vy[j].name, vy[i].name)) {
                vy[j].stage |= vy[i].stage;
                dup = 1;
                break;
            }
        if (dup) {
            free(vy[i].name);
            memmove(&vy[i], &vy[i + 1], (nv - i - 1) * sizeof *vy), nv--;
            continue;
        }
        i++;
    }
    int nloc = 0, nslot = 0;
    for (int i = 0; i < nun; i++) {
        un[i].loc = nloc++;  // every uniform gets a location (glGetUniformLocation sees samplers too)
        if (un[i].type == TY_SAMP) un[i].slot = nslot++;
        if (un[i].loc >= 64) {
            p_fail(&p, "too many uniforms (%d)", nloc);
            goto fail;
        }
    }
    int blob[2] = {0, 0}, off_proj = -1;
    for (int st = 0; st < 2; st++) {
        int off = 0;
        for (int i = 0; i < nun; i++) {
            GlUniform *u = &un[i];
            u->off[st] = -1;
            if (!(u->stage & (1 << st)) || u->type == TY_SAMP) continue;
            int sz, al;
            uniform_layout(u->type, &sz, &al);
            off = (off + al - 1) / al * al;
            u->off[st] = off;
            off += sz;
        }
        off = (off + 15) / 16 * 16;
        blob[st] = off;
        if (st == 0) {
            off_proj = off;
            blob[0] = off + 128;  // u_proj, u_mv: two float4x4
        }
    }
    int user = 5;
    for (int i = 0; i < nv; i++) vy[i].user = user++;

    Toks vt, ft;
    toks_init(&vt, vs), toks_init(&ft, fs);
    Funcs vf = parse_program(&p, &vt), ff = parse_program(&p, &ft);
    if (p.fail) goto fail;
    for (int i = 0; i < vf.n; i++) walk_stmt_samp(vf.f[i].body, un, nun, &vf.f[i]);
    for (int i = 0; i < ff.n; i++) walk_stmt_samp(ff.f[i].body, un, nun, &ff.f[i]);
    for (int pass = 0; pass < 8; pass++) {
        int after = 0;
        for (int i = 0; i < vf.n; i++) after += vf.f[i].nsamp;
        for (int i = 0; i < ff.n; i++) after += ff.f[i].nsamp;
        pass_samps(vf.f, vf.n), pass_samps(ff.f, ff.n);
        int now = 0;
        for (int i = 0; i < vf.n; i++) now += vf.f[i].nsamp;
        for (int i = 0; i < ff.n; i++) now += ff.f[i].nsamp;
        if (now == after) break;
    }

    Funcs *fss[2] = {&vf, &ff};
    char *out[2] = {NULL, NULL};
    for (int stage = 0; stage < 2 && !p.fail; stage++) {
        Emit e = {stage + 1, &p, un, nun, vy, nv, *fss[stage], NULL};
        Str o = {0};
        str_str(&o, "#include <metal_stdlib>\nusing namespace metal;\n");
        // Stage I/O goes through structs: MSL stage attributes belong to struct members. Vertex
        // attributes 0..3 are pos/col/uv0/uv1; outputs are position, vtex_0..3 (user 0..3), vcol
        // (user 4) and custom varyings (user 5+); the fragment stage_in mirrors them in order.
        if (e.vert == 1) {
            str_str(&o, "struct VIn { float4 pos [[attribute(0)]]; float4 col [[attribute(1)]];\n"
                        "  float4 uv0 [[attribute(2)]]; float4 uv1 [[attribute(3)]]; };\n"
                        "struct VOut { float4 pos [[position]]; float4 vtex_0; float4 vtex_1;\n"
                        "  float4 vtex_2; float4 vtex_3; float4 vcol;\n");
        } else {
            str_str(&o, "struct FIn { float4 vtex_0; float4 vtex_1; float4 vtex_2; float4 vtex_3;\n"
                        "  float4 vcol;\n");
        }
        for (int i = 0; i < nv; i++) {
            if (e.vert == 2) {
                int produced = 0;
                for (int k = 0; k < nv; k++)
                    if (!strcmp(vy[k].name, vy[i].name) && (vy[k].stage & 1)) produced = 1;
                if (!produced) {
                    p_fail(&p, "varying %s read but never written", vy[i].name);
                    break;
                }
                str_fmt(&o, "  %s %s;\n", msl_type(vy[i].type), vy[i].name);
            } else {
                str_fmt(&o, "  %s %s;\n", msl_type(vy[i].type), vy[i].name);
            }
        }
        str_str(&o, " };\n");
        if (e.vert == 2) str_str(&o, "struct FOut { float4 color [[color(0)]]; };\n");
        // one uniform struct per stage at buffer 0: a float4 slot per location, so the object
        // layer writes a single blob per stage (Metal buffer indices are scarce, struct fields are not)
        str_fmt(&o, "struct U%s {", e.vert == 1 ? "V" : "F");
        for (int i = 0; i < nun; i++)
            if ((un[i].stage & (1 << stage)) && un[i].type != TY_SAMP)
                str_fmt(&o, " %s u%d;", msl_type(un[i].type), un[i].loc);
        if (e.vert == 1) str_str(&o, " float4x4 u_proj; float4x4 u_mv;");
        str_fmt(&o, " };\n");
        for (int i = 0; i < e.fs.nconst; i++) {
            str_fmt(&o, "constant %s %s = ", msl_type(type_from_name(e.fs.consts[i].type)),
                    e.fs.consts[i].name);
            emit_expr(&e, e.fs.consts[i].e, &o);
            str_str(&o, ";\n");
        }
        for (int i = 0; i < e.fs.n; i++) {
            Func *f = &e.fs.f[i];
            if (!strcmp(f->name, "main")) continue;
            str_fmt(&o, "%s nf_%s(", f->ret, f->name);
            for (int k = 0; k < f->np; k++)
                str_fmt(&o, "%s%s %s", k ? ", " : "", msl_type(type_from_name(f->ptypes[k])), f->pnames[k]);
            for (int k = 0; k < f->nsamp; k++)
                str_fmt(&o, ", texture2d<float> st_%d, sampler sm_%d", samp_slot(&e, f->samp[k]),
                        samp_slot(&e, f->samp[k]));
            str_fmt(&o, "%sconstant U%s& U", (f->np + f->nsamp) ? ", " : "", e.vert == 1 ? "V" : "F");
            str_str(&o, ");\n");
        }
        for (int i = 0; i < e.fs.n; i++) {
            Func *f = &e.fs.f[i];
            if (!strcmp(f->name, "main")) continue;
            str_fmt(&o, "%s nf_%s(", f->ret, f->name);
            for (int k = 0; k < f->np; k++)
                str_fmt(&o, "%s%s %s", k ? ", " : "", msl_type(type_from_name(f->ptypes[k])), f->pnames[k]);
            for (int k = 0; k < f->nsamp; k++)
                str_fmt(&o, ", texture2d<float> st_%d, sampler sm_%d", samp_slot(&e, f->samp[k]),
                        samp_slot(&e, f->samp[k]));
            str_fmt(&o, "%sconstant U%s& U) {\n", (f->np + f->nsamp) ? ", " : "", e.vert == 1 ? "V" : "F");
            Scope *ps = scope_push(e.scope);  // parameters shadow same-named globals inside the body
            for (int k = 0; k < f->np; k++) scope_add(ps, f->pnames[k]);
            e.scope = ps;
            for (Stmt *s = f->body; s; s = s->a) emit_stmt(&e, s, &o);
            e.scope = scope_pop(e.scope);
            str_str(&o, "}\n");
        }
        // the vertex main pre-initializes the fixed-function varyings so stage_in always has one.
        // GL initializes gl_TexCoord[i] from gl_MultiTexCoord[i], so seed from the attribute inputs
        // (gl_TexCoord[0]<-uv0, [1]<-uv1, color<-col); a shader that reads a builtin before writing
        // it then sees the inputs instead of zeros. vtex_2/3 have no attribute input and stay 0.
        if (e.vert == 1)
            str_str(&o, "vertex VOut nf_main(VIn in [[stage_in]], constant UV& U [[buffer(1)]]) {\n"
                        "  VOut nf_out;\n"
                        "  nf_out.vtex_0 = in.uv0; nf_out.vtex_1 = in.uv1; nf_out.vtex_2 = float4(0);\n"
                        "  nf_out.vtex_3 = float4(0); nf_out.vcol = in.col;\n");
        else {
            str_str(&o, "fragment FOut nf_main(FIn in [[stage_in]]");
            for (int i = 0; i < nun; i++)
                if ((un[i].stage & 2) && un[i].type == TY_SAMP)
                    str_fmt(&o, ", texture2d<float> st_%d [[texture(%d)]], sampler sm_%d [[sampler(%d)]]",
                            un[i].slot, un[i].slot, un[i].slot, un[i].slot);
            str_str(&o, ", constant UF& U [[buffer(1)]]) {\n  FOut nf_out;\n");
        }
        for (int i = 0; i < e.fs.n; i++) {
            Func *f = &e.fs.f[i];
            if (strcmp(f->name, "main")) continue;
            for (int k = 0; k < f->np; k++)
                str_fmt(&o, "  %s %s = %s();\n", f->ptypes[k], f->pnames[k], f->pnames[k]);
            for (Stmt *s = f->body; s; s = s->a) emit_stmt(&e, s, &o);
        }
        str_str(&o, "  return nf_out;\n}\n");
        out[stage] = o.s;
    }
    if (p.fail) goto fail;
    if (ir) {
        memset(ir, 0, sizeof *ir);
        ir->uniforms = un, ir->n_uniforms = nun;
        ir->varyings = vy, ir->n_varyings = nv;
        ir->n_samplers = nslot;
        ir->uses_position = 1;
        ir->off_proj = off_proj;
        ir->off_mv = off_proj < 0 ? -1 : off_proj + 64;  // bytes: float4x4 is 64B, offsetof(u_mv)=off_proj+64
        ir->blob_v = blob[0];
        ir->blob_f = blob[1];
    }
    *msl_vert = out[0], *msl_frag = out[1];
    return 0;
fail:
    if (ir) {
        memset(ir, 0, sizeof *ir);
        ir->err = xstrdup(p.fail ? p.err : "translation failed");
    }
    return -1;
}

void gltrans_free_ir(GlProgramIr *ir) {
    if (!ir) return;
    for (int i = 0; i < ir->n_uniforms; i++) free(ir->uniforms[i].name);
    free(ir->uniforms);
    for (int i = 0; i < ir->n_varyings; i++) free(ir->varyings[i].name);
    free(ir->varyings);
    free(ir->err);
    memset(ir, 0, sizeof *ir);
}
