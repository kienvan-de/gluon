/*
 * ext_collector.c — A Gluon plugin in pure C that LISTENS to "poster.tick".
 *
 * Counterpart of ext_poster.zig. It has no threads and calls no `post`: it is
 * an ordinary listener, which is the point — it cannot tell a delivered
 * `post` from a plain `emit`, and its handler always runs on the host's Gluon
 * thread (never on the poster's worker thread).
 *
 *   inject  = ["gluon.dyn.bus"]
 *   provide = ["collector.stats"]   (opaque: counters the host test reads)
 */

#include "gluon_abi.h"
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#ifdef _WIN32
#  include <windows.h>
static uint64_t current_thread(void) { return (uint64_t)GetCurrentThreadId(); }
#else
#  include <pthread.h>
static uint64_t current_thread(void) { return (uint64_t)(uintptr_t)pthread_self(); }
#endif

/* Mirrored by the host test (extern struct, fixed layout). */
typedef struct {
    uint64_t count;         /* events received                            */
    uint64_t out_of_order;  /* events whose seq != the expected next seq  */
    uint64_t next_seq;      /* the seq we expect next                     */
    uint64_t first_thread;  /* thread that ran the first handler          */
    uint64_t other_thread;  /* handler calls on a different thread        */
} CollectorStats;

static CollectorStats STATS;

static const char* INJECT[]  = { "gluon.dyn.bus", NULL };
static const char* PROVIDE[] = { "collector.stats", NULL };

static const GluonExtMeta META = {
    .name    = "c_collector",
    .inject  = INJECT,
    .provide = PROVIDE,
};

typedef struct {
    GluonSubToken        token;
    const GluonHostApi*  host;
} CollectorHandle;

static void on_tick(void* state, const char* json) {
    (void)state;
    unsigned long long seq = 0;
    uint64_t me = current_thread();

    if (STATS.count == 0) STATS.first_thread = me;
    else if (me != STATS.first_thread) STATS.other_thread++;

    if (sscanf(json, "{\"seq\":%llu}", &seq) != 1 || seq != STATS.next_seq)
        STATS.out_of_order++;
    STATS.next_seq = (uint64_t)seq + 1;
    STATS.count++;
}

static const GluonExtMeta* plugin_meta(void) { return &META; }

static GluonExtHandle* plugin_activate(const GluonHostApi* host) {
    CollectorHandle* h = malloc(sizeof(CollectorHandle));
    if (!h) return NULL;
    STATS = (CollectorStats){0};
    if (host->provide_opaque(host->ctx, "collector.stats", &STATS, NULL) != 0) {
        free(h);
        return NULL;
    }
    h->token = host->subscribe(host->ctx, "poster.tick", on_tick, NULL);
    h->host  = host;
    return (GluonExtHandle*)h;
}

static void plugin_deactivate(GluonExtHandle* handle) {
    CollectorHandle* h = (CollectorHandle*)handle;
    h->host->unsubscribe(h->host->ctx, h->token);
    h->host->withdraw_opaque(h->host->ctx, "collector.stats");
    free(h);
}

static const GluonExtVTable VTABLE = {
    .meta       = plugin_meta,
    .activate   = plugin_activate,
    .deactivate = plugin_deactivate,
};

GLUON_EXPORT const GluonExtVTable* gluon_plugin_vtable(void) { return &VTABLE; }
