/* Taipo native core C ABI (libtaipo_core.so / libtaipo_core.a). Apache-2.0.
 *
 * One taipo_service per process holds the Key2Text model, timers, personal dictionary,
 * homophones, config and the voice helper. One taipo_core per input context (IBus engine
 * instance / Fcitx5 InputContext) holds the composition state.
 *
 * Threading: call every taipo_core_* function for a core from one thread (the adapter's main
 * loop). Watch taipo_service_fd() for G_IO_IN / IOEventFlag::In; when readable, call
 * taipo_service_drain() and then taipo_core_dispatch() on the focused core.
 *
 * Strings: every returned `char *` is UTF-8, owned by the caller, freed with taipo_string_free.
 * Inputs are NUL-terminated UTF-8.
 */
#ifndef TAIPO_CORE_H
#define TAIPO_CORE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TaipoService TaipoService;
typedef struct TaipoCore TaipoCore;
typedef struct TaipoK2t TaipoK2t;

/* taipo_core_key mods */
#define TAIPO_MOD_SHIFT 1u
#define TAIPO_MOD_CTRL 4u
#define TAIPO_MOD_ALT 8u
#define TAIPO_MOD_SUPER 64u

/* taipo_core_take_changes / taipo_core_dispatch bits */
#define TAIPO_CHANGED_PREEDIT 1u
#define TAIPO_CHANGED_CANDIDATES 2u
#define TAIPO_CHANGED_AUX 4u
#define TAIPO_CHANGED_COMMIT 8u

const char *taipo_core_version(void); /* static string, do not free */
void taipo_string_free(char *s);

/* ---- service ------------------------------------------------------------------------- */
/* root: install root (bin/, data/zh.tsv, models/k2t-v42-*.tpk). threads: Key2Text threads, 0 = auto.
 * Missing pack: typing still works (learned rows, homophones, raw keys; Enter commits raw keys). */
TaipoService *taipo_service_new(const char *root, int32_t threads);
void taipo_service_free(TaipoService *sv);
int32_t taipo_service_fd(const TaipoService *sv);
void taipo_service_drain(const TaipoService *sv);
int32_t taipo_service_model_loaded(const TaipoService *sv);

/* ---- core ---------------------------------------------------------------------------- */
TaipoCore *taipo_core_new(const TaipoService *sv);
void taipo_core_free(TaipoCore *c);
/* Applies queued timer / model / voice events. Returns the pending TAIPO_CHANGED_* bits. */
uint32_t taipo_core_dispatch(TaipoCore *c);
/* name: X keysym name ("Return", "a", "Shift_L", "space"); ch: printable code point or 0.
 * Returns 1 when consumed. Red Line A: while secure, always 0 and nothing is buffered. */
int32_t taipo_core_key(TaipoCore *c, const char *name, uint32_t ch, uint32_t mods, int32_t release);
/* Password / PIN field (IBus PASSWORD/PIN purpose, Fcitx5 Password/Sensitive capability). */
void taipo_core_set_secure(TaipoCore *c, int32_t on);
int32_t taipo_core_is_secure(TaipoCore *c);
void taipo_core_focus_in(TaipoCore *c); /* re-reads config.json if it changed */
void taipo_core_reset(TaipoCore *c);    /* focus-out / reset / disable */
/* Candidate i clicked in the panel: commits it as an explicit pick (in review mode it replaces only
 * the focused segment or character and keeps composing). Returns 1 when handled. */
int32_t taipo_core_select_candidate(TaipoCore *c, uint32_t i);

uint32_t taipo_core_take_changes(TaipoCore *c);
char *taipo_core_preedit(TaipoCore *c);
/* Review / selection mode: the focused segment or character in the preedit, as char (Unicode code
 * point) offsets [*start, *end). 1 when there is a focus (highlight it), else 0. A retype in place
 * may give an empty range (start == end). */
int32_t taipo_core_preedit_focus(TaipoCore *c, uint32_t *start, uint32_t *end);
char *taipo_core_aux(TaipoCore *c);
uint32_t taipo_core_candidate_count(TaipoCore *c);
char *taipo_core_candidate(TaipoCore *c, uint32_t i);
uint32_t taipo_core_cursor(TaipoCore *c);
int32_t taipo_core_candidates_visible(TaipoCore *c);
char *taipo_core_pop_commit(TaipoCore *c); /* NULL when nothing is queued */
uint32_t taipo_core_page_size(TaipoCore *c);
int32_t taipo_core_horizontal(TaipoCore *c);
int32_t taipo_core_english(TaipoCore *c);

/* ---- test driver (synchronous fake model and timers, see tests/fixtures/composer_cases.json) */
TaipoCore *taipo_core_new_test(const char *opts_json);
void taipo_core_flush_timers(TaipoCore *c);
void taipo_core_record(TaipoCore *c, const char *keys, const char *text);
void taipo_core_reset_dict(TaipoCore *c);
int32_t taipo_core_set_config(TaipoCore *c, const char *key, const char *value_json); /* 0 = ok */
char *taipo_core_learned(TaipoCore *c, const char *keys);
void taipo_core_test_voice(TaipoCore *c, const char *spec_json);
void taipo_core_test_mark(TaipoCore *c);
void taipo_core_test_inject(TaipoCore *c, int32_t marked, const char *keys, const char *cands_json);
char *taipo_core_test_state(TaipoCore *c);

/* ---- pure rules ---------------------------------------------------------------------- */
int32_t taipo_guard_protected_digits(const char *keys);
int32_t taipo_guard_verbatim_first(const char *keys);
int32_t taipo_guard_bare_ascii(const char *text);
int32_t taipo_guard_short_learnable(const char *keys, const char *text);
char *taipo_text_strip_tone_spaces(const char *keys);
char *taipo_text_output_filter(const char *text, const char *keys);
char *taipo_text_collapse_cjk_spaces(const char *text);
int32_t taipo_text_tone1_syllable(const char *word);
char *taipo_text_rerank(const char *cands_json, const char *keys);

/* ---- Key2Text direct ----------------------------------------------------------------- */
TaipoK2t *taipo_k2t_open(const char *pack_path, int32_t threads);
char *taipo_k2t_convert(const TaipoK2t *m, const char *keys, int32_t beam); /* JSON array; NULL on key error */
void taipo_k2t_close(TaipoK2t *m);
/* NULL when the pack passes the engine's open-time validation, else the reason (taipo_string_free). */
char *taipo_k2t_validate(const char *pack_path);

#ifdef __cplusplus
}
#endif
#endif
