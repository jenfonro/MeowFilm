#include "engine.h"
#include <array>
#ifdef MEOW_IOS_FRAMEWORK
#include "binding-identity.h"
#endif

namespace meow {
using Owner = std::shared_ptr<Engine>;
void Engine::PrepareJoin() {
  napi_value name;
  NCheck(napi_create_string_utf8(env, "script-host-native-exit", NAPI_AUTO_LENGTH, &name));
  napi_status status = napi_create_async_work(env, nullptr, name,
    [](napi_env, void* data) {
      auto& engine = *static_cast<Engine*>(data);
      engine.Join();
      engine.snapshot.threadCount = 0;
      engine.snapshot.stopped.store(true, std::memory_order_release);
    },
    [](napi_env, napi_status status, void* data) {
      auto& engine = *static_cast<Engine*>(data);
      auto owner = std::move(engine.joinOwner);
      engine.FinishJoin(status == napi_cancelled || engine.threadStarted);
    }, this, &joinWork);
  NCheck(status);
}
void Engine::RemoveCleanupHook() noexcept {
  auto hook = cleanupHook; cleanupHook = nullptr;
  auto* data = cleanupHookData; cleanupHookData = nullptr;
  if (hook) napi_remove_async_cleanup_hook(hook);
  delete data;
}
bool Engine::TryJoinAsync() noexcept {
  if (joining) return true;
  if (!joinWork) return false;
  try {
    joinOwner = shared_from_this();
  } catch (...) {
    return false;
  }
  napi_status status = napi_queue_async_work(env, joinWork);
  if (status != napi_ok) { joinOwner.reset(); return false; }
  joining = true;
  return true;
}
void Engine::FinishJoin(bool needJoin) noexcept {
  if (needJoin) {
    Join();
    snapshot.threadCount = 0;
    snapshot.stopped.store(true, std::memory_order_release);
  }
  if (!environmentClosing) {
    try {
      auto stopped = std::make_unique<Message>();
      stopped->type = "stopped"; stopped->code = StopReason();
      stopped->value = snapshot.Read();
      SendOwned(completionMessages, std::move(stopped));
    } catch (...) {}
  }
  RemoveCleanupHook();
  ReleaseSender(completionMessages, environmentClosing ? napi_tsfn_abort : napi_tsfn_release);
  if (joinWork) { napi_delete_async_work(env, joinWork); joinWork = nullptr; }
}
void Engine::CallNode(napi_env env, napi_value callback, void* context, void* data) {
  std::unique_ptr<Message> message(static_cast<Message*>(data));
  auto& owner = *static_cast<Owner*>(context);
  if (!env || !callback) return;  // TSFN abort still destroys every owned message.
  try {
    if (message->type == "join") {
      if (!owner->TryJoinAsync()) owner->FinishJoin(true);
      return;
    }
    Value input = Value::Obj();
    input.Set("type", Value::Str(message->type)); input.Set("id", Value::Num(message->id));
    input.Set("scope", Value::Num(message->scope)); input.Set("ok", Value::Bool(message->ok));
    input.Set("name", Value::Str(message->name)); input.Set("code", Value::Str(message->code));
    input.Set("value", std::move(message->value));
    napi_value value = ToNode(env, input), undefined, ignored;
    NCheck(napi_get_undefined(env, &undefined));
    NCheck(napi_call_function(env, undefined, callback, 1, &value, &ignored));
  } catch (...) {
    // An environment exception cannot leave the owner executing without a consumer.
    owner->Stop("SCRIPT_EXCEPTION");
    bool pending = false; napi_is_exception_pending(env, &pending);
    if (pending) { napi_value error; napi_get_and_clear_last_exception(env, &error); }
  }
}
struct Invocation {
  napi_env env;
  std::array<napi_value, 5> args{};
  size_t count = args.size();
  napi_value self;
  Engine* engine;
  Invocation(napi_env e, napi_callback_info info) : env(e) {
    NCheck(napi_get_cb_info(env, info, &count, args.data(), &self, nullptr));
    Owner* owner; NCheck(napi_unwrap(env, self, reinterpret_cast<void**>(&owner))); engine = owner->get();
  }
  Value Arg(size_t i) { Check(i < count); return FromNode(env, args[i]); }
  Value Args(size_t i) { Check(i < count); return ArgsFromNode(env, args[i]); }
};
template<typename F> napi_value Protect(napi_env env, F fn) {
  try { return fn(); }
  catch (const std::exception& error) {
    std::string code = ErrorCode(error);
    bool pending = false; napi_is_exception_pending(env, &pending);
    if (!pending) napi_throw_error(env, code.c_str(), code.c_str());
    return nullptr;
  } catch (...) { napi_throw_error(env, "SCRIPT_EXCEPTION", "SCRIPT_EXCEPTION"); return nullptr; }
}
static napi_value Undefined(napi_env env) { napi_value out; NCheck(napi_get_undefined(env, &out)); return out; }
static napi_value Invoke(napi_env env, napi_callback_info info) {
  return Protect(env, [&] {
    Invocation call(env, info); Command command;
    command.id = call.Arg(0).Integer(); Check(command.id > 0);
    command.name = call.Arg(1).Text(); command.value = call.Args(2);
    command.control = std::make_shared<Control>(); command.control->scope = call.Arg(3).Integer();
    auto timeout = call.Arg(4).Integer();
    if (timeout) command.control->deadline = Now() + static_cast<int64_t>(timeout);
    call.engine->Admit(std::move(command)); return Undefined(env);
  });
}
static napi_value Complete(napi_env env, napi_callback_info info) {
  return Protect(env, [&] {
    Invocation call(env, info); Command command; command.kind = Command::Complete;
    command.id = call.Arg(0).Integer(); Value ok = call.Arg(1); Check(ok.kind == Value::Boolean);
    command.ok = ok.boolean; command.value = call.Arg(2);
    call.engine->Admit(std::move(command)); return Undefined(env);
  });
}
// Synchronous host bridge completion writes the result directly under
// syncMutex and notifies syncCond to wake the blocked worker thread without
// going through the command queue.
static napi_value CompleteSync(napi_env env, napi_callback_info info) {
  return Protect(env, [&] {
    Invocation call(env, info);
    auto id = call.Arg(0).Integer();
    Value ok = call.Arg(1); Check(ok.kind == Value::Boolean);
    call.engine->CompleteSync(id, ok.boolean, call.Arg(2));
    return Undefined(env);
  });
}
static napi_value Stop(napi_env env, napi_callback_info info) {
  return Protect(env, [&] {
    Invocation call(env, info); call.engine->Stop(call.Arg(0).Text()); return Undefined(env);
  });
}
static napi_value Stats(napi_env env, napi_callback_info info) {
  return Protect(env, [&] { Invocation call(env, info); return ToNode(env, call.engine->snapshot.Read()); });
}
static napi_value Create(napi_env env, napi_callback_info info) {
  return Protect(env, [&] {
    size_t argc = 2; napi_value argv[2]; NCheck(napi_get_cb_info(env, info, &argc, argv, nullptr, nullptr));
    Check(argc == 2);
    napi_valuetype type; NCheck(napi_typeof(env, argv[1], &type)); Check(type == napi_function);
    auto owner = std::make_shared<Engine>(FromNode(env, argv[0])); owner->env = env;
    napi_value object; NCheck(napi_create_object(env, &object));
    napi_property_descriptor methods[] = {
      {"invoke", nullptr, Invoke, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"complete", nullptr, Complete, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"completeSync", nullptr, CompleteSync, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"stop", nullptr, Stop, nullptr, nullptr, nullptr, napi_default, nullptr},
      {"stats", nullptr, Stats, nullptr, nullptr, nullptr, napi_default, nullptr},
    };
    NCheck(napi_define_properties(env, object, sizeof(methods) / sizeof(methods[0]), methods));
    auto* handle = new Owner(owner);
    napi_status status = napi_wrap(env, object, handle, [](napi_env, void* data, void*) {
      std::unique_ptr<Owner> owner(static_cast<Owner*>(data)); (*owner)->Stop("STALE_SESSION");
    }, nullptr, nullptr);
    if (status != napi_ok) { delete handle; NCheck(status); }
    napi_value name; NCheck(napi_create_string_utf8(env, "script-host-native", NAPI_AUTO_LENGTH, &name));
    auto* tsfnOwner = new Owner(owner);
    status = napi_create_threadsafe_function(env, argv[1], nullptr, name, 0, 2, tsfnOwner,
      [](napi_env, void* data, void*) { delete static_cast<Owner*>(data); },
      tsfnOwner, Engine::CallNode, &owner->producerMessages);
    if (status != napi_ok) { delete tsfnOwner; NCheck(status); }
    owner->completionMessages = owner->producerMessages;
    try {
      owner->PrepareJoin();
      owner->cleanupHookData = new Owner(owner);
      status = napi_add_async_cleanup_hook(env, [](napi_async_cleanup_hook_handle, void* data) noexcept {
        try {
          auto ownerRef = *static_cast<Owner*>(data);
          ownerRef->environmentClosing = true;
          ownerRef->Stop("STALE_SESSION");
          if (!ownerRef->TryJoinAsync()) ownerRef->FinishJoin(true);
        } catch (...) {}
      }, owner->cleanupHookData, &owner->cleanupHook);
      if (status != napi_ok) {
        delete owner->cleanupHookData;
        owner->cleanupHookData = nullptr;
        NCheck(status);
      }
      owner->Start();
    } catch (...) {
      owner->RemoveCleanupHook();
      Engine::ReleaseSender(owner->producerMessages, napi_tsfn_abort);
      Engine::ReleaseSender(owner->completionMessages, napi_tsfn_release);
      if (owner->joinWork) { napi_delete_async_work(env, owner->joinWork); owner->joinWork = nullptr; }
      throw;
    }
    return object;
  });
}
static napi_value Initialize(napi_env env, napi_value exports) {
  return Protect(env, [&] {
    napi_value create, abi, napi;
    NCheck(napi_create_function(env, "create", NAPI_AUTO_LENGTH, Create, nullptr, &create));
    NCheck(napi_set_named_property(env, exports, "create", create));
    NCheck(napi_create_uint32(env, 1, &abi)); NCheck(napi_set_named_property(env, exports, "abi", abi));
    NCheck(napi_create_uint32(env, 8, &napi)); NCheck(napi_set_named_property(env, exports, "napi", napi));
#ifdef MEOW_IOS_FRAMEWORK
    napi_value identity = ToNode(env, Value::Str(MEOW_BINDING_IDENTITY));
    NCheck(napi_set_named_property(env, exports, "bindingIdentity", identity));
    napi_value sdk = ToNode(env, Value::Str(MEOW_TARGET_SDK));
    NCheck(napi_set_named_property(env, exports, "sdk", sdk));
    napi_value arch = ToNode(env, Value::Str(MEOW_TARGET_ARCH));
    NCheck(napi_set_named_property(env, exports, "arch", arch));
    napi_value minimumOS = ToNode(env, Value::Str(MEOW_MINIMUM_OS));
    NCheck(napi_set_named_property(env, exports, "minimumOS", minimumOS));
#endif
    return exports;
  });
}
}  // namespace meow
NAPI_MODULE(NODE_GYP_MODULE_NAME, meow::Initialize)
