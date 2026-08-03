// ============================================================================
//  llm_bridge.cpp — AKI 桥接层: 把 C++ LLM 引擎的 C 函数指针回调
//  包装为 ArkTS 可调用的 aki::SafetyCallback。
//
//  PRODUCTION TODO: 此文件所有 PRODUCTION_REPLACE 标记处需与真实引擎核对。
// ============================================================================

#include "llm.h"
#include <aki/jsbind.h>
#include <unordered_map>
#include <mutex>
#include <string>

// --- Callback 生命周期管理 ---

struct CallbackEntry {
    XXXXX_Session session;          // PRODUCTION_REPLACE
    XXXXX_Request request;          // PRODUCTION_REPLACE
    aki::SafetyCallback<void(std::string)> callback;
};

static std::unordered_map<XXXXX_Request, CallbackEntry*> g_callbackMap;   // PRODUCTION_REPLACE: key type
static std::mutex g_mutex;

// PRODUCTION_REPLACE: 确认真实引擎的回调签名与此一致
static void OnResponseTrampoline(void* context, const char* response) {
    if (context == nullptr || response == nullptr) return;
    auto* entry = static_cast<CallbackEntry*>(context);
    try {
        entry->callback(std::string(response));
        // 阻塞直到 ArkTS 回调执行完毕
    } catch (const std::runtime_error&) {
        // env 失效 (JS 线程已销毁)，静默丢弃
    }
}

static void CleanupCallback(XXXXX_Request req) {   // PRODUCTION_REPLACE
    std::lock_guard<std::mutex> lock(g_mutex);
    auto it = g_callbackMap.find(req);
    if (it != g_callbackMap.end()) { delete it->second; g_callbackMap.erase(it); }
}

static void CleanupSessionCallbacks(XXXXX_Session session) {   // PRODUCTION_REPLACE
    std::lock_guard<std::mutex> lock(g_mutex);
    for (auto it = g_callbackMap.begin(); it != g_callbackMap.end();) {
        if (it->second->session == session) { delete it->second; it = g_callbackMap.erase(it); }
        else { ++it; }
    }
}

// --- 暴露给 ArkTS 的桥接函数 ---

struct CreateSessionResult { uint32_t session; uint32_t error; };

CreateSessionResult llmCreateSession(std::string attributes) {
    auto r = XXXXX_CreateSession(attributes.c_str());   // PRODUCTION_REPLACE
    return {static_cast<uint32_t>(r.session), static_cast<uint32_t>(r.error)};
}

uint32_t llmDestroySession(uint32_t session) {
    CleanupSessionCallbacks(static_cast<XXXXX_Session>(session));   // PRODUCTION_REPLACE
    return static_cast<uint32_t>(XXXXX_DestroySession(static_cast<XXXXX_Session>(session)));   // PRODUCTION_REPLACE
}

struct SubmitRequestResult { uint32_t request; uint32_t error; };

SubmitRequestResult llmSubmitRequest(
    uint32_t session, std::string request,
    aki::SafetyCallback<void(std::string)> callback
) {
    auto* entry = new CallbackEntry{
        static_cast<XXXXX_Session>(session),   // PRODUCTION_REPLACE
        0,
        callback
    };
    auto r = XXXX_SubmitRequest(   // PRODUCTION_REPLACE
        static_cast<XXXXX_Session>(session),   // PRODUCTION_REPLACE
        request.c_str(),
        OnResponseTrampoline,
        entry
    );
    if (r.error == XXXXX_OK) {   // PRODUCTION_REPLACE
        entry->request = r.request;
        std::lock_guard<std::mutex> lock(g_mutex);
        g_callbackMap[r.request] = entry;
    } else {
        delete entry;
    }
    return {static_cast<uint32_t>(r.request), static_cast<uint32_t>(r.error)};
}

uint32_t llmAbortRequest(uint32_t session, uint32_t request) {
    auto ret = XXXXX_AbortRequest(   // PRODUCTION_REPLACE
        static_cast<XXXXX_Session>(session),   // PRODUCTION_REPLACE
        static_cast<XXXXX_Request>(request)    // PRODUCTION_REPLACE
    );
    CleanupCallback(static_cast<XXXXX_Request>(request));   // PRODUCTION_REPLACE
    return static_cast<uint32_t>(ret);
}

// --- 协同推理 ---

// PRODUCTION_REPLACE: CoInfo JSON 格式预留，当前固定传空 JSON "{}"。
// 底层 C++ 负责监听端口、向对端建联，app 层不传建联信息。
// 调用即触发本端进入协同模式。
uint32_t llmEnableCollaboration(std::string coInfo) {
    return static_cast<uint32_t>(XXXXX_EnableCollaboration(coInfo.c_str()));   // PRODUCTION_REPLACE
}

// --- AKI 绑定注册 ---

JSBIND_CLASS(CreateSessionResult) {
    JSBIND_PROPERTY(session);
    JSBIND_PROPERTY(error);
}

JSBIND_CLASS(SubmitRequestResult) {
    JSBIND_PROPERTY(request);
    JSBIND_PROPERTY(error);
}

JSBIND_GLOBAL() {
    JSBIND_FUNCTION(llmCreateSession);
    JSBIND_FUNCTION(llmDestroySession);
    JSBIND_FUNCTION(llmSubmitRequest);
    JSBIND_FUNCTION(llmAbortRequest);
    JSBIND_FUNCTION(llmEnableCollaboration);
}

JSBIND_ADDON(llm);  // 生成 libllm.so
