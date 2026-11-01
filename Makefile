# Makefile for xnutop — live system, memory, CPU, process and network monitor

CC      ?= clang
CFLAGS  ?= -std=c99 -Wall -Wextra -O2
LDLIBS  := -framework Foundation -framework CoreServices -framework IOKit -framework CoreFoundation -lpthread
TARGET  := xnutop
SRC     := main.m netmon.c

.PHONY: all clean run

all: $(TARGET)

$(TARGET): $(SRC) netmon.h
	$(CC) $(CFLAGS) -o $@ $(SRC) $(LDLIBS)
	ln -sf $(TARGET) xnumemtop

run: $(TARGET)
	./$(TARGET)

clean:
	rm -f $(TARGET) xnumemtop *.o
