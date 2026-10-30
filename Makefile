# Makefile for xnumemtop — live volume and memory usage monitor

CC      ?= clang
CFLAGS  ?= -std=c99 -Wall -Wextra -O2
LDLIBS  := -framework Foundation -framework CoreServices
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
