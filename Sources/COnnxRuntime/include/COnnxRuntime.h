// COnnxRuntime — a minimal runtime loader for ONNX Runtime's C API, for the neural wake-word engine.
//
// Friday already ships libonnxruntime.dylib (it comes with sherpa-onnx, Vendor/SherpaOnnx/lib). This module loads that
// same library at run time (dlopen), so the app and `swift test` still build and launch when it is absent, and exposes
// only what the wake-word models need: load a model, run one float tensor in, get one float tensor out.
//
// The OrtApi function table is typed from ONNX Runtime's official headers (vendored unmodified in vendor/, MIT, see
// vendor/LICENSE.onnxruntime; private to this module). The header may be newer than the library: the table is append-only, and the loader asks
// the library for the API version it actually implements (its minor version), never for more.
//
// This is the only translation unit in the project that knows ONNX Runtime's C API.

#ifndef CONNXRUNTIME_H
#define CONNXRUNTIME_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct cort_session cort_session_t;

typedef enum {
    CORT_OK = 0,
    CORT_NOT_FOUND = 1,         // dlopen failed (missing file, wrong architecture, missing dependency …)
    CORT_MISSING_SYMBOL = 2,    // the library does not export OrtGetApiBase
    CORT_API_UNSUPPORTED = 3,   // the library is too old for the calls used here
    CORT_FAILED = 4,            // ONNX Runtime returned an error (the message says which)
    CORT_NOT_LOADED = 5,        // cort_load has not succeeded yet
    CORT_BAD_ARGUMENT = 6,      // NULL pointers, an empty shape, a buffer too small for the output
} cort_status_t;

/// Loads the library at `path` (absolute) once per process. Later calls succeed at once whatever the path. Thread-safe.
cort_status_t cort_load(const char *path, char *error, size_t error_capacity);

/// The loaded library's version ("1.28.2"), or NULL before a successful `cort_load`.
const char *cort_version(void);

/// The OrtApi version in use (the library's minor version, capped at the header's), or 0 before loading.
uint32_t cort_api_version(void);

/// Creates an inference session for the model file at `model_path`. `threads` is the number of intra-op threads
/// (1: everything on the calling thread, which is what a 80 ms streaming step wants). With `use_coreml` non-zero the
/// Core ML execution provider is appended (Apple Neural Engine / GPU / CPU, chosen by Core ML).
cort_status_t cort_session_create(const char *model_path, int threads, int use_coreml, cort_session_t **out,
                                  char *error, size_t error_capacity);

/// Number of elements of the first input's shape where every dimension is fixed; dimensions that are free (-1) are
/// reported as -1 in `shape`. `rank` receives the number of dimensions (≤ capacity).
cort_status_t cort_session_input_shape(cort_session_t *session, int64_t *shape, size_t capacity, size_t *rank);

/// Runs a model with one float input and one float output. `output_count` receives the number of output elements;
/// the call fails without writing when `output_capacity` is too small.
cort_status_t cort_session_run(cort_session_t *session, const float *input, const int64_t *shape, size_t rank,
                               float *output, size_t output_capacity, size_t *output_count,
                               char *error, size_t error_capacity);

void cort_session_destroy(cort_session_t *session);

#ifdef __cplusplus
}
#endif

#endif
