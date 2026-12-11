/*
 * ext_printer.c — A Gluon plugin written in pure C.
 *
 * Implements the same printer plugin as ext_printer.zig — subscribes to
 * "print" events on the shared EventBus and writes the JSON payload to stdout.
 *
 * Also demonstrates get_opaque: at activation the plugin injects
 * "greeter.service" and calls host->get_opaque() to retrieve the opaque
 * service pointer, then calls through the function pointer directly.
 * This is the C-ABI equivalent of ctx.get(*const GluonExtService, key).
 *
 * Build (Linux):
 *   cc -shared -fPIC -o libext_printer.so ext_printer.c
 *
 * Build (macOS):
 *   cc -shared -o libext_printer.dylib ext_printer.c
 *
 * Build (Windows):
 *   cl /LD ext_printer.c /Fe:ext_printer.dll
 *
 * Load in Gluon:
 *   var loader = try gluon.ExtLoader.open(allocator, "libext_printer.so");
 *   defer loader.deinit();
 *   const id = try orch.loadWithConfig(
 *       loader.pluginComponent(),
 *       gluon.component.root,
 *       loader.vtableConfig(),
 *   );
 */

#include "gluon_abi.h"
#include <stdio.h>
#include <stdlib.h>

/* ── Shared service contract (mirrors ext_greeter.c / greeter_service.h) ── */

/* Must match the layout declared in ext_greeter.c (and any consumer). */
typedef struct {
    void (*greet)(const char* name);
} GreeterService;

/* ── Ext metadata ───────────────────────────────────────────────────────── */

/* Inject both the EventBus and the greeter service.
 * Gluon guarantees both are provided before activate() is called. */
static const char* INJECT[]  = { "gluon.dyn.bus", "greeter.service", NULL };
static const char* PROVIDE[] = { NULL };

static const GluonExtMeta META = {
    .name    = "c_printer",
    .inject  = INJECT,
    .provide = PROVIDE,
};

/* ── Private handle ─────────────────────────────────────────────────────── */

typedef struct {
    GluonSubToken        token;
    const GluonHostApi*  host;   /* valid until deactivate() returns */
} PrinterHandle;

/* ── Event handler ──────────────────────────────────────────────────────── */

static void on_print(void* state, const char* json) {
    (void)state;
    /* In a real plugin: parse json with a C JSON library. */
    printf("[c_printer] %s\n", json);
    fflush(stdout);
}

/* ── Vtable functions ───────────────────────────────────────────────────── */

static const GluonExtMeta* plugin_meta(void) {
    return &META;
}

static GluonExtHandle* plugin_activate(const GluonHostApi* host) {
    PrinterHandle* h = malloc(sizeof(PrinterHandle));
    if (!h) return NULL;

    /* Demonstrate get_opaque: retrieve the greeter service from the store.
     * The inject declaration above guarantees it is non-NULL here. */
    const GluonExtService* svc = host->get_opaque(host->ctx, "greeter.service");
    if (!svc) { free(h); return NULL; }  /* defensive — should not happen */
    const GreeterService* greeter = (const GreeterService*)svc->ptr;
    greeter->greet("c_printer");

    h->token = host->subscribe(host->ctx, "print", on_print, NULL);
    h->host  = host;
    return (GluonExtHandle*)h;
}

static void plugin_deactivate(GluonExtHandle* handle) {
    PrinterHandle* h = (PrinterHandle*)handle;
    h->host->unsubscribe(h->host->ctx, h->token);
    free(h);
}

/* ── The exported symbol ────────────────────────────────────────────────── */

static const GluonExtVTable VTABLE = {
    .meta       = plugin_meta,
    .activate   = plugin_activate,
    .deactivate = plugin_deactivate,
};

GLUON_EXPORT const GluonExtVTable* gluon_plugin_vtable(void) {
    return &VTABLE;
}
