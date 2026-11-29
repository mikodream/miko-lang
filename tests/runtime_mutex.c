#include "miko_runtime.h"

#include <stdio.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif

enum { worker_count = 4, increments_per_worker = 100000 };

typedef struct {
    MikoMutex* mutex;
    long long* counter;
} Worker;

static void increment(Worker* worker) {
    for (int i = 0; i < increments_per_worker; i++) {
        miko_mutex_lock(worker->mutex);
        *worker->counter = *worker->counter + 1;
        miko_mutex_unlock(worker->mutex);
    }
}

#ifdef _WIN32
static DWORD WINAPI worker_entry(void* data) {
    increment((Worker*)data);
    return 0;
}
#else
static void* worker_entry(void* data) {
    increment((Worker*)data);
    return NULL;
}
#endif

int main(void) {
    MikoMutex* mutex = miko_mutex_create();
    if (mutex == NULL) {
        return 1;
    }
    long long counter = 0;
    Worker worker = {mutex, &counter};
#ifdef _WIN32
    HANDLE handles[worker_count];
    for (int i = 0; i < worker_count; i++) {
        handles[i] = CreateThread(NULL, 0, worker_entry, &worker, 0, NULL);
        if (handles[i] == NULL) return 2;
    }
    for (int i = 0; i < worker_count; i++) {
        WaitForSingleObject(handles[i], INFINITE);
        CloseHandle(handles[i]);
    }
#else
    pthread_t handles[worker_count];
    for (int i = 0; i < worker_count; i++) {
        if (pthread_create(&handles[i], NULL, worker_entry, &worker) != 0) return 2;
    }
    for (int i = 0; i < worker_count; i++) pthread_join(handles[i], NULL);
#endif
    miko_mutex_destroy(mutex);
    if (counter != (long long)worker_count * increments_per_worker) {
        return 3;
    }
    puts("runtime-mutex: pass");
    return 0;
}
