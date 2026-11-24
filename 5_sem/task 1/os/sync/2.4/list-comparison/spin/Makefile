CC = gcc
CFLAGS = -std=c11 -O2 -g -Wall -Wextra -pthread

all: list

list: main.c queue.c queue.h spinlock.c spinlock.h
	$(CC) $(CFLAGS) main.c queue.c spinlock.c -o list

check: list
	./list 100 1
	./list 1000 1
	./list 10000 1
	./list 100000 1

clean:
	rm -f list *.o

.PHONY: all check clean
