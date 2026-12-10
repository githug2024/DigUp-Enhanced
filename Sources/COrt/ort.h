// ONNX Runtime's C API, the surface DigUp uses to run the face ONNX models. The C++ API and the rest of the headers
// aren't needed: everything here stays plain-C and pointer-based, which is what Swift imports directly.
#include "../../Vendor/onnxruntime/include/onnxruntime_c_api.h"
