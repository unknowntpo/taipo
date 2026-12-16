"""Port of PureDigitAndHomophoneTests.pureDigitVerbatimGuard + bare ASCII / verbatim-first rules."""
import pytest

from taipo_linux import guards


def test_table_has_35_syllables():
    assert len(guards.PURE_DIGIT_SYLLABLES) == 35


@pytest.mark.parametrize("s", ["0912345678", "0911222333", "0988712903", "0919842310", "0987654321",
                               "0912-345-678", "02-2345-6789", "2026", "482910"])
def test_protected(s):
    assert guards.is_protected_digits(s)


@pytest.mark.parametrize("s", ["", "184184", "28604", "284", "184", "56", "54", "g4", "u4", "ji3", "2", "11",
                               "18", "-4", "-3", "-6", "284-4", "193-4", "56-6", "184-4184", "-", "284-"])
def test_not_protected(s):
    assert not guards.is_protected_digits(s)


@pytest.mark.parametrize("s,want", [("rex", True), (" npm ", True), ("你好", False), ("git push", False),
                                    ("a好", False), (" ", True)])
def test_bare_ascii(s, want):
    assert guards.is_bare_single_token_ascii(s) is want


@pytest.mark.parametrize("s,want", [("/catchup", True), ("https://taipo.dev/x", True), ("www.example.com", True),
                                    ("me@example.com", True), ("/4", False), ("su3cl3", False), ("/", False),
                                    ("ji3m/4", False)])
def test_verbatim_first(s, want):
    assert guards.is_verbatim_first(s) is want


def test_short_auto_learnable():
    assert guards.is_short_auto_learnable("su3cl3", "你好")
    assert not guards.is_short_auto_learnable("ji3m/4 npm 5j; wl4ru04", "我用 npm 裝套件")
    assert not guards.is_short_auto_learnable("", "x")
