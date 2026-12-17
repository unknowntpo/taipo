// Fcitx5 adapter: maps Fcitx5 events to taipo_core and the core state to the input panel.
// Every typing rule lives in the Rust core (shared with the IBus engine and the JSON contract).
// Apache-2.0.
#include "taipo.h"

#include <cstdlib>
#include <string>

#include <fcitx-utils/key.h>
#include <fcitx-utils/log.h>
#include <fcitx/candidatelist.h>
#include <fcitx/inputcontext.h>
#include <fcitx/inputcontextmanager.h>
#include <fcitx/inputpanel.h>
#include <fcitx/text.h>
#include <fcitx/userinterface.h>

#ifndef TAIPO_ROOT_DEFAULT
#define TAIPO_ROOT_DEFAULT "/usr/lib/taipo"
#endif

namespace taipo {
namespace {

class Word final : public fcitx::CandidateWord {
public:
    Word(Engine *engine, unsigned index, std::string text)
        : fcitx::CandidateWord(fcitx::Text(std::move(text))), engine_(engine), index_(index) {}
    void select(fcitx::InputContext *ic) const override { engine_->select(ic, index_); }

private:
    Engine *engine_;
    unsigned index_;
};

uint32_t mods(fcitx::KeyStates s) {
    uint32_t m = 0;
    if (s.test(fcitx::KeyState::Shift))
        m |= TAIPO_MOD_SHIFT;
    if (s.test(fcitx::KeyState::Ctrl))
        m |= TAIPO_MOD_CTRL;
    if (s.test(fcitx::KeyState::Alt))
        m |= TAIPO_MOD_ALT;
    if (s.test(fcitx::KeyState::Super) || s.test(fcitx::KeyState::Super2) || s.test(fcitx::KeyState::Hyper))
        m |= TAIPO_MOD_SUPER;
    return m;
}

const fcitx::KeyList &selectionKeys() {
    static const fcitx::KeyList keys = {fcitx::Key(FcitxKey_1), fcitx::Key(FcitxKey_2), fcitx::Key(FcitxKey_3),
                                        fcitx::Key(FcitxKey_4), fcitx::Key(FcitxKey_5), fcitx::Key(FcitxKey_6),
                                        fcitx::Key(FcitxKey_7), fcitx::Key(FcitxKey_8), fcitx::Key(FcitxKey_9)};
    return keys;
}

} // namespace

Session *State::session() {
    if (!session_ && engine_->service())
        session_ = std::make_unique<Session>(taipo_core_new(engine_->service()));
    return session_.get();
}

Engine::Engine(fcitx::Instance *instance)
    : instance_(instance), factory_([this](fcitx::InputContext &ic) { return new State(this, &ic); }) {
    const char *root = std::getenv("TAIPO_ROOT");
    const char *th = std::getenv("TAIPO_K2T_THREADS");
    service_ = taipo_service_new(root && *root ? root : TAIPO_ROOT_DEFAULT, th ? std::atoi(th) : 2);
    if (!service_) {
        FCITX_ERROR() << "taipo: cannot start the core";
        return;
    }
    if (!taipo_service_model_loaded(service_))
        FCITX_WARN() << "taipo: typing model not loaded; learned rows, homophones and raw keys only";
    instance_->inputContextManager().registerProperty("taipoState", &factory_);
    wake_ = instance_->eventLoop().addIOEvent(taipo_service_fd(service_), fcitx::IOEventFlag::In,
                                              [this](fcitx::EventSourceIO *, int, fcitx::IOEventFlags) { return onWake(); });
    // Red Line A without a key: an app can turn a field into a password field in place.
    watchers_.push_back(instance_->watchEvent(fcitx::EventType::InputContextCapabilityChanged,
                                              fcitx::EventWatcherPhase::Default, [this](fcitx::Event &e) {
                                                  capabilityChanged(static_cast<fcitx::InputContextEvent &>(e).inputContext());
                                              }));
}

void Engine::capabilityChanged(fcitx::InputContext *ic) {
    State *st = state(ic);
    if (!st->hasSession())
        return;
    Session *s = st->session();
    bool secure = isSecure(ic->capabilityFlags());
    if ((taipo_core_is_secure(s->core()) != 0) != secure) {
        s->setSecure(secure);
        update(ic, s);
    }
}

Engine::~Engine() {
    watchers_.clear();
    wake_.reset();
    // Addon unload (Fcitx5 exit): join the core's threads and end + reap the voice helper. States
    // and their cores are released later with the property factory; a core may outlive the service.
    if (service_)
        taipo_service_free(service_);
    service_ = nullptr;
}

bool Engine::onWake() {
    taipo_service_drain(service_);
    instance_->inputContextManager().foreach([this](fcitx::InputContext *ic) {
        State *st = state(ic);
        if (st->hasSession()) {
            Session *s = st->session();
            if (s->dispatch(isSecure(ic->capabilityFlags())))
                update(ic, s);
        }
        return true;
    });
    return true;
}

void Engine::keyEvent(const fcitx::InputMethodEntry &, fcitx::KeyEvent &event) {
    Session *s = state(event.inputContext())->session();
    if (!s)
        return;
    const fcitx::Key &k = event.rawKey();
    std::string name = fcitx::Key::keySymToString(k.sym(), fcitx::KeyStringFormat::Portable);
    bool secure = isSecure(event.inputContext()->capabilityFlags());
    bool used = s->key(name, fcitx::Key::keySymToUnicode(k.sym()), mods(k.states()), event.isRelease(), secure);
    update(event.inputContext(), s);
    if (used)
        event.filterAndAccept();
}

void Engine::activate(const fcitx::InputMethodEntry &, fcitx::InputContextEvent &event) {
    if (Session *s = state(event.inputContext())->session()) {
        s->setSecure(isSecure(event.inputContext()->capabilityFlags()));
        s->focusIn(); // re-reads config.json (taipo-settings)
        update(event.inputContext(), s);
    }
}

void Engine::deactivate(const fcitx::InputMethodEntry &entry, fcitx::InputContextEvent &event) { reset(entry, event); }

void Engine::reset(const fcitx::InputMethodEntry &, fcitx::InputContextEvent &event) {
    State *st = state(event.inputContext());
    if (st->hasSession()) {
        st->session()->reset();
        update(event.inputContext(), st->session());
    }
}

void Engine::reloadConfig() {
    instance_->inputContextManager().foreach([this](fcitx::InputContext *ic) {
        State *st = state(ic);
        if (st->hasSession())
            st->session()->focusIn();
        return true;
    });
}

void Engine::select(fcitx::InputContext *ic, unsigned globalIndex) {
    if (Session *s = state(ic)->session()) {
        s->select(globalIndex, isSecure(ic->capabilityFlags()));
        update(ic, s);
    }
}

void Engine::update(fcitx::InputContext *ic, Session *s) {
    Snapshot snap = s->take();
    for (const auto &c : snap.commits)
        ic->commitString(c);
    auto &panel = ic->inputPanel();
    panel.reset();
    if (!snap.preedit.empty()) {
        fcitx::Text t;
        if (snap.hasFocus) {
            // Review mode: highlight the focused segment / character; the cursor sits after it.
            const std::string &p = snap.preedit;
            t.append(p.substr(0, snap.focusStart), fcitx::TextFormatFlag::Underline);
            t.append(p.substr(snap.focusStart, snap.focusEnd - snap.focusStart),
                     fcitx::TextFormatFlags{fcitx::TextFormatFlag::Underline, fcitx::TextFormatFlag::HighLight});
            t.append(p.substr(snap.focusEnd), fcitx::TextFormatFlag::Underline);
            t.setCursor(static_cast<int>(snap.focusEnd));
        } else {
            t.append(snap.preedit, fcitx::TextFormatFlag::Underline);
            t.setCursor(static_cast<int>(snap.preedit.size()));
        }
        if (ic->capabilityFlags().test(fcitx::CapabilityFlag::Preedit))
            panel.setClientPreedit(t);
        else
            panel.setPreedit(t);
    }
    if (snap.visible && !snap.candidates.empty()) {
        auto list = std::make_unique<fcitx::CommonCandidateList>();
        list->setPageSize(static_cast<int>(snap.pageSize));
        list->setLayoutHint(snap.horizontal ? fcitx::CandidateLayoutHint::Horizontal : fcitx::CandidateLayoutHint::Vertical);
        list->setSelectionKey(selectionKeys());
        for (unsigned i = 0; i < snap.candidates.size(); i++)
            list->append<Word>(this, i, snap.candidates[i]);
        list->setGlobalCursorIndex(static_cast<int>(snap.cursor));
        list->setPage(static_cast<int>(Session::pageOf(snap.cursor, snap.pageSize)));
        list->setGlobalCursorIndex(static_cast<int>(snap.cursor));
        panel.setCandidateList(std::move(list));
    }
    if (!snap.aux.empty())
        panel.setAuxUp(fcitx::Text(snap.aux));
    ic->updatePreedit();
    ic->updateUserInterface(fcitx::UserInterfaceComponent::InputPanel);
}

} // namespace taipo

FCITX_ADDON_FACTORY(taipo::Factory)
