#include <node_api.h>
#ifdef MEOW_IOS_FRAMEWORK
#include <exception>
#include "binding-identity.h"
#include "sqlite-storage.h"
#else
#include "storage-lock.h"
#endif

namespace meow {
namespace {
napi_status SetString(napi_env env, napi_value exports, const char* name, const char* text) {
  napi_value value;
  napi_status status = napi_create_string_utf8(env, text, NAPI_AUTO_LENGTH, &value);
  return status == napi_ok ? napi_set_named_property(env, exports, name, value) : status;
}
napi_status SetNumber(napi_env env, napi_value exports, const char* name, uint32_t number) {
  napi_value value;
  napi_status status = napi_create_uint32(env, number, &value);
  return status == napi_ok ? napi_set_named_property(env, exports, name, value) : status;
}
napi_value Initialize(napi_env env, napi_value exports) {
  if (SetNumber(env, exports, "abi", 1) != napi_ok || SetNumber(env, exports, "napi", 8) != napi_ok) {
    napi_throw_error(env, "STORAGE_ERROR", "STORAGE_ERROR"); return nullptr;
  }
#ifdef MEOW_IOS_FRAMEWORK
  try {
    RegisterSQLiteStorage(env, exports);
    if (SetString(env, exports, "bindingIdentity", MEOW_BINDING_IDENTITY) != napi_ok ||
        SetString(env, exports, "sdk", MEOW_TARGET_SDK) != napi_ok ||
        SetString(env, exports, "arch", MEOW_TARGET_ARCH) != napi_ok ||
        SetString(env, exports, "minimumOS", MEOW_MINIMUM_OS) != napi_ok) {
      napi_throw_error(env, "STORAGE_ERROR", "STORAGE_ERROR"); return nullptr;
    }
  } catch (const std::exception& error) {  // sqlite-storage.cc reports faults as std::runtime_error(code)
    napi_throw_error(env, error.what(), error.what()); return nullptr;
  }
#else
  RegisterStorageLock(env, exports);
#endif
  return exports;
}
}  // namespace
}  // namespace meow
NAPI_MODULE(NODE_GYP_MODULE_NAME, meow::Initialize)
