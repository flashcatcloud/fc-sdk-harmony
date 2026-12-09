/* ArkTS binding of segment_store (libflashcat_storage.so). */
#ifdef FC_NODE_ADDON
#include <node_api.h> /* the same Node-API, built for the headless unit tests */
#else
#include "napi/native_api.h"
#endif
#include <stdbool.h>
#include <stdlib.h>
#include <unistd.h>

#include "segment_store.h"

#define FC_DIR_MAX 512

static napi_value number(napi_env env, double value) {
    napi_value v = NULL;
    napi_create_double(env, value, &v);
    return v;
}

static napi_value boolean(napi_env env, int value) {
    napi_value v = NULL;
    napi_get_boolean(env, value != 0, &v);
    return v;
}

static napi_value undefined(napi_env env) {
    napi_value v = NULL;
    napi_get_undefined(env, &v);
    return v;
}

static int args(napi_env env, napi_callback_info info, size_t want, napi_value *argv) {
    size_t argc = want;
    for (size_t i = 0; i < want; i++) {
        argv[i] = NULL;
    }
    return napi_get_cb_info(env, info, &argc, argv, NULL, NULL) == napi_ok && argc >= want;
}

/* What a handle points to: the store, NULL once closed. */
typedef struct {
    fc_store *store;
} fc_handle;

static fc_handle *handle_of(napi_env env, napi_value value) {
    void *data = NULL;
    if (value == NULL || napi_get_value_external(env, value, &data) != napi_ok) {
        return NULL;
    }
    return (fc_handle *)data;
}

static fc_store *store_of(napi_env env, napi_value value) {
    fc_handle *handle = handle_of(env, value);
    return handle != NULL ? handle->store : NULL;
}

static int read_dir(napi_env env, napi_value value, char *dir) {
    size_t len = 0;
    return napi_get_value_string_utf8(env, value, dir, FC_DIR_MAX, &len) == napi_ok && len > 0 && len < FC_DIR_MAX - 1;
}

/*
 * A handle that is collected without close() still releases its store, but
 * without sealing (no file is written on the collector's thread): its segments
 * are unlocked and left for fcRecover().
 */
static void finalize_handle(napi_env env, void *data, void *hint) {
    (void)env;
    (void)hint;
    fc_handle *handle = (fc_handle *)data;
    if (handle->store != NULL) {
        fc_close(handle->store, 0);
    }
    free(handle);
}

/* fcOpen(dir, capacity, maxAgeMs): a handle, or null. */
static napi_value js_open(napi_env env, napi_callback_info info) {
    napi_value argv[3];
    char dir[FC_DIR_MAX];
    double capacity = 0;
    double max_age_ms = 0;
    napi_value result = NULL;
    napi_get_null(env, &result);
    if (!args(env, info, 3, argv) || !read_dir(env, argv[0], dir) ||
        napi_get_value_double(env, argv[1], &capacity) != napi_ok ||
        napi_get_value_double(env, argv[2], &max_age_ms) != napi_ok ||
        /* Written so that NaN fails too: every comparison with it is false. */
        !(capacity >= 2 && capacity <= 0x7fffffff) || !(max_age_ms >= 0 && max_age_ms <= 9007199254740991.0)) {
        return result;
    }
    fc_handle *handle = malloc(sizeof(fc_handle));
    if (handle == NULL) {
        return result;
    }
    handle->store = fc_open(dir, (uint32_t)capacity, (uint64_t)max_age_ms);
    if (handle->store == NULL) {
        free(handle);
        return result;
    }
    if (napi_create_external(env, handle, finalize_handle, NULL, &result) != napi_ok) {
        fc_close(handle->store, 0);
        free(handle);
        napi_get_null(env, &result);
    }
    return result;
}

/* fcAppend(handle, line): copies the line's UTF-8 bytes and a '\n' into the store. An fc_result. */
static napi_value js_append(napi_env env, napi_callback_info info) {
    napi_value argv[2];
    if (!args(env, info, 2, argv)) {
        return number(env, FC_INVALID);
    }
    fc_store *store = store_of(env, argv[0]);
    size_t len = 0;
    if (store == NULL || napi_get_value_string_utf8(env, argv[1], NULL, 0, &len) != napi_ok) {
        return number(env, FC_INVALID);
    }
    fc_result result = FC_OK;
    char *dst = fc_reserve(store, len, &result);
    if (dst == NULL) {
        return number(env, result);
    }
    size_t copied = 0;
    /* Encodes straight into the mapping: len bytes and a terminating NUL, which fc_commit overwrites. */
    napi_get_value_string_utf8(env, argv[1], dst, len + 1, &copied);
    fc_commit(store, copied);
    return number(env, FC_OK);
}

/* fcSeal(handle, expiredOnly): false when a batch file could not be written. */
static napi_value js_seal(napi_env env, napi_callback_info info) {
    napi_value argv[2];
    bool expired_only = false;
    if (!args(env, info, 2, argv) || napi_get_value_bool(env, argv[1], &expired_only) != napi_ok) {
        return boolean(env, 0);
    }
    fc_store *store = store_of(env, argv[0]);
    return boolean(env, store != NULL && fc_seal(store, expired_only ? 1 : 0) == 0);
}

static napi_value js_wipe(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    if (args(env, info, 1, argv)) {
        fc_store *store = store_of(env, argv[0]);
        if (store != NULL) {
            fc_wipe(store);
        }
    }
    return undefined(env);
}

static napi_value js_dropped(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    fc_store *store = args(env, info, 1, argv) ? store_of(env, argv[0]) : NULL;
    return number(env, store != NULL ? (double)fc_dropped(store) : 0);
}

/*
 * fcClose(handle): seals the current segment, then releases the store and its
 * locks, so that fcRecover() can seal what could not be sealed. The handle is
 * inert afterwards.
 */
static napi_value js_close(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    fc_handle *handle = args(env, info, 1, argv) ? handle_of(env, argv[0]) : NULL;
    if (handle != NULL && handle->store != NULL) {
        fc_close(handle->store, 1);
        handle->store = NULL;
    }
    return undefined(env);
}

/* fcRecover(dir): the number of batch files written from segments no process owns. */
static napi_value js_recover(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    char dir[FC_DIR_MAX];
    if (!args(env, info, 1, argv) || !read_dir(env, argv[0], dir)) {
        return number(env, 0);
    }
    return number(env, fc_recover(dir));
}

/* fcDiscard(dir): deletes the segments in dir that no process owns, unread. How many were deleted. */
static napi_value js_discard(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    char dir[FC_DIR_MAX];
    if (!args(env, info, 1, argv) || !read_dir(env, argv[0], dir)) {
        return number(env, 0);
    }
    return number(env, fc_discard_unowned(dir));
}

/*
 * A recovery run off the JS thread (fcRecoverStart). Its fields other than
 * `dir`, `cancel` and `recovered` are touched on the JS thread only: the
 * completion and the handle's finalizer both run there.
 */
typedef struct {
    char dir[FC_DIR_MAX];
    fc_cancel cancel;
    int recovered; /* written by the worker, read on completion */
    int running;
    int handle_gone;
    napi_async_work work;
    napi_ref on_done;
} recovery_job;

static void recovery_job_free(recovery_job *job) {
    fc_cancel_destroy(&job->cancel);
    free(job);
}

/* While another recovery holds the lock: tries again this often, this many times, then gives up. */
#define FC_LOCK_RETRY_MS 20
#define FC_LOCK_RETRIES 10

/*
 * On a worker thread: no Node-API call here. The lock is held by another
 * recovery for as long as it seals (usually milliseconds); waiting for it a
 * little here costs no thread anything, so that the drain waiting for this run
 * does not go ahead while orphans are still segments. A holder that keeps it
 * longer (a frozen process) is given up on, as fc_recover does at once.
 */
static void recovery_execute(napi_env env, void *data) {
    (void)env;
    recovery_job *job = (recovery_job *)data;
    int recovered = fc_recover_cancellable(job->dir, &job->cancel);
    for (int i = 0; recovered < 0 && i < FC_LOCK_RETRIES && !__atomic_load_n(&job->cancel.cancelled, __ATOMIC_SEQ_CST);
         i++) {
        usleep(FC_LOCK_RETRY_MS * 1000);
        recovered = fc_recover_cancellable(job->dir, &job->cancel);
    }
    job->recovered = recovered;
}

/* On the JS thread: reports the result, then releases what the run held. */
static void recovery_complete(napi_env env, napi_status status, void *data) {
    recovery_job *job = (recovery_job *)data;
    napi_value callback = NULL;
    if (job->on_done != NULL && napi_get_reference_value(env, job->on_done, &callback) == napi_ok &&
        callback != NULL) {
        napi_value recv = undefined(env);
        napi_value arg = number(env, status == napi_ok ? job->recovered : -1);
        napi_call_function(env, recv, callback, 1, &arg, NULL);
        /* Nothing may reach the host from here: an exception would be uncaught. */
        bool pending = false;
        if (napi_is_exception_pending(env, &pending) == napi_ok && pending) {
            napi_value ignored = NULL;
            napi_get_and_clear_last_exception(env, &ignored);
        }
    }
    if (job->on_done != NULL) {
        napi_delete_reference(env, job->on_done);
        job->on_done = NULL;
    }
    napi_delete_async_work(env, job->work);
    job->work = NULL;
    /* Only now: the handle may have been collected while onDone ran (a GC in
     * it), and its finalizer must then leave the job to this function. */
    job->running = 0;
    if (job->handle_gone) {
        recovery_job_free(job);
    }
}

static void finalize_recovery(napi_env env, void *data, void *hint) {
    (void)env;
    (void)hint;
    recovery_job *job = (recovery_job *)data;
    if (job->running) {
        job->handle_gone = 1; /* freed by recovery_complete */
    } else {
        recovery_job_free(job);
    }
}

/*
 * fcRecoverStart(dir, onDone): runs fcRecover(dir) on a worker thread and then
 * calls onDone(recovered) on this thread: the number of batch files written,
 * or -1 when another recovery kept the lock (or the run did not happen). A handle for fcRecoverCancel, or null
 * when the run could not be started (onDone is then never called).
 */
static napi_value js_recover_start(napi_env env, napi_callback_info info) {
    napi_value argv[2];
    napi_value result = NULL;
    napi_get_null(env, &result);
    napi_valuetype type = napi_undefined;
    if (!args(env, info, 2, argv) || napi_typeof(env, argv[1], &type) != napi_ok || type != napi_function) {
        return result;
    }
    recovery_job *job = calloc(1, sizeof(recovery_job));
    if (job == NULL) {
        return result;
    }
    if (!read_dir(env, argv[0], job->dir)) {
        free(job);
        return result;
    }
    fc_cancel_init(&job->cancel);
    napi_value name = NULL;
    napi_value handle = NULL;
    if (napi_create_string_utf8(env, "flashcat.recover", NAPI_AUTO_LENGTH, &name) != napi_ok ||
        napi_create_reference(env, argv[1], 1, &job->on_done) != napi_ok) {
        recovery_job_free(job);
        return result;
    }
    if (napi_create_async_work(env, NULL, name, recovery_execute, recovery_complete, job, &job->work) != napi_ok) {
        napi_delete_reference(env, job->on_done);
        recovery_job_free(job);
        return result;
    }
    if (napi_create_external(env, job, finalize_recovery, NULL, &handle) != napi_ok) {
        napi_delete_async_work(env, job->work);
        napi_delete_reference(env, job->on_done);
        recovery_job_free(job);
        return result;
    }
    /* From here the handle's finalizer owns the job unless it is running. */
    if (napi_queue_async_work(env, job->work) != napi_ok) {
        napi_delete_async_work(env, job->work);
        job->work = NULL;
        napi_delete_reference(env, job->on_done);
        job->on_done = NULL;
        return result;
    }
    job->running = 1;
    return handle;
}

/*
 * fcRecoverCancel(handle): from now on the run seals nothing more. Waits only
 * for a segment it is sealing at this moment. onDone is still called.
 */
static napi_value js_recover_cancel(napi_env env, napi_callback_info info) {
    napi_value argv[1];
    void *data = NULL;
    if (args(env, info, 1, argv) && napi_get_value_external(env, argv[0], &data) == napi_ok && data != NULL) {
        fc_cancel_set(&((recovery_job *)data)->cancel);
    }
    return undefined(env);
}

/*
 * The names carry a prefix of their own: an app that obfuscates property names
 * compiles the SDK's ArkTS too, and must keep these (obfuscation-rules.txt is
 * passed on to it) without exempting common names of its own.
 */
static napi_value init(napi_env env, napi_value exports) {
    napi_property_descriptor props[] = {
        {"fcOpen", NULL, js_open, NULL, NULL, NULL, napi_default, NULL},
        {"fcAppend", NULL, js_append, NULL, NULL, NULL, napi_default, NULL},
        {"fcSeal", NULL, js_seal, NULL, NULL, NULL, napi_default, NULL},
        {"fcWipe", NULL, js_wipe, NULL, NULL, NULL, napi_default, NULL},
        {"fcDropped", NULL, js_dropped, NULL, NULL, NULL, napi_default, NULL},
        {"fcClose", NULL, js_close, NULL, NULL, NULL, napi_default, NULL},
        {"fcRecover", NULL, js_recover, NULL, NULL, NULL, napi_default, NULL},
        {"fcDiscard", NULL, js_discard, NULL, NULL, NULL, napi_default, NULL},
        {"fcRecoverStart", NULL, js_recover_start, NULL, NULL, NULL, napi_default, NULL},
        {"fcRecoverCancel", NULL, js_recover_cancel, NULL, NULL, NULL, napi_default, NULL},
    };
    napi_define_properties(env, exports, sizeof(props) / sizeof(props[0]), props);
    return exports;
}

#ifdef FC_NODE_ADDON
NAPI_MODULE_INIT() { return init(env, exports); }
#else
static napi_module storage_module = {
    .nm_version = 1,
    .nm_flags = 0,
    .nm_filename = NULL,
    .nm_register_func = init,
    .nm_modname = "flashcat_storage",
    .nm_priv = NULL,
    .reserved = {0},
};

__attribute__((constructor)) static void register_storage_module(void) { napi_module_register(&storage_module); }
#endif
