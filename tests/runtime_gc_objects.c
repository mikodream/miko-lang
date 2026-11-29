#include "miko_runtime.h"

#include <stdio.h>
#include <string.h>

typedef struct Node Node;
struct Node {
    Node* next;
    char* name;
};

static void scan_node(void* object, MikoGcMarkFn mark) {
    Node* node = (Node*)object;
    mark(node->next);
    mark(node->name);
}

static void make_garbage(void) {
    for (int i = 0; i < 256; i++) {
        void* object = miko_gc_alloc_object(sizeof(Node), scan_node);
        if (object == NULL) return;
    }
}

int main(void) {
    if (miko_gc_thread_register() != 0) return 1;
    Node* first = (Node*)miko_gc_alloc_object(sizeof(Node), scan_node);
    Node* second = (Node*)miko_gc_alloc_object(sizeof(Node), scan_node);
    if (first == NULL || second == NULL) return 2;
    first->next = second;
    second->next = first;
    first->name = miko_str_alloc(5);
    memcpy(first->name, "node", 5);
    miko_gc_collect_now();
    if (strcmp(first->name, "node") != 0 || second->next != first) return 3;

    first = NULL;
    second = NULL;
    long long before = miko_gc_freed_count();
    make_garbage();
    miko_gc_collect_now();
    if (miko_gc_freed_count() <= before) return 4;
    miko_gc_thread_unregister();
    puts("gc-objects: pass");
    return 0;
}
