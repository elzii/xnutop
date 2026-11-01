# Makefile for xnumemtop — live volume, memory, CPU and process monitor

CC      ?= clang
CFLAGS  ?= -std=c99 -Wall -Wextra -O2
LDLIBS  := -framework Foundation -framework CoreServices -framework IOKit -framework CoreFoundation
TARGET  := xnumemtop
SRC     := main.m

.PHONY: all clean run

all: $(TARGET)

$(TARGET): $(SRC)
	$(CC) $(CFLAGS) -o $@ $(SRC) $(LDLIBS)

run: $(TARGET)
	./$(TARGET)

clean:
	rm -f $(TARGET)
