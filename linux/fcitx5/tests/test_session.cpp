// C++ unit tests for the Fcitx5 addon's session layer on the real core (synchronous test driver):
// Red Line A capability mapping, candidate list and paging, learning, commit, click select.
// Apache-2.0.
#include <cstdio>
#include <cstdlib>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

#include "caps.h"
#include "session.h"

static int fails = 0, checks = 0;
#define CHECK(cond)                                                                                                    \
    do {                                                                                                               \
        checks++;                                                                                                      \
        if (!(cond)) {                                                                                                 \
            fails++;                                                                                                   \
            std::fprintf(stderr, "FAIL %s:%d %s\n", __FILE__, __LINE__, #cond);                                        \
        }                                                                                                              \
    } while (0)

static const char *OPTS = R"({"table": {"su3cl3": ["你好", "妳好", "擬好"], "abc": ["一", "二", "三", "四", "五"]},
  "sync": {"su3cl3": "你好"}, "lexicon_text": "ji3\t我\t900\nji3\t握\t50\n"})";

static std::string learned(taipo::Session &s, const char *keys) {
    char *p = taipo_core_learned(s.core(), keys);
    std::string out = p ? p : "";
    taipo_string_free(p);
    return out;
}

static void type(taipo::Session &s, const std::string &keys, bool secure = false) {
    for (char c : keys) {
        std::string name = c == ' ' ? "space" : std::string(1, c);
        s.key(name, static_cast<unsigned char>(c), 0, false, secure);
        s.key(name, static_cast<unsigned char>(c), 0, true, secure);
    }
}

static void key(taipo::Session &s, const char *name) {
    s.key(name, 0, 0, false, false);
    s.key(name, 0, 0, true, false);
}

static void tempXdg() {
    char tmpl[] = "/tmp/taipo-fcitx5-test-XXXXXX";
    std::string base = mkdtemp(tmpl);
    for (const char *v : {"XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_RUNTIME_DIR"}) {
        std::string d = base + "/" + v;
        mkdir(d.c_str(), 0700);
        setenv(v, d.c_str(), 1);
    }
    unsetenv("TAIPO_LOG_TEXT");
}

static void redLineA() {
    using fcitx::CapabilityFlag;
    CHECK(taipo::isSecure(fcitx::CapabilityFlags{CapabilityFlag::Password}));
    CHECK(taipo::isSecure(fcitx::CapabilityFlags{CapabilityFlag::Sensitive}));
    CHECK(taipo::isSecure(fcitx::CapabilityFlags{CapabilityFlag::Preedit, CapabilityFlag::Password}));
    CHECK(!taipo::isSecure(fcitx::CapabilityFlags{CapabilityFlag::Preedit, CapabilityFlag::FormattedPreedit}));

    taipo::Session s(taipo_core_new_test(OPTS));
    type(s, "su3");
    CHECK(s.take().preedit == "su3");
    // Entering a password field drops the buffer without commit; keys pass through untouched.
    CHECK(!s.key("s", 's', 0, false, true));
    auto snap = s.take();
    CHECK(snap.preedit.empty() && snap.commits.empty() && snap.candidates.empty());
    type(s, "su3cl3", true);
    CHECK(!s.key("Return", 0, 0, false, true));
    snap = s.take();
    CHECK(snap.preedit.empty() && snap.commits.empty());
    CHECK(learned(s, "su3cl3").empty());
    // Leaving the field: typing works again.
    type(s, "su3cl3");
    key(s, "Return");
    snap = s.take();
    CHECK(snap.commits.size() == 1 && snap.commits[0] == "你好");
}

static void candidateList() {
    taipo::Session s(taipo_core_new_test(OPTS));
    type(s, "su3cl3");
    taipo_core_flush_timers(s.core()); // the 150 ms pause
    auto snap = s.take();
    CHECK(snap.preedit == "你好");
    CHECK(!snap.visible); // the list opens on Down / Tab
    key(s, "Down");
    snap = s.take();
    CHECK(snap.visible && snap.cursor == 0);
    CHECK(snap.candidates.size() == 4 && snap.candidates[0] == "你好" && snap.candidates[3] == "su3cl3");
    CHECK(snap.pageSize == 9 && !snap.horizontal);
    key(s, "Down");
    snap = s.take();
    CHECK(snap.cursor == 1 && snap.preedit == "妳好");
    key(s, "Up");
    CHECK(s.take().cursor == 0);

    // Paging with page size 2, horizontal layout (taipo-settings writes these to config.json).
    CHECK(taipo_core_set_config(s.core(), "page_size", "2") == 0);
    CHECK(taipo_core_set_config(s.core(), "orientation", "\"horizontal\"") == 0);
    key(s, "Escape");
    type(s, "abc");
    taipo_core_flush_timers(s.core());
    key(s, "Tab");
    snap = s.take();
    CHECK(snap.pageSize == 2 && snap.horizontal && snap.visible);
    key(s, "Right");
    snap = s.take();
    CHECK(snap.cursor == 2 && taipo::Session::pageOf(snap.cursor, snap.pageSize) == 1);
    key(s, "Left");
    CHECK(s.take().cursor == 0);
    key(s, "Left"); // wraps to the last page
    snap = s.take();
    CHECK(taipo::Session::pageOf(snap.cursor, snap.pageSize) == (snap.candidates.size() - 1) / 2);
    // Candidates: 一 二 三 四 五 abc. From the last page, Right wraps to page 0; digit 2 = row 2 there.
    CHECK(snap.cursor == 4 && snap.candidates.size() == 6);
    key(s, "Right");
    CHECK(s.take().cursor == 0);
    s.key("2", '2', 0, false, false);
    snap = s.take();
    CHECK(snap.commits.size() == 1 && snap.commits[0] == "二");
}

static void learningAndCommit() {
    taipo::Session s(taipo_core_new_test(OPTS));
    // Fast Enter before the pause: Greedy within the commit-wait.
    type(s, "su3cl3");
    key(s, "Return");
    auto snap = s.take();
    CHECK(snap.commits.size() == 1 && snap.commits[0] == "你好");
    CHECK(learned(s, "su3cl3").empty()); // #1 is never learned

    // Panel click on row 2 (CandidateWord::select) is an explicit pick: learned.
    type(s, "su3cl3");
    taipo_core_flush_timers(s.core());
    key(s, "Down");
    CHECK(s.select(1, false));
    snap = s.take();
    CHECK(snap.commits.size() == 1 && snap.commits[0] == "妳好");
    CHECK(learned(s, "su3cl3") == "妳好");

    // The learned row now ranks first, and fast Enter commits it.
    type(s, "su3cl3");
    key(s, "Return");
    snap = s.take();
    CHECK(snap.commits.size() == 1 && snap.commits[0] == "妳好");

    // Out-of-range click is ignored.
    type(s, "abc");
    taipo_core_flush_timers(s.core());
    CHECK(!s.select(99, false));
    // Red Line B: Enter on the bare ASCII row (index 5, "abc") commits it but does not learn it.
    key(s, "Down");
    for (int i = 0; i < 5; i++)
        key(s, "Down");
    snap = s.take();
    CHECK(snap.cursor == 5 && snap.candidates[5] == "abc");
    key(s, "Return");
    snap = s.take();
    CHECK(snap.commits.size() == 1 && snap.commits[0] == "abc");
    CHECK(learned(s, "abc").empty());
    std::string dict = std::string(std::getenv("XDG_DATA_HOME")) + "/taipo/user.json";
    struct stat st {};
    CHECK(stat(dict.c_str(), &st) == 0 && (st.st_mode & 0777) == 0600);
}

// Audit 7817da1 P1-3: the field becomes a password field in place, with work pending and no key.
static void secureFlipWithoutKey() {
    taipo::Session s(taipo_core_new_test(OPTS));
    taipo_core_set_config(s.core(), "voice_enabled", "true");
    taipo_core_test_voice(s.core(), R"({"text": "語音", "ok": true})");
    // 1. Pending pause timer + model request: the flip clears the preedit, the late result is dropped.
    type(s, "abc");
    s.setSecure(true); // capability-changed event
    taipo::Snapshot snap = s.take();
    CHECK(snap.preedit.empty() && snap.candidates.empty() && (snap.changes & TAIPO_CHANGED_PREEDIT));
    taipo_core_flush_timers(s.core());
    CHECK(s.dispatch(true) == 0 || s.take().candidates.empty());
    snap = s.take();
    CHECK(snap.candidates.empty() && snap.commits.empty() && snap.preedit.empty());
    s.setSecure(false);
    // 2. Candidates on screen, the event was missed: a click re-checks the flag and commits nothing.
    type(s, "abc");
    taipo_core_flush_timers(s.core());
    CHECK(!s.take().candidates.empty());
    CHECK(!s.select(0, true));
    snap = s.take();
    CHECK(snap.commits.empty() && snap.candidates.empty() && snap.preedit.empty());
    // 3. A wake after the flip (dispatch re-reads the flag) also clears what was shown.
    s.setSecure(false);
    type(s, "abc");
    taipo_core_flush_timers(s.core());
    CHECK(!s.take().candidates.empty());
    CHECK(s.dispatch(true) & TAIPO_CHANGED_CANDIDATES);
    snap = s.take();
    CHECK(snap.candidates.empty() && snap.preedit.empty());
    // 4. Armed voice hold: the flip cancels it, the timer never starts a recording.
    s.setSecure(false);
    s.key("Shift_R", 0, 0, false, false);
    s.setSecure(true);
    taipo_core_flush_timers(s.core());
    char *st = taipo_core_test_state(s.core());
    std::string state = st ? st : "";
    taipo_string_free(st);
    CHECK(state.find("\"voice_started\":0") != std::string::npos);
    CHECK(state.find("\"recording\":false") != std::string::npos);
}

int main() {
    tempXdg(); // each test gets its own empty user.json
    redLineA();
    tempXdg();
    candidateList();
    tempXdg();
    learningAndCommit();
    tempXdg();
    secureFlipWithoutKey();
    std::printf("%d checks, %d failed\n", checks, fails);
    return fails ? 1 : 0;
}
