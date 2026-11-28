#include "miko_runtime.h"

#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <pthread.h>
#endif

enum { worker_count = 4, writes_per_worker = 500 };

typedef struct {
    MikoFile* file;
    int worker;
    int failed;
} Worker;

static void worker_run(Worker* worker) {
    char line[32];
    int length = snprintf(line, sizeof(line), "worker-%d\n", worker->worker);
    for (int i = 0; i < writes_per_worker; i++) {
        if (!miko_file_write_all(worker->file, line, (size_t)length)) {
            worker->failed = 1;
            return;
        }
    }
}

#ifdef _WIN32
static DWORD WINAPI worker_entry(void* data) {
    worker_run((Worker*)data);
    return 0;
}
#else
static void* worker_entry(void* data) {
    worker_run((Worker*)data);
    return NULL;
}
#endif

int main(void) {
    const char* path = "runtime-resource-threads.tmp";
    MikoFile* file = miko_file_open(path, "wb");
    if (file == NULL) {
        return 1;
    }

    Worker workers[worker_count];
#ifdef _WIN32
    HANDLE handles[worker_count];
#else
    pthread_t handles[worker_count];
#endif
    for (int i = 0; i < worker_count; i++) {
        workers[i] = (Worker){file, i, 0};
#ifdef _WIN32
        handles[i] = CreateThread(NULL, 0, worker_entry, &workers[i], 0, NULL);
        if (handles[i] == NULL) {
            return 2;
        }
#else
        if (pthread_create(&handles[i], NULL, worker_entry, &workers[i]) != 0) {
            return 2;
        }
#endif
    }
    for (int i = 0; i < worker_count; i++) {
#ifdef _WIN32
        WaitForSingleObject(handles[i], INFINITE);
        CloseHandle(handles[i]);
#else
        pthread_join(handles[i], NULL);
#endif
        if (workers[i].failed) {
            return 3;
        }
    }
    if (miko_file_close(file) != 1) {
        return 4;
    }
    miko_file_destroy(file);

    FILE* check = fopen(path, "rb");
    if (check == NULL) {
        return 5;
    }
    char line[32];
    int counts[worker_count] = {0};
    int total = 0;
    while (fgets(line, sizeof(line), check) != NULL) {
        int worker = -1;
        if (sscanf(line, "worker-%d", &worker) != 1 || worker < 0 || worker >= worker_count) {
            fclose(check);
            return 6;
        }
        counts[worker]++;
        total++;
    }
    fclose(check);
    remove(path);
    if (total != worker_count * writes_per_worker) {
        return 7;
    }
    for (int i = 0; i < worker_count; i++) {
        if (counts[i] != writes_per_worker) {
            return 8;
        }
    }
    puts("runtime-resource-threads: pass");
    return 0;
}
