#ifndef MIKO_RUNTIME_H
#define MIKO_RUNTIME_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct MikoFile MikoFile;
typedef struct MikoMutex MikoMutex;
typedef struct MikoThread MikoThread;

typedef void (*MikoThreadFn)(void* user);

MikoMutex* miko_mutex_create(void);
void miko_mutex_lock(MikoMutex* mutex);
void miko_mutex_unlock(MikoMutex* mutex);
void miko_mutex_destroy(MikoMutex* mutex);

/* create returns NULL when the thread cannot be started. join waits for the
 * worker to finish and returns 0 only on success, so a caller can tell a real
 * join from a failed one. destroy releases the handle after join; destroying a
 * handle that is still running is not defined. */
MikoThread* miko_thread_create(MikoThreadFn fn, void* user);
int miko_thread_join(MikoThread* thread);
void miko_thread_destroy(MikoThread* thread);

int miko_gc_thread_register(void);
void miko_gc_thread_unregister(void);
void miko_gc_safepoint(void);
void miko_gc_collect_now(void);
long long miko_gc_run_count(void);
long long miko_gc_freed_count(void);
typedef void (*MikoGcMarkFn)(void* object);
typedef void (*MikoGcScanFn)(void* object, MikoGcMarkFn mark);
void* miko_gc_alloc_object(size_t bytes, MikoGcScanFn scan);
void miko_gc_mark(void* object);
char* miko_str_alloc(size_t length);

/* Fatal runtime diagnostics. Both write to stderr, leave stdout untouched, and
 * terminate the process with exit status 1.
 *
 * miko_runtime_error prints "runtime error: <message>". Old generated IR and
 * already released binaries call it by this name and signature, so its wording
 * and behavior stay frozen.
 *
 * miko_runtime_fail prints the compiler's compatibility shell:
 *
 *     error: <message>
 *      --> <where>
 *
 * The location line is printed only when `where` is non-NULL and non-empty. A
 * NULL or empty location prints the error line alone: no location line, no
 * placeholder. `code` is carried as a structured diagnostic field and is not
 * rendered yet, so no E_* token reaches the output. Source text and the caret
 * are never printed here -- a linked binary does not embed source text, so a
 * caller that still owns it appends those two lines itself. */
void miko_runtime_error(const char* message);
void miko_runtime_fail(const char* code, const char* message, const char* where);

/* A file remains a valid handle after close so close is idempotent. Operations on
 * one handle are serialized, and miko_file_write_all holds that serialization for
 * the complete buffer. Call miko_file_destroy only after other users have stopped
 * using the handle. */
MikoFile* miko_file_open(const char* path, const char* mode);
int miko_file_is_open(const MikoFile* file);
size_t miko_file_read(MikoFile* file, void* buffer, size_t bytes);
size_t miko_file_write(MikoFile* file, const void* buffer, size_t bytes);
int miko_file_write_all(MikoFile* file, const void* buffer, size_t bytes);
int miko_file_close(MikoFile* file);
void miko_file_destroy(MikoFile* file);
long long miko_file_open_handle(const char* path, const char* mode);
char* miko_file_read_handle(long long handle);
int miko_file_write_handle(long long handle, const char* content);
int miko_file_close_handle(long long handle);
int miko_file_is_open_handle(long long handle);
void miko_file_destroy_handle(long long handle);

#ifdef __cplusplus
}
#endif

#endif
