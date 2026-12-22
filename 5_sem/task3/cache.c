#include <curl/curl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <stdint.h>
#include "cache.h"

#define CACHE_LIMIT (5LU * 1024 * 1024 * 1024)

typedef struct block {
    struct block *next;
    size_t size;
    char data[];
} block_t;

typedef struct entry {
    char *url;
    block_t *first;
    block_t *last;
    int done; //загрузка закончилась/нет
    int failed; //загрузка успешно/нет закончилась
    int readers;
    int in_headers;  //используется только потоком загрузки!! - нужно сохранять заголовки/нет
    pthread_mutex_t mutex; //защита конкретной записи
    pthread_cond_t changed;
    struct entry *next;
} entry_t;

static entry_t *cache = NULL;
static size_t cache_size = 0;
static pthread_mutex_t size_mutex = PTHREAD_MUTEX_INITIALIZER; //защита только cache_size
static pthread_rwlock_t cache_lock = PTHREAD_RWLOCK_INITIALIZER; //защита списка записей

static void free_entry(entry_t *entry) {
    size_t freed = 0;
    block_t *block = entry->first;
    while (block) {
        block_t *next = block->next;
        size_t block_size = sizeof(*block) + block->size;
        free(block);
        freed += block_size;
        block = next;
    }
    pthread_mutex_lock(&size_mutex);
    cache_size -= freed;
    pthread_mutex_unlock(&size_mutex);
    pthread_cond_destroy(&entry->changed);
    pthread_mutex_destroy(&entry->mutex);
    free(entry->url);
    free(entry);
}

static int evict_entry(void) {
    entry_t **oldest = NULL;
    for (entry_t **link = &cache; *link; link = &(*link)->next) {
        entry_t *entry = *link;
        pthread_mutex_lock(&entry->mutex);
        if (entry->done && entry->readers == 0)
            oldest = link;
        pthread_mutex_unlock(&entry->mutex);
    }

    if (!oldest)
        return 0;

    entry_t *entry = *oldest;
    *oldest = entry->next;
    free_entry(entry);
    return 1;
}

static size_t save_block(entry_t *entry, const char *data, size_t size, int status_line) {
    block_t *block;
    if (size == 0 || size > CACHE_LIMIT - sizeof(*block))
        return 0;
    size_t block_size = sizeof(*block) + size;

    pthread_mutex_lock(&size_mutex);
    if (block_size > CACHE_LIMIT - cache_size) {
        pthread_mutex_unlock(&size_mutex);
        pthread_rwlock_wrlock(&cache_lock);
        pthread_mutex_lock(&size_mutex);
        while (block_size > CACHE_LIMIT - cache_size) {
            pthread_mutex_unlock(&size_mutex);
            if (!evict_entry()) {
                pthread_rwlock_unlock(&cache_lock);
                return 0;
            }
            pthread_mutex_lock(&size_mutex);
        }
        pthread_rwlock_unlock(&cache_lock);
    }
    cache_size += block_size;
    pthread_mutex_unlock(&size_mutex);

    block = malloc(block_size);
    if (!block) {
        pthread_mutex_lock(&size_mutex);
        cache_size -= block_size;
        pthread_mutex_unlock(&size_mutex);
        return 0;
    }
    block->size = size;
    block->next = NULL;
    memcpy(block->data, data, size);
    if (status_line)
        memcpy(block->data, "HTTP/1.0", 8);

    pthread_mutex_lock(&entry->mutex);
    if (entry->last)
        entry->last->next = block;
    else
        entry->first = block;
    entry->last = block;
    pthread_cond_broadcast(&entry->changed);
    pthread_mutex_unlock(&entry->mutex);
    return size;
}

static size_t save_body(char *data, size_t size, size_t count, void *arg) {
    return save_block(arg, data, size * count, 0);
}

static size_t save_header(char *line, size_t size, size_t count, void *arg) {
    entry_t *entry = arg;
    size_t n = size * count;
    int status_line = n >= 12 && memcmp(line, "HTTP/1.", 7) == 0;
    if (status_line)
        entry->in_headers = line[9] != '1';  //пропускаю промежуточные ответы 1xx
    if (!entry->in_headers)
        return n;
    //libcurl снимает chunked-кодирование, клиент читает тело до закрытия сокета
    if ((n >= 18 && strncasecmp(line, "Transfer-Encoding:", 18) == 0) ||
        (n >= 11 && strncasecmp(line, "Connection:", 11) == 0) ||
        (n >= 8 && strncasecmp(line, "Trailer:", 8) == 0))
        return n;
    if (n == 2 && memcmp(line, "\r\n", 2) == 0)
        entry->in_headers = 0;
    return save_block(entry, line, n, status_line);
}

static void *download(void *arg) {
    entry_t *entry = arg;
    CURL *curl = curl_easy_init(); //easy handle объект
    CURLcode result = CURLE_FAILED_INIT;
    long status = 0; //код ответа сервера
    if (curl) {
        curl_easy_setopt(curl, CURLOPT_URL, entry->url); //устанавливаю адрес куда отправлять запрос
        curl_easy_setopt(curl, CURLOPT_PROXY, ""); //отключаю сторонние прокси
        curl_easy_setopt(curl, CURLOPT_HTTP_VERSION, CURL_HTTP_VERSION_1_0);
        curl_easy_setopt(curl, CURLOPT_NOSIGNAL, 1L); //запрет отправки сигналов процессу от либкерла
        curl_easy_setopt(curl, CURLOPT_HEADERFUNCTION, save_header); 
        curl_easy_setopt(curl, CURLOPT_HEADERDATA, entry);
        curl_easy_setopt(curl, CURLOPT_WRITEFUNCTION, save_body);
        curl_easy_setopt(curl, CURLOPT_WRITEDATA, entry);
        result = curl_easy_perform(curl); 
        if (result != CURLE_OK) {
            fprintf(stderr, "Download error: %s (code %d)\n", curl_easy_strerror(result), result);
        }
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
        curl_easy_cleanup(curl);
    }

    int failed = result != CURLE_OK || status != 200;
    if (failed)
        pthread_rwlock_wrlock(&cache_lock);

    pthread_mutex_lock(&entry->mutex);
    entry->done = 1;
    entry->failed = failed;
    if (failed) {
        entry_t **link = &cache;
        while (*link != entry)
            link = &(*link)->next;
        *link = entry->next;
    }
    pthread_cond_broadcast(&entry->changed);
    int remove = failed && entry->readers == 0;
    pthread_mutex_unlock(&entry->mutex);

    if (remove)
        free_entry(entry);
    if (failed)
        pthread_rwlock_unlock(&cache_lock);
    return NULL;
}

static entry_t *get_entry(const char *url) {
    pthread_rwlock_rdlock(&cache_lock);
    entry_t *entry;
    for (entry = cache; entry; entry = entry->next) {
        if (strcmp(entry->url, url) == 0)
            break;
    }
    if (!entry) {
        pthread_rwlock_unlock(&cache_lock);
        pthread_rwlock_wrlock(&cache_lock);
        for (entry = cache; entry; entry = entry->next) {
            if (strcmp(entry->url, url) == 0)
                break;
        }
    }

    if (entry) {
        pthread_mutex_lock(&entry->mutex);
        entry->readers++;
        pthread_mutex_unlock(&entry->mutex);
        pthread_rwlock_unlock(&cache_lock);
        printf("CACHE HIT: %s\n", url);
        return entry;
    }

    printf("CACHE MISS: %s\n", url);
    entry = calloc(1, sizeof(*entry));
    if (!entry) {
        pthread_rwlock_unlock(&cache_lock);
        return NULL;
    }
    entry->url = strdup(url);
    if (!entry->url || pthread_mutex_init(&entry->mutex, NULL) != 0) {
        free(entry->url);
        free(entry);
        pthread_rwlock_unlock(&cache_lock);
        return NULL;
    }
    if (pthread_cond_init(&entry->changed, NULL) != 0) {
        pthread_mutex_destroy(&entry->mutex);
        free(entry->url);
        free(entry);
        pthread_rwlock_unlock(&cache_lock);
        return NULL;
    }
    entry->readers = 1;
    entry->next = cache;
    cache = entry;
    pthread_t thread;
    if (pthread_create(&thread, NULL, download, entry) != 0) {
        cache = entry->next;
        free_entry(entry);
        pthread_rwlock_unlock(&cache_lock);
        return NULL;
    }
    pthread_detach(thread);
    pthread_rwlock_unlock(&cache_lock);
    return entry;
}

void serve_url(int client, const char *url) {
    entry_t *entry = get_entry(url);
    if (!entry) {
        const char *reply = "HTTP/1.0 503 Service Unavailable\r\n\r\n";
        send_all(client, reply, strlen(reply));
        return;
    }
    pthread_mutex_lock(&entry->mutex);
    block_t *last_sent = NULL;
    while (1) {
        block_t *block;
        if (last_sent != NULL)
            block = last_sent->next;
        else
            block = entry->first;
        if (!block) {
            if (entry->done)
                break;
            pthread_cond_wait(&entry->changed, &entry->mutex); //поток в состоянии ожидания пока данные скачиваются
            continue;
        }
        
        pthread_mutex_unlock(&entry->mutex); //чтобы другие потоки могли работать с кэшем во время отправки
        int err = send_all(client, block->data, block->size);
        pthread_mutex_lock(&entry->mutex);
        if (err < 0)
            break;
        last_sent = block;
    }
    int empty = entry->done && !entry->first;
    entry->readers--;
    int remove = entry->failed && entry->readers == 0;
    pthread_mutex_unlock(&entry->mutex);
    if (remove)
        free_entry(entry);

    if (empty) {
        const char *reply = "HTTP/1.0 502 Bad Gateway\r\n\r\n";
        send_all(client, reply, strlen(reply));
    }
}
