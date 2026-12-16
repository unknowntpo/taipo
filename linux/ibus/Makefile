# Native IBus engine. Headers come from pkg-config when ibus-1.0 is installed; otherwise from an
# extracted sysroot (apt download libibus-1.0-dev libglib2.0-dev && dpkg-deb -x … $(SYSROOT)), no sudo.
#   make SYSROOT=$HOME/taipo-build/sysroot CORE=../rust/target/release
SYSROOT ?=
CORE ?= ../rust/target/release
LIBDIR ?= /usr/lib/x86_64-linux-gnu
OUT ?= taipo-ibus-engine
CC ?= cc

ifeq ($(SYSROOT),)
IBUS_CFLAGS := $(shell pkg-config --cflags ibus-1.0)
IBUS_LIBS := $(shell pkg-config --libs ibus-1.0 gio-unix-2.0)
else
IBUS_CFLAGS := -I$(SYSROOT)/usr/include/ibus-1.0 -I$(SYSROOT)/usr/include/glib-2.0 \
  -I$(SYSROOT)$(LIBDIR)/glib-2.0/include -I$(SYSROOT)/usr/include/gio-unix-2.0
IBUS_LIBS := $(LIBDIR)/libibus-1.0.so.5 $(LIBDIR)/libgio-2.0.so.0 $(LIBDIR)/libgobject-2.0.so.0 $(LIBDIR)/libglib-2.0.so.0
endif

CFLAGS ?= -O2 -g0
CFLAGS += -std=c11 -D_GNU_SOURCE -Wall -Wextra -Werror -fstack-protector-strong -D_FORTIFY_SOURCE=2 \
  -ffile-prefix-map=$(CURDIR)=. -I../rust/taipo-core/include $(IBUS_CFLAGS)
# libtaipo_core.so is installed next to the engine under <root>/lib.
LDFLAGS += -Wl,-z,relro,-z,now -Wl,--as-needed -Wl,-rpath,'$$ORIGIN/../lib' -Wl,--build-id=none

$(OUT): taipo-ibus-engine.c ../rust/taipo-core/include/taipo_core.h
	$(CC) $(CFLAGS) -o $@ taipo-ibus-engine.c -L$(CORE) -ltaipo_core $(IBUS_LIBS) $(LDFLAGS)

clean:
	rm -f $(OUT)
.PHONY: clean
