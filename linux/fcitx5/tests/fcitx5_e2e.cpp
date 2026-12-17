// End-to-end test of the Fcitx5 addon inside a real fcitx::Instance (in-process, no daemon, no
// desktop): the testfrontend addon creates an InputContext and sends keys; the taipo addon runs on
// libtaipo_core with the real Key2Text pack from $TAIPO_ROOT. XDG dirs must point at a temp dir.
//   fcitx5_e2e <addon-dir> <taipo-data-dir> <fcitx5-addon-lib-dir> <fcitx5-testing-data-dir>
// Apache-2.0.
#include <cstdio>
#include <cstdlib>
#include <filesystem>
#include <fstream>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include <fcitx-module/testfrontend/testfrontend_public.h>
#include <fcitx-utils/event.h>
#include <fcitx-utils/eventdispatcher.h>
#include <fcitx-utils/log.h>
#include <fcitx-utils/testing.h>
#include <fcitx/addonmanager.h>
#include <fcitx/candidatelist.h>
#include <fcitx/event.h>
#include <fcitx/inputcontextmanager.h>
#include <fcitx/inputmethodgroup.h>
#include <fcitx/inputmethodmanager.h>
#include <fcitx/inputpanel.h>
#include <fcitx/instance.h>

using namespace fcitx;

static int fails = 0;
static void check(const std::string &label, bool ok, const std::string &detail = "") {
    fails += ok ? 0 : 1;
    std::printf("%s %s %s\n", ok ? "PASS" : "FAIL", label.c_str(), detail.c_str());
}

int main(int argc, char **argv) {
    if (argc < 5) {
        std::fprintf(stderr, "usage: fcitx5_e2e <addon-dir> <data-dir> <fcitx5-lib-dir> <fcitx5-testing-dir>\n");
        return 2;
    }
    setupTestingEnvironment(argv[1], {argv[1], argv[3]}, {argv[2], argv[4]});
    char a0[] = "taipo-fcitx5-e2e", a1[] = "--disable=all", a2[] = "--enable=testim,testfrontend,taipo";
    char *av[] = {a0, a1, a2};
    Instance instance(3, av);
    instance.addonManager().registerDefaultLoader(nullptr);

    std::vector<std::string> commits;
    auto watch = instance.watchEvent(EventType::InputContextCommitString, EventWatcherPhase::PreInputMethod,
                                     [&](Event &e) { commits.push_back(static_cast<CommitStringEvent &>(e).text()); });

    AddonInstance *tf = nullptr;
    ICUUID uuid{};
    InputContext *ic = nullptr;
    std::vector<bool> handled;
    auto send = [&](Key k) {
        handled.push_back(tf->call<ITestFrontend::sendKeyEvent>(uuid, k, false));
        tf->call<ITestFrontend::sendKeyEvent>(uuid, k, true);
    };
    auto key = [&](const char *name) { send(Key(name)); };
    auto type = [&](const std::string &s) {
        for (char c : s)
            send(c == ' ' ? Key(FcitxKey_space) : Key(Key::keySymFromUnicode(static_cast<unsigned char>(c))));
    };
    auto list = [&]() -> CommonCandidateList * {
        return dynamic_cast<CommonCandidateList *>(ic->inputPanel().candidateList().get());
    };
    auto last = [&]() { return commits.empty() ? std::string("<none>") : commits.back(); };
    auto preedit = [&]() {
        auto &p = ic->inputPanel();
        return p.clientPreedit().toString().empty() ? p.preedit().toString() : p.clientPreedit().toString();
    };

    // Steps run on the event loop with real waits, so the core's 150 ms pause timer, worker results
    // and the wake fd (addIOEvent) all go through Fcitx5's own loop.
    struct Step {
        int ms;
        std::function<void()> f;
    };
    std::vector<Step> steps;
    auto at = [&](int ms, std::function<void()> f) { steps.push_back({ms, std::move(f)}); };
    std::string row2, clicked;

    at(0, [&] {
        auto group = instance.inputMethodManager().currentGroup();
        group.inputMethodList().clear();
        group.inputMethodList().push_back(InputMethodGroupItem("keyboard-us"));
        group.inputMethodList().push_back(InputMethodGroupItem("taipo"));
        group.setDefaultInputMethod("");
        instance.inputMethodManager().setGroup(group);
        tf = instance.addonManager().addon("testfrontend");
        uuid = tf->call<ITestFrontend::createInputContext>("taipo-e2e");
        ic = instance.inputContextManager().findByUUID(uuid);
        ic->focusIn();
        key("Control+space");
    });
    at(300, [&] {
        check("taipo is the active input method", instance.inputMethod(ic) == "taipo", instance.inputMethod(ic));
        commits.clear();
        type("su3cl3");
        key("Return");
    });
    at(300, [&] {
        check("fast-enter su3cl3", last() == "你好", last());
        type("ji3m/4 npm 5j; wl4ru04");
    });
    at(600, [&] {
        check("pause preedit shows #1", preedit() == "我用 npm 裝套件", preedit());
        key("Return");
    });
    at(200, [&] {
        check("pause+enter npm", last() == "我用 npm 裝套件", last());
        type("su3cl3");
    });
    at(600, [&] {
        key("Down");
        auto *l = list();
        check("Down opens CommonCandidateList", l && l->totalSize() >= 3 && l->candidateFromAll(0).text().toString() == "你好",
              l ? std::to_string(l->totalSize()) : "none");
        check("vertical layout, page size 9", l && l->layoutHint() == CandidateLayoutHint::Vertical && l->pageSize() == 9);
        key("Down");
        l = list();
        check("Down moves the highlight", l && l->globalCursorIndex() == 1);
        row2 = l ? l->candidateFromAll(1).text().toString() : "";
        key("Return");
    });
    at(200, [&] {
        check("Enter commits highlighted row 2", last() == row2 && !row2.empty(), last());
        type("su3cl3");
        key("Return");
    });
    at(300, [&] {
        check("row 2 learned, fast Enter returns it", last() == row2, last());
        type("hk4g4");
    });
    at(600, [&] {
        key("Tab");
        auto *l = list();
        if (l && l->totalSize() > 1) {
            clicked = l->candidateFromAll(1).text().toString();
            l->candidateFromAll(1).select(ic); // panel click
        }
    });
    at(200, [&] {
        check("panel click commits the row", !clicked.empty() && last() == clicked, last());
        type("hk4g4");
        key("Return");
    });
    at(300, [&] {
        check("clicked row learned", last() == clicked, last());
        type("su3");
    });
    at(600, [&] {
        key("Down");
        auto *l = list();
        check("homophones su3 with paging", l && l->totalSize() > 9, l ? std::to_string(l->totalSize()) : "none");
        key("equal"); // -/= page (macOS parity); Left/Right move the review focus
        l = list();
        check("page with =", l && l->globalCursorIndex() == 9 && l->currentPage() == 1,
              l ? std::to_string(l->globalCursorIndex()) : "none");
        key("Left"); // review: focus the character, list of its exact homophones stays open
        auto &p = ic->inputPanel();
        const Text &t = p.clientPreedit().toString().empty() ? p.preedit() : p.clientPreedit();
        bool hl = false;
        for (size_t i = 0; i < t.size(); i++)
            hl = hl || (t.formatAt(i) & TextFormatFlag::HighLight);
        check("review focus highlighted in the preedit", hl && list() && list()->totalSize() > 9, t.toString());
        key("Escape"); // close the list
        key("Escape"); // leave the focus
        key("Escape");
        // Red Line A: password field.
        commits.clear();
        handled.clear();
        ic->setCapabilityFlags(CapabilityFlags{CapabilityFlag::Password});
        type("su3cl3");
        key("Return");
    });
    at(400, [&] {
        bool any = false;
        for (bool h : handled)
            any = any || h;
        check("red line A: Password keys not handled", !any && commits.empty() && preedit().empty());
        handled.clear();
        ic->setCapabilityFlags(CapabilityFlags{CapabilityFlag::Sensitive});
        type("1234");
        any = false;
        for (bool h : handled)
            any = any || h;
        check("red line A: Sensitive keys not handled", !any && commits.empty());
        ic->setCapabilityFlags(CapabilityFlags{});
        type("184184");
        key("Return");
    });
    at(300, [&] {
        check("typing works after the password field", last() == "爸爸", last());
        // Audit 7817da1 P1-3: the app turns the field into a password field in place, with the
        // pause timer and a model request still pending and no key in between.
        commits.clear();
        type("su3cl3");
    });
    at(40, [&] {
        // Sensitive only: Fcitx5 itself re-activates the input method when Password changes, but not
        // for Sensitive, so only the addon's capability watcher catches this one.
        ic->setCapabilityFlags(CapabilityFlags{CapabilityFlag::Sensitive});
        check("in-place Sensitive flip clears the preedit at once", preedit().empty() && !list(), preedit());
    });
    at(600, [&] {
        check("no late result or commit into the sensitive field", preedit().empty() && !list() && commits.empty(),
              preedit());
        ic->setCapabilityFlags(CapabilityFlags{});
    });
    at(50, [&] {
        // taipo-settings writes config.json; Fcitx5 "reload config" re-reads it.
        std::string dir = std::string(std::getenv("XDG_CONFIG_HOME")) + "/taipo";
        std::filesystem::create_directories(dir);
        std::ofstream(dir + "/config.json") << R"({"orientation": "horizontal", "page_size": 5})";
        instance.reloadAddonConfig("taipo");
        type("su3");
    });
    at(600, [&] {
        key("Down");
        auto *l = list();
        check("config reload: horizontal, page size 5",
              l && l->layoutHint() == CandidateLayoutHint::Horizontal && l->pageSize() == 5);
        key("Escape");
    });
    at(100, [&] {
        check("escape clears", preedit().empty() && !ic->inputPanel().candidateList());
        instance.exit();
    });

    std::vector<std::unique_ptr<EventSourceTime>> timers;
    size_t next = 0;
    std::function<void()> schedule = [&] {
        if (next >= steps.size())
            return;
        Step s = steps[next++];
        timers.push_back(instance.eventLoop().addTimeEvent(CLOCK_MONOTONIC, now(CLOCK_MONOTONIC) + s.ms * 1000ull, 0,
                                                           [&, s](EventSourceTime *, uint64_t) {
                                                               s.f();
                                                               schedule();
                                                               return true;
                                                           }));
    };
    EventDispatcher dispatcher;
    dispatcher.attach(&instance.eventLoop());
    dispatcher.schedule([&] { schedule(); });
    instance.exec();
    std::printf("FAILS %d\n", fails);
    return fails ? 1 : 0;
}
