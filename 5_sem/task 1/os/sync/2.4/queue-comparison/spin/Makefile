CC = gcc
CFLAGS = -std=c11 -O2 -g -Wall -Wextra -pthread
TARGETS = queue-1000 queue-10000 queue-100000 queue-1000000 queue-different-cpu queue-no-yield queue-sleep-1000 queue-sleep-10000 queue-sleep-100000 queue-sleep-1000000 queue-sleep-different-cpu queue-sleep-no-yield

all: $(TARGETS)

$(TARGETS): %: %.c queue.c queue.h spinlock.c spinlock.h
	$(CC) $(CFLAGS) queue.c spinlock.c $< -o $@

measure: all
	mkdir -p results
	@set -e; for target in $(TARGETS); do \
		echo "Running $$target"; \
		/usr/bin/time -v -o results/$$target.time ./$$target > results/$$target.log 2>&1; \
		tail -n 2 results/$$target.log; \
	done

clean:
	rm -f $(TARGETS) *.o

.PHONY: all measure clean
