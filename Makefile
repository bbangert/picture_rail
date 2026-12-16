# Builds the programs that look at photos (c_src/) into priv/, for the host or
# the frame. elixir_make runs it, with Nerves' compiler when building firmware.
#
# Mix links priv/ into every target's build, so what's in priv/ is whichever
# target's was built last: they're built apart, and copied on each compile.
PROGRAMS = faces crops
BUILT = $(PROGRAMS:%=$(MIX_APP_PATH)/obj/%)

CFLAGS ?= -O2 -Wall
# -O3 and -ffast-math let the compiler use the processor's vector unit.
CFLAGS += -std=gnu11 -O3 -ffast-math

all: $(BUILT)
	@for p in $(PROGRAMS); do \
	  cmp -s $(MIX_APP_PATH)/obj/$$p priv/$$p || \
	    { rm -f priv/$$p; cp $(MIX_APP_PATH)/obj/$$p priv/$$p; }; \
	done

$(MIX_APP_PATH)/obj/%: c_src/%.c c_src/net.h Makefile
	@mkdir -p $(@D)
	$(CC) $(CFLAGS) -o $@ $< $(LDFLAGS) -lm

clean:
	rm -f $(BUILT) $(PROGRAMS:%=priv/%)

.PHONY: all clean
