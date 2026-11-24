#define _GNU_SOURCE
#include "queue.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

Storage storage;
 
atomic_int stop;
atomic_ulong iterations[3], pairs[3], swaps[3];

void check(int err) {
    if (err) {
        fprintf(stderr, "%s\n", strerror(err)); exit(1);
    }
}

Node *new_node(void) {
    Node *n = calloc(1, sizeof(*n));
    if (!n) {
        perror("calloc"); exit(1);
    }
    custom_spinlock_init(&n->sync);
    return n;
}

void *reader(void *arg) {
    int id = *(int *)arg;
    while (!atomic_load(&stop)) {
        unsigned long found = 0;
        Node *a = storage.first;
        check(custom_spinlock_lock(&a->sync));
        while (a->next) {
            Node *b = a->next;  
            check(custom_spinlock_lock(&b->sync));
            if (a != storage.first) {
                size_t x = strlen(a->value), y = strlen(b->value);
                if ((id == 0 && x < y) || (id == 1 && x > y) || (id == 2 && x == y)) found++;
            }
            check(custom_spinlock_unlock(&a->sync));
            a = b;  
        }
        check(custom_spinlock_unlock(&a->sync));
        atomic_store(&pairs[id], found);
        atomic_fetch_add(&iterations[id], 1);
    }
    return NULL;
}

void *writer(void *arg) {
    int id = *(int *)arg;
    unsigned seed = 67 + id;
    while (!atomic_load(&stop)) {
        Node *prev = storage.first;
        check(custom_spinlock_lock(&prev->sync));
        while (prev->next) {
            Node *a = prev->next;
            check(custom_spinlock_lock(&a->sync));
            Node *b = a->next;
            if (!b) { check(custom_spinlock_unlock(&a->sync)); break; }
            check(custom_spinlock_lock(&b->sync)); 
             
            if (rand_r(&seed) % 2) { 
                prev->next = b;
                a->next = b->next;
                b->next = a;
                atomic_fetch_add(&swaps[id], 1);
                check(custom_spinlock_unlock(&prev->sync));
                check(custom_spinlock_unlock(&a->sync));
                prev = b;  
            } else {
                check(custom_spinlock_unlock(&prev->sync));
                check(custom_spinlock_unlock(&b->sync));
                prev = a;
            }
        }
        check(custom_spinlock_unlock(&prev->sync)); 
    }
    return NULL;
}

void queue_init(int n) {
    storage.first = new_node(); 
    Node *tail = storage.first;
    unsigned seed = 67; 
    for (int i = 0; i < n; i++) {
        tail->next = new_node(); tail = tail->next;
        int len = 1 + rand_r(&seed) % 99;
        memset(tail->value, 'a' + i % 26, len);
    }
}

int queue_destroy(int expected) {
    int count = 0;
    Node *p = storage.first->next;
    while (p && count <= expected) { count++; p = p->next; }
    if (p || count != expected) { fprintf(stderr, "ERROR: broken list\n"); return 1; }
    p = storage.first;
    while (p) { Node *next = p->next; custom_spinlock_destroy(&p->sync); free(p); p = next; }
    return 0;
}
