#include <curl/curl.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <stdio.h>
#include <stdint.h>
#include "cache.h"

#define CACHE_LIMIT (100 * 1024 * 1024)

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
    pthread_cond_t changed;
    struct entry *next;
} entry_t;

static entry_t *cache = NULL;
static size_t cache_size = 0;
static pthread_mutex_t mutex = PTHREAD_MUTEX_INITIALIZER; //глобальная иниц мьютекса

static void free_entry(entry_t *entry) {
    block_t *block = entry->first;
    while (block) {
        block_t *next = block->next;
        size_t block_size = sizeof(*block) + block->size;
        free(block);
        cache_size -= block_size;
        block = next;
    }
    pthread_cond_destroy(&entry->changed);
    free(entry->url);
    free(entry);
}

//ставлю новые записи в начало и удаляю самые старые
static int evict_entry(void) {
    entry_t **oldest = NULL;
    for (entry_t **link = &cache; *link; link = &(*link)->next) {
        if ((*link)->done && (*link)->readers == 0)
            oldest = link;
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

    pthread_mutex_lock(&mutex);
    while (block_size > CACHE_LIMIT - cache_size) {
        if (!evict_entry()) {
            pthread_mutex_unlock(&mutex);
            return 0;
        }
    }
    //резерв место в кэше до выделения памяти
    cache_size += block_size;
    pthread_mutex_unlock(&mutex);

    block = malloc(block_size);
    if (!block) {
        pthread_mutex_lock(&mutex);
        cache_size -= block_size;
        pthread_mutex_unlock(&mutex);
        return 0;
    }
    block->size = size;
    block->next = NULL;
    memcpy(block->data, data, size);
    if (status_line)
        memcpy(block->data, "HTTP/1.0", 8);

    pthread_mutex_lock(&mutex);
    if (entry->last)
        entry->last->next = block;
    else
        entry->first = block;
    entry->last = block;
    pthread_cond_broadcast(&entry->changed);
    pthread_mutex_unlock(&mutex);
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
        curl_easy_getinfo(curl, CURLINFO_RESPONSE_CODE, &status);
        curl_easy_cleanup(curl);
    }

    pthread_mutex_lock(&mutex);
    entry->done = 1;
    entry->failed = result != CURLE_OK || status != 200;
    if (entry->failed) {
        //удаляю запись из списка если ошибка загрузки
        entry_t **link = &cache;
        while (*link != entry)
            link = &(*link)->next;
        *link = entry->next;
    }
    pthread_cond_broadcast(&entry->changed); //уведомление клиентов о завершении загрузки
    if (entry->failed && entry->readers == 0)
        free_entry(entry);
    pthread_mutex_unlock(&mutex);
    return NULL;
}

//вызывается под мьютексом: два клиента не запустят две загрузки одного URL
static entry_t *get_entry(const char *url) {
    for (entry_t *entry = cache; entry; entry = entry->next) {
        if (strcmp(entry->url, url) == 0) {
            printf("CACHE HIT: %s\n", url);
            return entry;
        }
    }

    printf("CACHE MISS: %s\n", url);

    entry_t *entry = calloc(1, sizeof(*entry));
    if (!entry)
        return NULL;
    entry->url = strdup(url);
    if (!entry->url || pthread_cond_init(&entry->changed, NULL) != 0) {
        free(entry->url);
        free(entry);
        return NULL;
    }
    pthread_t thread;
    if (pthread_create(&thread, NULL, download, entry) != 0) { //создание потока записи
        free_entry(entry);
        return NULL;
    }
    pthread_detach(thread);
    entry->next = cache; //добавляю новую запись в начало кэша
    cache = entry;
    return entry;
}

void serve_url(int client, const char *url) {
    pthread_mutex_lock(&mutex);
    entry_t *entry = get_entry(url);
    if (!entry) {
        pthread_mutex_unlock(&mutex);
        const char *reply = "HTTP/1.0 503 Service Unavailable\r\n\r\n";
        send_all(client, reply, strlen(reply));
        return;
    }
    entry->readers++;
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
            pthread_cond_wait(&entry->changed, &mutex); //поток в состоянии ожидания пока данные скачиваются
            continue;
        }
        
        pthread_mutex_unlock(&mutex); //чтобы другие потоки могли работать с кэшем во время отправки
        int err = send_all(client, block->data, block->size);
        pthread_mutex_lock(&mutex);
        if (err < 0)
            break;
        last_sent = block;
    }
    int empty = entry->done && !entry->first;
    entry->readers--;
    if (entry->failed && entry->readers == 0)
        free_entry(entry);
    pthread_mutex_unlock(&mutex);

    if (empty) {
        const char *reply = "HTTP/1.0 502 Bad Gateway\r\n\r\n";
        send_all(client, reply, strlen(reply));
    }
}
