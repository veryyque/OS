CC = gcc
CFLAGS = -std=c11 -Wall -Wextra -pthread

proxy: proxy.c cache.c cache.h
	$(CC) $(CFLAGS) proxy.c cache.c -o proxy -lcurl

clean:
	rm -f proxy

.PHONY: clean
