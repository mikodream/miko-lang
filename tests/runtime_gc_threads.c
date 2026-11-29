#include "miko_runtime.h"

#include <stdio.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif

typedef struct {
    volatile int ready;
    volatile int stop;
} WorkerState;

static void worker(void* user) {
    WorkerState* state = (WorkerState*)user;
    if (miko_gc_thread_register() != 0) {
        return;
    }
    state->ready = 1;
    while (!state->stop) {
        char* text = miko_str_alloc(128);
        if (text != NULL) {
            text[0] = 'x';
            text[1] = '\0';
        }
        miko_gc_safepoint();
    }
    miko_gc_thread_unregister();
}

int main(void) {
    if (miko_gc_thread_register() != 0) return 5;
    WorkerState state = {0, 0};
    MikoThread* thread = miko_thread_create(worker, &state);
    if (thread == NULL) return 1;
    for (int i = 0; i < 100000 && !state.ready; i++) {
        miko_gc_safepoint();
    }
    if (!state.ready) return 2;
    for (int i = 0; i < 8; i++) {
        char* text = miko_str_alloc(4096);
        if (text == NULL) return 3;
        text[0] = 'm';
        text[1] = '\0';
        miko_gc_collect_now();
    }
    state.stop = 1;
    if (miko_thread_join(thread) != 0) return 4;
    miko_thread_destroy(thread);
    miko_gc_thread_unregister();
    puts("gc-threads: pass");
    return 0;
}
