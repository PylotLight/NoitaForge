#pragma once
#define SDL_MAIN_HANDLED
#include <SDL.h>

#include "host.h"
#include "sdl2_layout.h"

uint32_t sdl_handle(void *h);         // handle for a host object (NULL: 0), created on first use
void *sdl_host(uint32_t g);           // host object of a handle (0: NULL); exits on anything else
void *sdl_host_or_null(uint32_t g);   // same, but NULL for non-handles (garbage in guest out-structs)

uint32_t sdl_guest_str(uint32_t *buf, const char *s);

uint32_t sdl_surface_guest(SDL_Surface *s);
SDL_Surface *sdl_surface_host(uint32_t g);  // exits if g isn't a surface mirror (0: NULL)
void sdl_surface_sync(SDL_Surface *s);      // refresh s's mirror (and its format/palette) from s
