#pragma once
#include <stddef.h>
#include "cpu.h"

uint32_t guest_strdup(const char *s);

int host_path(const char *win, char *out, size_t n);
int win_path(const char *host, char *out, size_t n);

void crt_set_errno(CPU *c, int host_errno);

int utf16_to_utf8(uint32_t ws, char *out, size_t n);

uint32_t utf8_to_utf16(const char *s, uint32_t out, uint32_t cap);

void lua_telemetry(char *out, size_t n);

void noitaforge_raise_exit(void);
int noitaforge_take_exit(void);
