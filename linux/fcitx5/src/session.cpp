// Apache-2.0.
#include "session.h"

namespace taipo {
namespace {
std::string own(char *s) {
    std::string out = s ? s : "";
    taipo_string_free(s);
    return out;
}
} // namespace

size_t utf8Offset(const std::string &s, size_t chars) {
    size_t i = 0;
    for (; i < s.size() && chars > 0; chars--) {
        i++;
        while (i < s.size() && (static_cast<unsigned char>(s[i]) & 0xC0) == 0x80)
            i++; // continuation bytes
    }
    return i;
}

Session::Session(TaipoCore *core) : core_(core) {}

Session::~Session() {
    if (core_)
        taipo_core_free(core_);
}

bool Session::key(const std::string &name, uint32_t unicode, uint32_t mods, bool release, bool secure) {
    setSecure(secure);
    if (secure)
        return false; // Red Line A: not buffered, learned, logged or recorded
    return taipo_core_key(core_, name.c_str(), printable(unicode), mods, release ? 1 : 0) != 0;
}

void Session::setSecure(bool on) {
    if ((taipo_core_is_secure(core_) != 0) != on) {
        taipo_core_set_secure(core_, on ? 1 : 0);
        pending_ |= TAIPO_CHANGED_PREEDIT | TAIPO_CHANGED_CANDIDATES | TAIPO_CHANGED_AUX;
    }
}

bool Session::select(unsigned globalIndex, bool secure) {
    setSecure(secure);
    if (secure)
        return false;
    return taipo_core_select_candidate(core_, globalIndex) != 0;
}

void Session::focusIn() {
    taipo_core_focus_in(core_);
    pending_ |= TAIPO_CHANGED_CANDIDATES; // page size / orientation may have changed
}

void Session::reset() { taipo_core_reset(core_); }

uint32_t Session::dispatch(bool secure) {
    bool was = taipo_core_is_secure(core_) != 0;
    setSecure(secure);
    uint32_t c = taipo_core_dispatch(core_); // the core drops results, timers and voice while secure
    if (secure != was)
        c |= TAIPO_CHANGED_PREEDIT | TAIPO_CHANGED_CANDIDATES | TAIPO_CHANGED_AUX;
    return c;
}

Snapshot Session::take() {
    Snapshot s;
    s.changes = taipo_core_take_changes(core_) | pending_;
    pending_ = 0;
    for (char *c; (c = taipo_core_pop_commit(core_)) != nullptr;)
        s.commits.push_back(own(c));
    s.preedit = own(taipo_core_preedit(core_));
    uint32_t fs = 0, fe = 0;
    if (taipo_core_preedit_focus(core_, &fs, &fe) && fs <= fe) {
        s.hasFocus = true;
        s.focusStart = utf8Offset(s.preedit, fs);
        s.focusEnd = utf8Offset(s.preedit, fe);
    }
    unsigned n = taipo_core_candidate_count(core_);
    s.candidates.reserve(n);
    for (unsigned i = 0; i < n; i++)
        s.candidates.push_back(own(taipo_core_candidate(core_, i)));
    s.cursor = n ? taipo_core_cursor(core_) : 0;
    s.visible = n && taipo_core_candidates_visible(core_);
    s.aux = own(taipo_core_aux(core_));
    s.pageSize = taipo_core_page_size(core_);
    s.horizontal = taipo_core_horizontal(core_) != 0;
    return s;
}

} // namespace taipo
