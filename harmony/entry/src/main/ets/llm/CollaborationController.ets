import { hilog } from '@kit.PerformanceAnalysisKit';
import { LlmNativeBinding, SessionBackedModel } from '@loop/agent-core';
import { CollaborationBroadcaster, CollabMessageListener } from './CollaborationBroadcaster';

const DOMAIN = 0x0000;
const TAG = 'CollabController';

/** 协同广播端口 */
const DEFAULT_BROADCAST_PORT = 7790;

/**
 * 协同推理编排控制器。
 *
 * 三时机：
 *  1. init() —— 进入会话页面：调底层 EnableCollaboration（底层进入协同模式）+ 启动 UDP 监听 + 广播 hello
 *  2. onInputFocused() —— 点击输入框获得焦点：prepareSession + 广播 session_start（flag 保证只触发一次）
 *  3. onSendFinished() / onClear() —— Send 结束 / Clear：closeSession + 复位 flag，下一轮点击再触发
 *
 * 边界：只发广播信号，不管建联。本端和对端的底层 C++ 已实现 TCP 建联。
 *      app 层只通过 UDP 把 hello / session_start 广播出去，触发对端 app 相应动作。
 *
 * 鲁棒性：全部 try-catch，失败只 hilog 警告，不阻塞聊天主流程。
 */
export class CollaborationController {
  private binding: LlmNativeBinding;
  private model: SessionBackedModel;
  private broadcaster: CollaborationBroadcaster;
  private broadcastPort: number;

  /** 启动一次，不复位 —— 控制 EnableCollaboration + hello 广播只发一次 */
  private collaborationEnabled = false;
  /** 每轮会话只触发一次 —— Send/Clear 后复位 */
  private sessionPrepared = false;

  constructor(binding: LlmNativeBinding, broadcastPort: number = DEFAULT_BROADCAST_PORT) {
    this.binding = binding;
    this.broadcastPort = broadcastPort;
    this.model = new SessionBackedModel(binding);
    this.broadcaster = new CollaborationBroadcaster(broadcastPort);
    this.broadcaster.setMessageListener(this.onRemoteMessage);
  }

  /** 获取协同模式下复用的长生命周期 model。 */
  getModel(): SessionBackedModel {
    return this.model;
  }

  /** 时机 1：进入会话页面。幂等。 */
  async init(): Promise<void> {
    if (this.collaborationEnabled) return;
    try {
      // 底层负责监听端口建联，app 层只触发协同模式 + 广播 hello
      this.binding.enableCollaboration('{}');
      await this.broadcaster.start();
      await this.broadcaster.broadcastHello();
      this.collaborationEnabled = true;
      hilog.info(DOMAIN, TAG, 'init ok (enableCollaboration + hello)');
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'init failed: %{public}s',
        error instanceof Error ? error.message : String(error));
    }
  }

  /** 时机 2：点击输入框获得焦点时触发。flag 保证只触发一次，Send/Clear 后复位。 */
  onInputFocused(): void {
    if (!this.collaborationEnabled || this.sessionPrepared) {
      return;
    }
    try {
      this.model.prepareSession();
      this.broadcaster.broadcastSessionStart().catch((_error: Error): void => {});
      this.sessionPrepared = true;
      hilog.info(DOMAIN, TAG, 'session prepared + session_start broadcast (focus)');
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'onInputFocused failed: %{public}s',
        error instanceof Error ? error.message : String(error));
    }
  }

  /** 时机 3a：Send 结束后复位会话，下一轮输入再触发。 */
  onSendFinished(): void {
    this.resetSession();
  }

  /** 时机 3b：Clear 复位会话。 */
  onClear(): void {
    this.resetSession();
  }

  /** 彻底销毁（Ability 销毁时调用）。 */
  async dispose(): Promise<void> {
    try {
      this.model.dispose();
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'dispose model failed: %{public}s',
        error instanceof Error ? error.message : String(error));
    }
    await this.broadcaster.stop();
    this.collaborationEnabled = false;
    this.sessionPrepared = false;
  }

  private resetSession(): void {
    try {
      this.model.closeSession();
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'resetSession failed: %{public}s',
        error instanceof Error ? error.message : String(error));
    }
    this.sessionPrepared = false;
  }

  /** 收到对端广播的回调。 */
  private onRemoteMessage: CollabMessageListener = (msg): void => {
    try {
      if (msg.type === 'hello') {
        // 对端进入协同模式：本端也触发协同，建联由底层完成
        this.binding.enableCollaboration('{}');
        hilog.info(DOMAIN, TAG, `remote hello -> enableCollaboration ip=${msg.remoteIp}`);
      } else if (msg.type === 'session_start') {
        // 对端已创建会话：本端同步创建
        this.model.prepareSession();
        this.sessionPrepared = true;
        hilog.info(DOMAIN, TAG, `remote session_start -> prepareSession ip=${msg.remoteIp}`);
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'onRemoteMessage failed: %{public}s',
        error instanceof Error ? error.message : String(error));
    }
  };
}
