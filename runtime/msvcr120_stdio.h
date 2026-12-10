#pragma once
#include <stddef.h>
#include <stdint.h>

char *crt_vformat(const char *fmt, uint32_t va, size_t *len);
