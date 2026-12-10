#pragma once
#include <pthread.h>
#include <stdint.h>

typedef struct {
    pthread_mutex_t m;   // recursive
    pthread_cond_t cv;
    int signaled;        // for events
} Sync;

uint32_t sync_new(void);     // a fresh object (unlocked, not signaled); exits if the pool is full
Sync *sync_get(uint32_t id);  // exits on a bad id (an object used uninitialised)
void sync_free(uint32_t id);

int sync_wait(Sync *s, pthread_mutex_t *m, uint32_t ms);
