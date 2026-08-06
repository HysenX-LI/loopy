# 协同推理接入设计文档

## 1. 背景与目标

本项目已在 HarmonyOS NEXT 上接入本地 C++ LLM 推理服务（见 [local-llm-adapter-design.md](./local-llm-adapter-design.md)）。现需在此基础上启用**协同推理**：当多台设备同处一个会话场景时，由一台设备发起、其它设备加入，共同加速一次推理。

**目标流程**：

1. **进入会话页面**（Ability 起前台）→ 调 `XXXXX_EnableCollaboration`，并同时发送广播给所有协同设备。对端 app 收到广播后，同样调底层进入协同模式。
2. **点击会话输入框**（获得焦点时）→ 调 `XXXXX_CreateSession` 创建会话，并同时发送广播给所有协同设备。对端 app 收到广播后，同样创建会话准备协同推理。flag 保证在 Send 或 Clear 前只触发一次，反复点击不会重复创建。
3. **点击发送按钮** → 调 `XXXX_SubmitRequest` 开始协同推理，得到推理结果。

**关键边界**：app / ArkTS 层**只发广播信号，不管建联**。本端和对端的底层 C++ 已实现 TCP 建联（监听端口、向对端连接）。app 层只通过 UDP 把 `hello` / `session_start` 这类信号广播出去，通知对端 app 触发相应动作；TCP 层面的建联完全由底层 `EnableCollaboration` 内部完成，不向 app 暴露端口 / IP。

**鲁棒性**：第 2 步在点击发送或 Clear 之前只触发一次，通过本地 flag 标记实现，下一轮输入再触发。

## 2. 整体架构

四层结构，数据流自上而下：

```
Index.ets (会话页 UI, 改动)
  |  aboutToAppear / TextInput.onFocus / runAgent / clearConversation / aboutToDisappear
  |  调用 controller 的三时机方法
  v
CollaborationController (ArkTS 编排层, 新增)
  |  持有 SessionBackedModel + Broadcaster
  |  管理两个 flag: collaborationEnabled / sessionPrepared
  |  时机 1: init() -> enableCollaboration + start + broadcastHello
  |  时机 2: onInputFocused -> prepareSession + broadcastSessionStart
  |  时机 3: onSendFinished/onClear -> closeSession + 复位 flag
  v
CollaborationBroadcaster (UDP 广播, 新增)        SessionBackedModel (HAR, 改动)
  |  bind 7790 + on('message')                      |  prepareSession / closeSession (新增 public)
  |  sendTo 255.255.255.255                          |  enableCollaboration 透传
  v                                                  v
LlmNativeBinding (entry 侧实现, 改动)
  |  enableCollaboration 映射
  v
llm_bridge.cpp (C++ AKI 桥接, 改动)
  |  llmEnableCollaboration 包装 XXXXX_EnableCollaboration
  |  JSBIND_FUNCTION 注册
  v
原始 C 接口 (llm.h, 已有)
  |  XXXXX_EnableCollaboration 内部负责监听端口 + 向对端 TCP 建联
LLM Engine (C++, 已有)
```

## 3. 广播协议 (UDP)

### 3.1 端口与地址

- **广播端口**：7790（`CollaborationController` 默认值，可构造时传入覆盖）
- **广播地址**：`255.255.255.255`（发往本网段所有设备）
- **本端 bind**：`0.0.0.0:7790`，`setBroadcast(true)` 后才能向广播地址 `sendTo`

### 3.2 消息体

广播体只带 `type`，**不带任何建联信息**（tcpPort / peerIp 都由底层协商）：

| type | 含义 | 发送时机 |
|------|------|----------|
| `hello` | 本端进入协同模式 | 时机 1：进入会话页面 |
| `session_start` | 本端已创建会话 | 时机 2：点击输入框获得焦点 |

示例：

```json
{"type":"hello"}
{"type":"session_start"}
```

### 3.3 接收方行为

UDP `on('message')` 收到对端广播 → 解析 `type` → 触发本端对应动作：

- 收到 `hello` → 本端也调 `enableCollaboration('{}')`（建联由底层完成）
- 收到 `session_start` → 本端调 `model.prepareSession()`，并置 `sessionPrepared`

对端 IP（`remoteInfo.address`）只用于日志，不参与建联逻辑。

## 4. C++ 桥接层 (llm_bridge.cpp)

### 4.1 新增函数

在现有 `llmAbortRequest` 之后新增：

```cpp
// --- 协同推理 ---

// PRODUCTION_REPLACE: CoInfo 格式预留，当前固定传空 JSON "{}"。
// 底层 C++ 负责监听端口、向对端建联，app 层不传建联信息。
// 调用即触发本端进入协同模式。
uint32_t llmEnableCollaboration(std::string coInfo) {
    return static_cast<uint32_t>(XXXXX_EnableCollaboration(coInfo.c_str()));
}
```

### 4.2 AKI 注册

`JSBIND_GLOBAL` 块追加：

```cpp
JSBIND_GLOBAL() {
    JSBIND_FUNCTION(llmCreateSession);
    JSBIND_FUNCTION(llmDestroySession);
    JSBIND_FUNCTION(llmSubmitRequest);
    JSBIND_FUNCTION(llmAbortRequest);
    JSBIND_FUNCTION(llmEnableCollaboration);   // 新增
}
```

### 4.3 ArkTS 类型声明

`entry/src/main/cpp/types/libllm/index.d.ts` 追加：

```typescript
/**
 * 协同推理建链。
 * 底层负责监听端口、向对端建联，app 层不传建联信息，当前固定传 "{}"。
 * 调用即触发本端进入协同模式。
 */
export declare function llmEnableCollaboration(coInfo: string): number;
```

## 5. HAR 接口层 (agent_core)

### 5.1 LlmNativeBinding 接口

`SessionBackedModel.ets` 的 `LlmNativeBinding` 接口新增方法：

```typescript
export interface LlmNativeBinding {
  createSession(attributes: string): { session: number; error: number };
  destroySession(session: number): number;
  submitRequest(
    session: number, request: string,
    callback: (response: string) => void
  ): { request: number; error: number };
  abortRequest(session: number, request: number): number;
  /**
   * 协同推理建链。
   * 底层负责监听端口、向对端建联，app 层不传建联信息，当前固定传 "{}"。
   * 调用即触发本端进入协同模式。
   */
  enableCollaboration(coInfo: string): number;
}
```

### 5.2 SessionBackedModel 生命周期扩展

原有 `SessionBackedModel` 的 session 生命周期是「懒创建 + run 结束 dispose」。协同流程需要**提前创建会话**（输入框输入时）并**跨 run 复用**，因此新增两个 public 方法：

```typescript
/**
 * 提前创建底层会话（幂等：已存在则跳过）。
 * 协同推理：用户首次在输入框输入内容时调用，让底层与协同设备同步建好会话，
 * 这样点击 Send 时 SubmitRequest 可直接复用、无需等待建链。
 * 不修改 messages/lastPrompt/lastResponse —— 它们由 complete() 在首次提交时解析。
 */
prepareSession(): void {
  if (this.disposed) return;
  if (this.sessionId !== null) return;   // 幂等
  const result = this.binding.createSession(this.options.attributes ?? '{}');
  if (result.error !== 0) { /* warn */ return; }
  this.sessionId = result.session;
}

/**
 * 销毁底层会话并清空对话状态，但不置 disposed（可继续创建新会话）。
 * 协同推理：一次 Send 结束 / Clear 时调用，复位到“待建会话”状态，
 * 下一轮输入再 prepareSession + 广播触发对端同步。
 */
closeSession(): void {
  if (this.disposed) return;
  if (this.sessionId !== null) {
    this.binding.destroySession(this.sessionId);
    this.sessionId = null;
  }
  this.messages = [];
  this.lastPrompt = '';
  this.lastResponse = '';
}
```

原有的 `dispose()`（彻底销毁，置 `disposed`，Ability 销毁时调用）保持不变。

### 5.3 模型工厂

`LoopModelFactory.createLoopModelInfo` 不需改动 —— 它已支持 `localLlmBinding` 注入并返回 `mode: 'local'` 的 `SessionBackedModel`。协同模式下 `Index` 不再走工厂，而是直接复用 `CollaborationController.getModel()` 返回的长生命周期 model。

## 6. entry 侧实现

### 6.1 LocalLlmBinding.ets

`LlmNativeBinding` 实现追加 `enableCollaboration` 映射：

```typescript
enableCollaboration: (coInfo: string): number => {
  return libLlm.llmEnableCollaboration(coInfo);
}
```

### 6.2 CollaborationBroadcaster.ets (新增)

UDP 广播模块，职责单一：**bind + 监听 + 向广播地址 sendTo**。

```typescript
export class CollaborationBroadcaster {
  constructor(broadcastPort: number);               // 默认 7790
  setMessageListener(listener: (msg: CollabRemoteMessage) => void): void;
  async start(): Promise<void>;                      // bind 0.0.0.0 + setBroadcast(true) + on('message')
  async broadcastHello(): Promise<void>;            // sendTo {"type":"hello"}
  async broadcastSessionStart(): Promise<void>;      // sendTo {"type":"session_start"}
  async stop(): Promise<void>;                       // off('message') + close
}
```

编码复用仓库既有风格，不引入新 API：

- 发送：`utf8Bytes(text).buffer.slice(...)` 得 `ArrayBuffer`（与 `QqMailImapClient` 的 `payload.buffer.slice(...)` 一致）
- 接收：`util.TextDecoder.create('utf-8').decodeToString(new Uint8Array(buffer))`（与 `LlmProvider` / `QqMailImapClient` 一致）

所有调用 try-catch，失败只 `hilog` 警告，不抛出。

### 6.3 CollaborationController.ets (新增)

编排三时机 + flag 管理，是协同流程的核心。

```typescript
export class CollaborationController {
  constructor(binding: LlmNativeBinding, broadcastPort: number = 7790);
  getModel(): SessionBackedModel;          // 长生命周期 model，供 runAgent 复用

  async init(): Promise<void>;             // 时机 1
  onInputFocused(): void;                       // 时机 2
  onSendFinished(): void;                  // 时机 3a
  onClear(): void;                         // 时机 3b
  async dispose(): Promise<void>;          // 彻底销毁（Ability 销毁）
}
```

**两个 flag**：

| flag | 复位时机 | 作用 |
|------|----------|------|
| `collaborationEnabled` | 不复位（Ability 销毁才清） | 控制 `EnableCollaboration` + `hello` 广播只发一次 |
| `sessionPrepared` | Send / Clear 后复位 | 控制每轮只 `prepareSession` + `session_start` 广播一次 |

**三时机实现**：

```typescript
// 时机 1：进入会话页面（aboutToAppear 调）
async init(): Promise<void> {
  if (this.collaborationEnabled) return;          // 幂等
  this.binding.enableCollaboration('{}');          // 底层负责建联
  await this.broadcaster.start();
  await this.broadcaster.broadcastHello();
  this.collaborationEnabled = true;
}

// 时机 2：点击输入框获得焦点时（onFocus 调）
onInputFocused(): void {
  if (!this.collaborationEnabled || this.sessionPrepared) return;
  this.model.prepareSession();
  this.broadcaster.broadcastSessionStart().catch(...);
  this.sessionPrepared = true;
}

// 时机 3a/3b：Send 结束 / Clear
onSendFinished(): void { this.resetSession(); }
onClear(): void { this.resetSession(); }
private resetSession(): void {
  this.model.closeSession();
  this.sessionPrepared = false;
}
```

**接收方回调**（对端广播到达时）：

```typescript
private onRemoteMessage = (msg) => {
  if (msg.type === 'hello') {
    this.binding.enableCollaboration('{}');        // 对端进入协同，本端也进入
  } else if (msg.type === 'session_start') {
    this.model.prepareSession();                   // 对端已建会话，本端同步
    this.sessionPrepared = true;
  }
};
```

## 7. Index.ets 集成

### 7.1 字段与生命周期

```typescript
private collabController: CollaborationController | null = null;

aboutToAppear(): void {
  // ... 原有 toolRegistry / modelInfo 初始化 ...
  // 协同：libllm.so 可用 && useLocalLlm 时才启用，否则不阻塞
  getLocalLlmBinding().then((binding) => {
    if (binding === null) return;
    LlmProvider.readUseLocalLlm(context).then((useLocal) => {
      if (!useLocal) return;
      const controller = new CollaborationController(binding);
      this.collabController = controller;
      controller.init().catch(...);               // 时机 1
    });
  });
}

aboutToDisappear(): void {
  // ... 原有 toolRegistry 关闭 ...
  this.collabController?.dispose().catch(...);
  this.collabController = null;
}
```

### 7.2 时机 2：TextInput.onFocus

```typescript
.onChange((value: string) => {
  this.message = value;
})
.onFocus(() => {
  this.collabController?.onInputFocused();
})
```

### 7.3 时机 3：runAgent

```typescript
const collab = this.collabController;
let modelInfo: LoopModelInfo | null = null;

try {
  if (collab !== null) {
    // 协同分支：复用 controller 的长生命周期 model（已 prepareSession）
    modelInfo = { model: collab.getModel(), mode: 'local', modelName: 'local-llm-collab' };
  } else {
    // 非协同：走工厂（网络 LLM / 脚本降级）
    modelInfo = await createLoopModelInfo(context, undefined, localBinding ?? undefined);
    // ... skillSnapshot 分支 ...
  }
  // ... runner.run(task, listener, conversation) ...
} finally {
  if (collab !== null) {
    collab.onSendFinished();            // 协同：复位会话，不 dispose
  } else if (modelInfo !== null && modelInfo.model instanceof SessionBackedModel) {
    (modelInfo.model as SessionBackedModel).dispose();   // 非协同：原逻辑
  }
  // ... 保存 finalAnswer ...
}
```

`clearConversation` 末尾追加 `this.collabController?.onClear();`。

`updateModelStatus` 签名补 `'local'` 分支，显示 `Local LLM: local-llm-collab`。

## 8. 数据流 (端到端)

### 8.1 发起方

1. **进入页面**：`aboutToAppear` → `controller.init()` → `enableCollaboration('{}')`（底层监听端口）+ `broadcaster.start()` + `broadcastHello()`
2. **点击输入框**：`onFocus` → `controller.onInputFocused()` → `model.prepareSession()` + `broadcastSessionStart()`
3. **点击 Send**：`runAgent` → 用 `controller.getModel()` 作 model → `ReActAgentRunner.run` → `model.complete` → `SubmitRequest`（协同推理） → 得结果 → `finally` `controller.onSendFinished()` 复位

### 8.2 协同方（对端）

1. 收到 `hello` → `onRemoteMessage` → `enableCollaboration('{}')`（底层向发起方建链）
2. 收到 `session_start` → `onRemoteMessage` → `model.prepareSession()` + 置 `sessionPrepared`
3. 后续由底层 LLM 引擎在协同会话上分担推理

## 9. 错误处理与降级

| 场景 | 处理 |
|------|------|
| `libllm.so` 未编译 / Preview | `getLocalLlmBinding()` 返回 null → controller 不创建 → 工厂回退网络 / 脚本，应用仍可用 |
| `useLocalLlm` 关闭 | controller 不创建，走非协同分支 |
| `enableCollaboration` 失败 | 返回非 0 错误码，hilog 警告，不阻断聊天（model 仍可单独推理） |
| UDP bind / sendTo 失败 | try-catch，hilog 警告，广播丢失不影响本端推理 |
| `prepareSession` 失败 | warn，`sessionId` 保持 null，`complete` 内部会再尝试创建 |
| flag 卡死 | flag 在 `finally` / `catch` / `resetSession` 里都复位 |
| 对端未启动 | 本端广播无人接收，本端仍能独立推理（协同降级为单机） |

**核心原则**：协同是加速手段，不是必需前提。任何协同环节失败，本端推理都能独立完成，应用不阻塞。

## 10. 文件清单

### 新增文件

| 文件 | 说明 |
|------|------|
| `entry/src/main/ets/llm/CollaborationBroadcaster.ets` | UDP 广播模块 |
| `entry/src/main/ets/llm/CollaborationController.ets` | 协同编排控制器（三时机 + flag） |
| `docs/collaboration-design.md` | 本设计文档 |

### 修改文件

| 文件 | 改动 |
|------|------|
| `entry/src/main/cpp/llm_bridge.cpp` | 新增 `llmEnableCollaboration` + JSBIND 注册 |
| `entry/src/main/cpp/llm.h` | `EnableCollaboration` 注释更新（底层负责建联） |
| `entry/src/main/cpp/types/libllm/index.d.ts` | 新增 `llmEnableCollaboration` 声明 |
| `agent_core/src/main/ets/model/SessionBackedModel.ets` | `LlmNativeBinding` 加 `enableCollaboration`；新增 `prepareSession` / `closeSession` public |
| `entry/src/main/ets/llm/LocalLlmBinding.ets` | binding 实现加 `enableCollaboration` 映射 |
| `entry/src/main/ets/pages/Index.ets` | 三时机集成；`updateModelStatus` 补 `'local'` |
| `entry/src/main/resources/rawfile/llm_config.json` | `useLocalLlm: true`（默认本地） |
| `entry/src/main/resources/rawfile/llm_config.example.json` | 同步 `useLocalLlm: true` |

### 不改动文件

| 文件 | 原因 |
|------|------|
| `ReActAgentRunner.ets` | 只依赖 `LocalModel.complete`，协同对其透明 |
| `OpenAiCompatibleModel.ets` / `ScriptedLocalModel.ets` | 非协同降级路径保留 |
| `LoopModelFactory.ets` | 已支持 localLlmBinding 注入，无需改 |
| `llm_bridge.cpp` 现有 Create/Submit/Abort | 仅追加 EnableCollaboration |

## 11. 实现顺序

1. **C++ 桥接**：`llm_bridge.cpp` 加 `llmEnableCollaboration` + 类型声明 + JSBIND
2. **HAR 接口**：`LlmNativeBinding` 加 `enableCollaboration`；`SessionBackedModel` 加 `prepareSession` / `closeSession`
3. **entry 绑定**：`LocalLlmBinding` 加 `enableCollaboration` 映射
4. **UDP 广播**：实现 `CollaborationBroadcaster`
5. **编排控制器**：实现 `CollaborationController`（三时机 + flag + 接收回调）
6. **页面集成**：`Index.ets` 三时机接入
7. **配置**：`llm_config.json` 默认 `useLocalLlm: true`

## 12. 测试计划

| 测试项 | 方法 |
|--------|------|
| 时机 1 只触发一次 | 连续调用 `init()` 两次，断言 `enableCollaboration` 与 `broadcastHello` 各只执行一次 |
| 时机 2 只触发一次 | 反复点击输入框（多次 onFocus），断言 `prepareSession` + `broadcastSessionStart` 只在首次点击时触发 |
| Send 后 flag 复位 | 一次 run 结束后再点击输入框，断言能再次触发时机 2 |
| Clear 后 flag 复位 | `clearConversation` 后再点击输入框，断言能再次触发时机 2 |
| UDP 广播收发 | 两台设备 / 模拟器，发起方广播 hello，协同方断言收到并触发 `enableCollaboration` |
| 协同 session 复用 | 同一 run 多步，断言 `SubmitRequest` 复用同一 `sessionId`（KV-cache 命中） |
| libllm.so 不可用降级 | 删掉 .so，断言 controller 不创建，应用走工厂降级仍可用 |
| 对端未启动 | 单机广播无人接收，断言本端独立推理成功 |
| Ability 销毁清理 | `aboutToDisappear` 后断言 broadcaster.stop + model.dispose 已调用 |

## 13. 假设与待定项

### 假设

- 底层 `XXXXX_EnableCollaboration` 内部已完成 TCP 监听 / 建联逻辑，app 层只需触发
- 协同设备处于同一局域网，UDP 广播可达
- `XXXXX_CreateSession` 创建的会话可被协同设备共享（底层在 `EnableCollaboration` 建链后同步会话状态）
- `CoInfo` 当前传 `"{}"` 即可，底层不需要额外参数

### 待定

- UDP 广播端口 `7790` 是否需可配置（当前是 Controller 构造参数，默认 7790）
- `enableCollaboration` 返回的错误码是否需要阻断协同流程（当前只 warn）
- 协同方收到 `session_start` 后是否需要回执确认（当前单向触发）
- 多于两台设备时的协同拓扑（当前广播一对多，但会话协同语义未定义多端）
