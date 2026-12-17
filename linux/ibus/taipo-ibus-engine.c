/* Taipo native IBus engine: a thin GObject adapter over libtaipo_core (taipo_core.h).
 *
 * All typing rules live in the Rust core (the same code the Fcitx5 addon uses and the JSON contract
 * tests). This file only maps IBus callbacks to taipo_core_* calls and core state back to IBus:
 * commits, then preedit, then the lookup table, then the auxiliary text.
 *
 *   taipo-ibus-engine --ibus   started by ibus-daemon through the component XML <exec>
 *   taipo-ibus-engine          registers the component at runtime (no XML, no sudo)
 *
 * Apache-2.0.
 */
#include <glib-unix.h>
#include <ibus.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "taipo_core.h"

#define COMPONENT "org.freedesktop.IBus.Taipo"

static TaipoService *g_svc;
static GList *g_engines; /* every live TaipoEngine; results are dispatched to each */
static char g_root[PATH_MAX];

typedef struct {
    IBusEngine parent;
    TaipoCore *core;
    IBusLookupTable *table;
} TaipoEngine;

typedef struct {
    IBusEngineClass parent;
} TaipoEngineClass;

G_DEFINE_TYPE(TaipoEngine, taipo_engine, IBUS_TYPE_ENGINE)

static IBusText *text_take(char *s) {
    IBusText *t = ibus_text_new_from_string(s ? s : "");
    taipo_string_free(s);
    return t;
}

/* Push core state to IBus. Order matters for clients: commit first, then preedit, table, aux. */
static void apply(TaipoEngine *e, guint changes) {
    IBusEngine *ie = IBUS_ENGINE(e);
    changes |= taipo_core_take_changes(e->core);
    if (changes & TAIPO_CHANGED_COMMIT) {
        char *s;
        while ((s = taipo_core_pop_commit(e->core)) != NULL)
            ibus_engine_commit_text(ie, text_take(s));
    }
    if (changes & TAIPO_CHANGED_PREEDIT) {
        char *s = taipo_core_preedit(e->core);
        glong n = s ? g_utf8_strlen(s, -1) : 0;
        IBusText *t = text_take(s);
        uint32_t fs = 0, fe = 0;
        gboolean focus = taipo_core_preedit_focus(e->core, &fs, &fe) && fs <= fe && fe <= (uint32_t)n;
        if (n > 0)
            ibus_text_append_attribute(t, IBUS_ATTR_TYPE_UNDERLINE, IBUS_ATTR_UNDERLINE_SINGLE, 0, (gint)n);
        if (focus && fe > fs) {
            /* Review mode: the focused segment / character (attribute offsets are in characters). */
            ibus_text_append_attribute(t, IBUS_ATTR_TYPE_BACKGROUND, 0x3584e4, (gint)fs, (gint)fe);
            ibus_text_append_attribute(t, IBUS_ATTR_TYPE_FOREGROUND, 0xffffff, (gint)fs, (gint)fe);
        }
        ibus_engine_update_preedit_text(ie, t, focus ? (guint)fe : (guint)n, n > 0);
    }
    if (changes & TAIPO_CHANGED_CANDIDATES) {
        guint n = taipo_core_candidate_count(e->core);
        guint ps = taipo_core_page_size(e->core);
        ibus_lookup_table_clear(e->table);
        ibus_lookup_table_set_page_size(e->table, ps);
        ibus_lookup_table_set_orientation(e->table, taipo_core_horizontal(e->core) ? IBUS_ORIENTATION_HORIZONTAL
                                                                                    : IBUS_ORIENTATION_VERTICAL);
        for (guint i = 0; i < n; i++)
            ibus_lookup_table_append_candidate(e->table, text_take(taipo_core_candidate(e->core, i)));
        for (guint i = 0; i < ps && i < n; i++) {
            char label[16];
            snprintf(label, sizeof label, "%u.", i + 1);
            ibus_lookup_table_set_label(e->table, i, ibus_text_new_from_string(label));
        }
        if (n > 0)
            ibus_lookup_table_set_cursor_pos(e->table, taipo_core_cursor(e->core));
        ibus_engine_update_lookup_table(ie, e->table, n > 0 && taipo_core_candidates_visible(e->core));
    }
    if (changes & TAIPO_CHANGED_AUX) {
        char *s = taipo_core_aux(e->core);
        gboolean vis = s && *s;
        ibus_engine_update_auxiliary_text(ie, text_take(s), vis);
    }
}

static gboolean on_wake(gint fd, GIOCondition cond, gpointer data) {
    (void)fd, (void)cond, (void)data;
    taipo_service_drain(g_svc);
    for (GList *l = g_engines; l; l = l->next) {
        TaipoEngine *e = l->data;
        apply(e, taipo_core_dispatch(e->core));
    }
    return G_SOURCE_CONTINUE;
}

static gboolean taipo_process_key_event(IBusEngine *ie, guint keyval, guint keycode, guint state) {
    (void)keycode;
    TaipoEngine *e = (TaipoEngine *)ie;
    if (taipo_core_is_secure(e->core))
        return FALSE; /* Red Line A: before any logging or buffering */
    const gchar *name = ibus_keyval_name(keyval);
    gunichar u = ibus_keyval_to_unicode(keyval);
    uint32_t ch = (u >= 0x20 && u <= 0x7e) ? u : 0;
    uint32_t mods = 0;
    if (state & IBUS_CONTROL_MASK)
        mods |= TAIPO_MOD_CTRL;
    if (state & IBUS_MOD1_MASK)
        mods |= TAIPO_MOD_ALT;
    if (state & (IBUS_SUPER_MASK | IBUS_MOD4_MASK))
        mods |= TAIPO_MOD_SUPER;
    if (state & IBUS_SHIFT_MASK)
        mods |= TAIPO_MOD_SHIFT;
    int r = taipo_core_key(e->core, name ? name : "", ch, mods, (state & IBUS_RELEASE_MASK) != 0);
    apply(e, 0);
    return r != 0;
}

static void taipo_set_content_type(IBusEngine *ie, guint purpose, guint hints) {
    (void)hints;
    TaipoEngine *e = (TaipoEngine *)ie;
    taipo_core_set_secure(e->core, purpose == IBUS_INPUT_PURPOSE_PASSWORD || purpose == IBUS_INPUT_PURPOSE_PIN);
    apply(e, 0);
}

static void taipo_focus_in(IBusEngine *ie) {
    TaipoEngine *e = (TaipoEngine *)ie;
    taipo_core_focus_in(e->core); /* re-reads config.json written by taipo-settings */
    apply(e, TAIPO_CHANGED_CANDIDATES);
}

static void taipo_reset_core(IBusEngine *ie) {
    TaipoEngine *e = (TaipoEngine *)ie;
    taipo_core_reset(e->core);
    apply(e, 0);
}

static void taipo_candidate_clicked(IBusEngine *ie, guint index, guint button, guint state) {
    (void)button, (void)state;
    TaipoEngine *e = (TaipoEngine *)ie;
    guint ps = ibus_lookup_table_get_page_size(e->table);
    guint start = ps ? (ibus_lookup_table_get_cursor_pos(e->table) / ps) * ps : 0;
    taipo_core_select_candidate(e->core, start + index);
    apply(e, 0);
}

static void taipo_engine_init(TaipoEngine *e) {
    e->core = taipo_core_new(g_svc);
    e->table = g_object_ref_sink(ibus_lookup_table_new(9, 0, TRUE, TRUE));
    g_engines = g_list_prepend(g_engines, e);
}

static void taipo_engine_destroy(IBusObject *obj) {
    TaipoEngine *e = (TaipoEngine *)obj;
    g_engines = g_list_remove(g_engines, e);
    if (e->core) {
        taipo_core_free(e->core);
        e->core = NULL;
    }
    g_clear_object(&e->table);
    IBUS_OBJECT_CLASS(taipo_engine_parent_class)->destroy(obj);
}

static void taipo_engine_class_init(TaipoEngineClass *k) {
    IBusEngineClass *ec = IBUS_ENGINE_CLASS(k);
    IBUS_OBJECT_CLASS(k)->destroy = taipo_engine_destroy;
    ec->process_key_event = taipo_process_key_event;
    ec->set_content_type = taipo_set_content_type;
    ec->focus_in = taipo_focus_in;
    ec->focus_out = taipo_reset_core;
    ec->reset = taipo_reset_core;
    ec->disable = taipo_reset_core;
    ec->candidate_clicked = taipo_candidate_clicked;
}

/* <root> = parent of the directory holding this executable (…/libexec/taipo-ibus-engine). */
static void find_root(void) {
    const char *env = getenv("TAIPO_ROOT");
    if (env && *env) {
        snprintf(g_root, sizeof g_root, "%s", env);
        return;
    }
    char exe[PATH_MAX];
    ssize_t n = readlink("/proc/self/exe", exe, sizeof exe - 1);
    if (n <= 0) {
        snprintf(g_root, sizeof g_root, ".");
        return;
    }
    exe[n] = 0;
    char *dir = g_path_get_dirname(exe);
    char *root = g_path_get_dirname(dir);
    snprintf(g_root, sizeof g_root, "%s", root);
    g_free(dir);
    g_free(root);
}

static void on_disconnected(IBusBus *bus, gpointer loop) {
    (void)bus;
    g_main_loop_quit(loop);
}

int main(int argc, char **argv) {
    gboolean via_ibus = FALSE;
    for (int i = 1; i < argc; i++)
        if (strcmp(argv[i], "--ibus") == 0)
            via_ibus = TRUE;
    find_root();
    setvbuf(stdout, NULL, _IOLBF, 0);
    printf("taipo: start v%s pid=%d ibus=%s native\n", taipo_core_version(), (int)getpid(), via_ibus ? "True" : "False");

    const char *th = getenv("TAIPO_K2T_THREADS");
    g_svc = taipo_service_new(g_root, th ? atoi(th) : 2); /* loads the model before the first key */
    if (!g_svc) {
        fprintf(stderr, "taipo: cannot start the core\n");
        return 1;
    }
    if (!taipo_service_model_loaded(g_svc))
        printf("taipo: Key2Text pack not loaded; learned rows, homophones and raw keys only\n");

    ibus_init();
    IBusBus *bus = ibus_bus_new();
    if (!ibus_bus_is_connected(bus)) {
        fprintf(stderr, "taipo: cannot connect to ibus-daemon\n");
        return 1;
    }
    GMainLoop *loop = g_main_loop_new(NULL, FALSE);
    g_signal_connect(bus, "disconnected", G_CALLBACK(on_disconnected), loop);
    g_unix_fd_add(taipo_service_fd(g_svc), G_IO_IN, on_wake, NULL);

    IBusFactory *factory = ibus_factory_new(ibus_bus_get_connection(bus));
    ibus_factory_add_engine(factory, "taipo", taipo_engine_get_type());
    if (via_ibus) {
        ibus_bus_request_name(bus, COMPONENT, 0);
    } else {
        char *exec = g_build_filename(g_root, "bin", "ibus-engine-taipo", NULL);
        char *cmd = g_strconcat(exec, " --ibus", NULL);
        char *setup = g_build_filename(g_root, "bin", "taipo-settings", NULL);
        IBusComponent *comp = ibus_component_new_varargs("name", COMPONENT, "description", "Taipo", "version",
                                                         taipo_core_version(), "license", "Apache-2.0", "author",
                                                         "Taipo", "homepage", "https://taipo.dev", "command-line", cmd,
                                                         "textdomain", "taipo", NULL);
        ibus_component_add_engine(
            comp, ibus_engine_desc_new_varargs("name", "taipo", "longname", "Taipo", "description",
                                               "Taipo 大千注音＋英文混打（離線整句轉換）", "language", "zh_TW",
                                               "license", "Apache-2.0", "author", "Taipo", "icon", "", "layout", "us",
                                               "rank", 0, "symbol", "T", "setup", setup, NULL));
        ibus_bus_register_component(bus, comp);
        g_free(exec);
        g_free(cmd);
        g_free(setup);
    }
    printf("taipo: engine ready\n");
    g_main_loop_run(loop);
    /* ibus-daemon gone: stop the worker and timer threads and end + reap the voice helper. Engines
     * not destroyed yet keep a valid core; it just gets no more inference or voice. */
    taipo_service_free(g_svc);
    g_svc = NULL;
    return 0;
}
