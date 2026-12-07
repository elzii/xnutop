# Makefile for xnutop — live system, memory, CPU, process and network monitor

CC      ?= clang
CFLAGS  ?= -std=c99 -Wall -Wextra -O2 -DXNU_INFO_EMBEDDED
LDLIBS  := -framework Foundation -framework CoreServices -framework IOKit -framework CoreFoundation -framework IOBluetooth -framework CoreBluetooth -framework OSLog -framework SystemConfiguration -framework Metal -framework CoreGraphics -framework CoreAudio -lpthread
TARGET  := xnutop
SRC     := main.m netmon.c bluetooth.m xnu_info.m

PREFIX  ?= $(HOME)/.bin
BINDIR  ?= $(PREFIX)/compiled
DESTDIR ?=


.PHONY: all clean run

all: $(TARGET)

$(TARGET): $(SRC) netmon.h bluetooth.h xnu_info.h
	$(CC) $(CFLAGS) -o $@ $(SRC) $(LDLIBS)
	# ln -sf $(TARGET) xnumemtop

run: $(TARGET)
	./$(TARGET)


install: all
	install -d "$(DESTDIR)$(BINDIR)"
	install -m 755 $(TARGET) "$(DESTDIR)$(BINDIR)/$(TARGET)"


clean:
	rm -f $(TARGET) xnumemtop *.o
