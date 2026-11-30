#include "COnnxRuntime.h"
#include "vendor/onnxruntime_c_api.h"   // ONNX Runtime 1.32.0 headers, unmodified (MIT; vendor/LICENSE.onnxruntime)

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef OrtStatus *(*cort_coreml_append_fn)(OrtSessionOptions *options, uint32_t flags);

static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static const OrtApi *g_api = NULL;
static OrtEnv *g_env = NULL;
static uint32_t g_api_version = 0;
static char g_version[32] = {0};
static cort_coreml_append_fn g_coreml = NULL;

struct cort_session {
    OrtSession *session;
    OrtMemoryInfo *memory;
    char *input_name;
    char *output_name;
};

static void put_error(char *error, size_t capacity, const char *message) {
    if (error != NULL && capacity > 0) {
        snprintf(error, capacity, "%s", message != NULL ? message : "unknown error");
    }
}

/// Copies an OrtStatus's message to `error`, releases it, and says whether there was one.
static int failed(OrtStatus *status, char *error, size_t capacity) {
    if (status == NULL) {
        return 0;
    }
    put_error(error, capacity, g_api->GetErrorMessage(status));
    g_api->ReleaseStatus(status);
    return 1;
}

cort_status_t cort_load(const char *path, char *error, size_t error_capacity) {
    if (path == NULL) {
        put_error(error, error_capacity, "no path");
        return CORT_BAD_ARGUMENT;
    }
    pthread_mutex_lock(&g_lock);
    if (g_api != NULL && g_env != NULL) {
        pthread_mutex_unlock(&g_lock);
        return CORT_OK;
    }
    void *handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (handle == NULL) {
        const char *reason = dlerror();
        put_error(error, error_capacity, reason != NULL ? reason : "dlopen failed");
        pthread_mutex_unlock(&g_lock);
        return CORT_NOT_FOUND;
    }
    const OrtApiBase *(*get_base)(void) = (const OrtApiBase *(*)(void))dlsym(handle, "OrtGetApiBase");
    if (get_base == NULL) {
        put_error(error, error_capacity, "the library does not export `OrtGetApiBase`");
        pthread_mutex_unlock(&g_lock);
        return CORT_MISSING_SYMBOL;
    }
    const OrtApiBase *base = get_base();
    const char *version = base->GetVersionString();
    unsigned major = 0, minor = 0, patch = 0;
    if (version == NULL || sscanf(version, "%u.%u.%u", &major, &minor, &patch) < 2 || major != 1) {
        put_error(error, error_capacity, "unrecognised ONNX Runtime version");
        pthread_mutex_unlock(&g_lock);
        return CORT_API_UNSUPPORTED;
    }
    // ONNX Runtime 1.N implements API versions 1…N. Every call used here exists since API 14.
    uint32_t wanted = minor < ORT_API_VERSION ? minor : ORT_API_VERSION;
    if (wanted < 14) {
        put_error(error, error_capacity, "ONNX Runtime 1.14 or newer is needed");
        pthread_mutex_unlock(&g_lock);
        return CORT_API_UNSUPPORTED;
    }
    const OrtApi *api = base->GetApi(wanted);
    if (api == NULL) {
        put_error(error, error_capacity, "the library refused the requested API version");
        pthread_mutex_unlock(&g_lock);
        return CORT_API_UNSUPPORTED;
    }
    g_api = api;
    OrtEnv *env = NULL;
    if (failed(api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "friday-wakeword", &env), error, error_capacity)) {
        g_api = NULL;
        pthread_mutex_unlock(&g_lock);
        return CORT_FAILED;
    }
    g_env = env;
    g_api_version = wanted;
    snprintf(g_version, sizeof(g_version), "%s", version);
    g_coreml = (cort_coreml_append_fn)dlsym(handle, "OrtSessionOptionsAppendExecutionProvider_CoreML");
    pthread_mutex_unlock(&g_lock);
    return CORT_OK;  // the handle stays open for the process lifetime
}

const char *cort_version(void) { return g_api != NULL ? g_version : NULL; }

uint32_t cort_api_version(void) { return g_api_version; }

static char *copy_name(OrtSession *session, int input, OrtAllocator *allocator, char *error, size_t capacity) {
    char *name = NULL;
    OrtStatus *status = input ? g_api->SessionGetInputName(session, 0, allocator, &name)
                              : g_api->SessionGetOutputName(session, 0, allocator, &name);
    if (failed(status, error, capacity)) {
        return NULL;
    }
    char *copy = strdup(name);
    (void)g_api->AllocatorFree(allocator, name);
    return copy;
}

cort_status_t cort_session_create(const char *model_path, int threads, int use_coreml, cort_session_t **out,
                                  char *error, size_t error_capacity) {
    if (model_path == NULL || out == NULL) {
        put_error(error, error_capacity, "no model path");
        return CORT_BAD_ARGUMENT;
    }
    *out = NULL;
    if (g_api == NULL || g_env == NULL) {
        put_error(error, error_capacity, "ONNX Runtime is not loaded");
        return CORT_NOT_LOADED;
    }
    OrtSessionOptions *options = NULL;
    if (failed(g_api->CreateSessionOptions(&options), error, error_capacity)) {
        return CORT_FAILED;
    }
    int ok = !failed(g_api->SetIntraOpNumThreads(options, threads > 0 ? threads : 1), error, error_capacity)
          && !failed(g_api->SetInterOpNumThreads(options, 1), error, error_capacity)
          && !failed(g_api->SetSessionGraphOptimizationLevel(options, ORT_ENABLE_ALL), error, error_capacity);
    if (ok && threads <= 1) {
        // No spinning worker threads: a streaming step every 80 ms must not keep a core busy in between.
        ok = !failed(g_api->AddSessionConfigEntry(options, "session.intra_op.allow_spinning", "0"), error, error_capacity);
    }
    if (ok && use_coreml) {
        if (g_coreml == NULL) {
            put_error(error, error_capacity, "this ONNX Runtime has no Core ML execution provider");
            ok = 0;
        } else {
            ok = !failed(g_coreml(options, 0), error, error_capacity);
        }
    }
    OrtSession *session = NULL;
    if (ok) {
        ok = !failed(g_api->CreateSession(g_env, model_path, options, &session), error, error_capacity);
    }
    g_api->ReleaseSessionOptions(options);
    if (!ok) {
        return CORT_FAILED;
    }
    cort_session_t *result = calloc(1, sizeof(cort_session_t));
    if (result == NULL) {
        g_api->ReleaseSession(session);
        put_error(error, error_capacity, "out of memory");
        return CORT_FAILED;
    }
    result->session = session;
    OrtAllocator *allocator = NULL;
    if (failed(g_api->GetAllocatorWithDefaultOptions(&allocator), error, error_capacity)
        || (result->input_name = copy_name(session, 1, allocator, error, error_capacity)) == NULL
        || (result->output_name = copy_name(session, 0, allocator, error, error_capacity)) == NULL
        || failed(g_api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &result->memory), error, error_capacity)) {
        cort_session_destroy(result);
        return CORT_FAILED;
    }
    *out = result;
    return CORT_OK;
}

cort_status_t cort_session_input_shape(cort_session_t *session, int64_t *shape, size_t capacity, size_t *rank) {
    if (session == NULL || shape == NULL || rank == NULL || g_api == NULL) {
        return CORT_BAD_ARGUMENT;
    }
    OrtTypeInfo *type = NULL;
    if (failed(g_api->SessionGetInputTypeInfo(session->session, 0, &type), NULL, 0)) {
        return CORT_FAILED;
    }
    const OrtTensorTypeAndShapeInfo *info = NULL;
    size_t count = 0;
    cort_status_t result = CORT_OK;
    if (failed(g_api->CastTypeInfoToTensorInfo(type, &info), NULL, 0) || info == NULL
        || failed(g_api->GetDimensionsCount(info, &count), NULL, 0)) {
        result = CORT_FAILED;
    } else if (count > capacity) {
        result = CORT_BAD_ARGUMENT;
    } else if (failed(g_api->GetDimensions(info, shape, count), NULL, 0)) {
        result = CORT_FAILED;
    } else {
        *rank = count;
    }
    g_api->ReleaseTypeInfo(type);
    return result;
}

cort_status_t cort_session_run(cort_session_t *session, const float *input, const int64_t *shape, size_t rank,
                               float *output, size_t output_capacity, size_t *output_count,
                               char *error, size_t error_capacity) {
    if (session == NULL || input == NULL || shape == NULL || rank == 0 || output == NULL || output_count == NULL) {
        put_error(error, error_capacity, "bad argument");
        return CORT_BAD_ARGUMENT;
    }
    size_t elements = 1;
    for (size_t i = 0; i < rank; i++) {
        if (shape[i] <= 0) {
            put_error(error, error_capacity, "the input shape has an empty dimension");
            return CORT_BAD_ARGUMENT;
        }
        elements *= (size_t)shape[i];
    }
    OrtValue *tensor = NULL;
    if (failed(g_api->CreateTensorWithDataAsOrtValue(session->memory, (void *)input, elements * sizeof(float), shape, rank,
                                                     ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &tensor), error, error_capacity)) {
        return CORT_FAILED;
    }
    const char *inputs[1] = {session->input_name};
    const char *outputs[1] = {session->output_name};
    OrtValue *result = NULL;
    OrtStatus *status = g_api->Run(session->session, NULL, inputs, (const OrtValue *const *)&tensor, 1, outputs, 1, &result);
    g_api->ReleaseValue(tensor);
    if (failed(status, error, error_capacity)) {
        return CORT_FAILED;
    }
    cort_status_t code = CORT_OK;
    OrtTensorTypeAndShapeInfo *info = NULL;
    size_t count = 0;
    float *data = NULL;
    if (failed(g_api->GetTensorTypeAndShape(result, &info), error, error_capacity)) {
        code = CORT_FAILED;
    } else {
        if (failed(g_api->GetTensorShapeElementCount(info, &count), error, error_capacity)
            || failed(g_api->GetTensorMutableData(result, (void **)&data), error, error_capacity)) {
            code = CORT_FAILED;
        } else if (count > output_capacity) {
            put_error(error, error_capacity, "the output is larger than the buffer");
            code = CORT_BAD_ARGUMENT;
        } else {
            memcpy(output, data, count * sizeof(float));
            *output_count = count;
        }
        g_api->ReleaseTensorTypeAndShapeInfo(info);
    }
    g_api->ReleaseValue(result);
    return code;
}

void cort_session_destroy(cort_session_t *session) {
    if (session == NULL) {
        return;
    }
    if (g_api != NULL) {
        if (session->session != NULL) g_api->ReleaseSession(session->session);
        if (session->memory != NULL) g_api->ReleaseMemoryInfo(session->memory);
    }
    free(session->input_name);
    free(session->output_name);
    free(session);
}
