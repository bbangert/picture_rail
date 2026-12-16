# Builds the face finder (c_src/faces.c) into priv/, for the host or the
# frame. elixir_make runs it, with Nerves' compiler when building firmware.
#
# Mix links priv/ into every target's build, so priv/faces is whichever
# target's was built last: it's built apart, and copied on each compile.
BUILT = $(MIX_APP_PATH)/obj/faces

CFLAGS ?= -O2 -Wall
# -O3 and -ffast-math let the compiler use the processor's vector unit.
CFLAGS += -std=gnu11 -O3 -ffast-math

all: $(BUILT)
	@cmp -s $(BUILT) priv/faces || { rm -f priv/faces; cp $(BUILT) priv/faces; }

$(BUILT): c_src/faces.c Makefile
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) -o $@ c_src/faces.c $(LDFLAGS) -lm

clean:
	rm -f $(BUILT) priv/faces

.PHONY: all clean
