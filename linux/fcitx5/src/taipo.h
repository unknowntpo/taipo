// Fcitx5 input method engine for Taipo on libtaipo_core. Apache-2.0.
#pragma once

#include <memory>
#include <vector>

#include <fcitx-utils/capabilityflags.h>
#include <fcitx-utils/event.h>
#include <fcitx/addonfactory.h>
#include <fcitx/addonmanager.h>
#include <fcitx/event.h>
#include <fcitx/inputcontextproperty.h>
#include <fcitx/inputmethodengine.h>
#include <fcitx/instance.h>

#include "caps.h"
#include "session.h"

namespace taipo {

class Engine;

class State final : public fcitx::InputContextProperty {
public:
    State(Engine *engine, fcitx::InputContext *ic) : engine_(engine), ic_(ic) {}
    Session *session(); // created on first use
    bool hasSession() const { return session_ != nullptr; }
    fcitx::InputContext *ic() const { return ic_; }

private:
    Engine *engine_;
    fcitx::InputContext *ic_;
    std::unique_ptr<Session> session_;
};

class Engine final : public fcitx::InputMethodEngineV2 {
public:
    explicit Engine(fcitx::Instance *instance);
    ~Engine() override;

    void keyEvent(const fcitx::InputMethodEntry &entry, fcitx::KeyEvent &event) override;
    void activate(const fcitx::InputMethodEntry &entry, fcitx::InputContextEvent &event) override;
    void deactivate(const fcitx::InputMethodEntry &entry, fcitx::InputContextEvent &event) override;
    void reset(const fcitx::InputMethodEntry &entry, fcitx::InputContextEvent &event) override;
    void reloadConfig() override;

    TaipoService *service() const { return service_; }
    void select(fcitx::InputContext *ic, unsigned globalIndex);
    // Render the session's state into the input panel of `ic`.
    void update(fcitx::InputContext *ic, Session *s);

private:
    State *state(fcitx::InputContext *ic) { return ic->propertyFor(&factory_); }
    bool onWake();
    void capabilityChanged(fcitx::InputContext *ic);

    fcitx::Instance *instance_;
    TaipoService *service_ = nullptr;
    fcitx::FactoryFor<State> factory_;
    std::unique_ptr<fcitx::EventSourceIO> wake_;
    std::vector<std::unique_ptr<fcitx::HandlerTableEntry<fcitx::EventHandler>>> watchers_;
};

class Factory final : public fcitx::AddonFactory {
public:
    fcitx::AddonInstance *create(fcitx::AddonManager *manager) override { return new Engine(manager->instance()); }
};

} // namespace taipo
