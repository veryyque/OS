#ifndef CACHE_H
#define CACHE_H

#include <stddef.h>

int send_all(int fd, const char *data, size_t size);
void serve_url(int client, const char *url);

#endif
