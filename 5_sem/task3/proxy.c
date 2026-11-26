#include <arpa/inet.h>
#include <curl/curl.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

#include "cache.h"

#define PORT 80

int send_all(int fd, const char *data, size_t size) {
    while (size > 0) {
        ssize_t n = send(fd, data, size, 0);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return -1;
        data += n;
        size -= n;
    }
    return 0;
}

static void handle_request(int client) {
    char request[8192]; //буффер 8киб для http запроса
    size_t used = 0;

    //тк использую TCP один запрос может прийти на несколько recv
    while (used < sizeof(request) - 1) {
        ssize_t n = recv(client, request + used, sizeof(request) - 1 - used, 0); //сокет данных, куда записать, размер, флаги
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            return;
        used += n;
        request[used] = '\0';
        if (strstr(request, "\r\n\r\n") != NULL) //поиск подстроки окончания секции заголовков http
            break;
    }

    char method[16], url[4096], version[16], extra;
    char *line_end = strstr(request, "\r\n"); //поиск конца первой строки
    if (!line_end || !strstr(request, "\r\n\r\n"))
        goto bad_request;
    *line_end = '\0';
    if (sscanf(request, "%15s %4095s %15s %c", method, url, version, &extra) != 3)
        goto bad_request;
    if (strcmp(version, "HTTP/1.0") != 0)
        goto bad_request;
    if (strcmp(method, "GET") != 0) {
        const char *reply = "HTTP/1.0 501 Not Implemented\r\n\r\n";
        send_all(client, reply, strlen(reply));
        return;
    }
    if (strncasecmp(url, "http://", 7) != 0 || url[7] == '\0')
        goto bad_request;

    serve_url(client, url); //переходим к загрузке ресурса
    return;

bad_request:
    send_all(client, "HTTP/1.0 400 Bad Request\r\n\r\n", strlen("HTTP/1.0 400 Bad Request\r\n\r\n"));
}

static void *client_thread(void *arg) {
    int client = *(int *)arg;
    free(arg);
    handle_request(client);
    close(client);
    return NULL;
}

int main(void) {
    setvbuf(stdout, NULL, _IOLBF, 0); // flush each log line when stdout is a pipe
    signal(SIGPIPE, SIG_IGN); //игнорирую ошибку разрыва сокета
    if (curl_global_init(CURL_GLOBAL_DEFAULT) != CURLE_OK)
        return 1;

    int server = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (server < 0) {
        perror("socket");
        return 1;
    }
    int reuse = 1;
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

    struct sockaddr_in addr = {0}; //адрес IPv4
    addr.sin_family = AF_INET;
    addr.sin_port = htons(PORT);
    addr.sin_addr.s_addr = htonl(INADDR_ANY); //все локальные айпи
    if (bind(server, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        perror("bind");
        close(server);
        return 1;
    }
    if (listen(server, 32) < 0) { //32 - ограничение очереди соединений
        perror("listen");
        close(server);
        return 1;
    }
    printf("Proxy listening on port %d\n", PORT);

    while (1) {
        int client = accept(server, NULL, NULL); //принимаю входящее соединение
        if (client < 0) {
            if (errno == EINTR)
                continue;
            perror("accept");
            break;
        }
        int *arg = malloc(sizeof(*arg));
        if (!arg) {
            close(client);
            continue;
        }
        *arg = client;
        pthread_t thread;
        if (pthread_create(&thread, NULL, client_thread, arg) != 0) {
            close(client);
            free(arg);
            continue;
        }
        pthread_detach(thread);
    }
    close(server);
    return 1;
}
