// TaipoSession: the Fcitx5-free part of the addon. Owns one TaipoCore (one per InputContext) and
// turns its state into a plain snapshot the engine renders. Unit-tested in tests/test_session.cpp
// with the core's synchronous test driver. Apache-2.0.
#pragma once

#include <cstdint>
#include <string>
#include <vector>

#include "taipo_core.h"

namespace taipo {

struct Snapshot {
    std::vector<std::string> commits; // in order; commit these first
    std::string preedit;
    // Review mode: the focused segment / character as UTF-8 byte offsets [focusStart, focusEnd) in
    // preedit (empty range during a retype in place). hasFocus is false outside review.
    bool hasFocus = false;
    size_t focusStart = 0, focusEnd = 0;
    std::vector<std::string> candidates;
    unsigned cursor = 0; // global index into candidates
    bool visible = false;
    std::string aux;
    unsigned pageSize = 9;
    bool horizontal = false;
    uint32_t changes = 0; // TAIPO_CHANGED_* bits
};

// Map an X keysym name + unicode to the core's key call. `secure` comes from the input context
// capability (Password or Sensitive): Red Line A, the key is never seen by the composer.
class Session {
public:
    explicit Session(TaipoCore *core); // takes ownership
    ~Session();
    Session(const Session &) = delete;
    Session &operator=(const Session &) = delete;

    bool key(const std::string &name, uint32_t unicode, uint32_t mods, bool release, bool secure);
    // The field became (or stopped being) a password / sensitive field without a key, e.g. the
    // app flipped the capability in place. Entering secure mode drops the preedit, candidates,
    // pending inference, an armed voice hold, a recording and a pending transcript at once.
    void setSecure(bool on);
    // `secure` is re-read from the input context right before each call, so a stale flag can
    // never commit a candidate or apply a late result into a password field.
    bool select(unsigned globalIndex, bool secure);
    void focusIn();
    void reset();
    uint32_t dispatch(bool secure);
    Snapshot take(); // drains commits and change bits
    TaipoCore *core() const { return core_; }

    static unsigned pageOf(unsigned cursor, unsigned pageSize) { return pageSize ? cursor / pageSize : 0; }

private:
    TaipoCore *core_;
    uint32_t pending_ = 0;
};

// Byte offset of code point `chars` in UTF-8 `s` (clamped to the end).
size_t utf8Offset(const std::string &s, size_t chars);

// Printable ASCII only: the composer buffers Zhuyin keys and English letters, nothing else.
inline uint32_t printable(uint32_t u) { return (u >= 0x20 && u <= 0x7e) ? u : 0; }

} // namespace taipo
