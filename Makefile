# Makefile for xnutop — live system, memory, CPU, process and network monitor

CC      ?= clang
CFLAGS  ?= -std=c99 -Wall -Wextra -O2
LDLIBS  := -framework Foundation -framework CoreServices -framework IOKit -framework CoreFoundation -framework IOBluetooth -lpthread
TARGET  := xnutop
SRC     := main.m netmon.c bluetooth.m

.PHONY: all clean run

all: $(TARGET)

$(TARGET): $(SRC) netmon.h bluetooth.h
	$(CC) $(CFLAGS) -o $@ $(SRC) $(LDLIBS)
	ln -sf $(TARGET) xnumemtop

run: $(TARGET)
	./$(TARGET)

clean:
	rm -f $(TARGET) xnumemtop *.o
