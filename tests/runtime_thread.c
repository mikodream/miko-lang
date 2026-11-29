#include "miko_runtime.h"

#include <stdio.h>

enum { worker_count = 8, increments_per_worker = 50000 };

static long long slots[worker_count];

static void count_worker(void* user) {
    const int index = *(int*)user;
    for (int i = 0; i < increments_per_worker; i++) {
        slots[index] = slots[index] + 1;
    }
}

static void no_op_worker(void* user) {
    *(int*)user = 7;
}

int main(void) {
    int indices[worker_count];
    MikoThread* threads[worker_count];

    for (int i = 0; i < worker_count; i++) {
        indices[i] = i;
        threads[i] = miko_thread_create(count_worker, &indices[i]);
        if (threads[i] == NULL) {
            return 1;
        }
    }

    for (int i = 0; i < worker_count; i++) {
        if (miko_thread_join(threads[i]) != 0) {
            return 2;
        }
        miko_thread_destroy(threads[i]);
    }

    for (int i = 0; i < worker_count; i++) {
        if (slots[i] != (long long)increments_per_worker) {
            return 3;
        }
    }

    /* join is the synchronization point: everything a worker wrote before it
     * returned must be visible once join returns. Workers may also finish
     * before join is called, which is why nothing here assumes an order. */
    int observed = 0;
    MikoThread* single = miko_thread_create(no_op_worker, &observed);
    if (single == NULL) {
        return 4;
    }
    if (miko_thread_join(single) != 0) {
        return 6;
    }
    if (observed != 7) {
        return 7;
    }
    miko_thread_destroy(single);

    /* A null handle is a safe no-op. */
    miko_thread_join(NULL);
    miko_thread_destroy(NULL);

    puts("runtime-thread: pass");
    return 0;
}
