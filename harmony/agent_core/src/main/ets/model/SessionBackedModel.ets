import { ConversationContext } from '../agent/ConversationContext';
import { LocalModel } from './LocalModel';
import { skillLogInfo, skillLogWarn } from '../skill/SkillLog';

/**
 * 本地 LLM 原生绑定接口。
 *
 * PRODUCTION TODO: 实际的 .so 绑定在 entry 侧实现:
 *   import libLlm from 'libllm.so';
 *   const binding: LlmNativeBinding = {
 *     createSession: (a) => libLlm.llmCreateSession(a),
 *     destroySession: (s) => libLlm.llmDestroySession(s),
 *     submitRequest: (s, r, cb) => libLlm.llmSubmitRequest(s, r, cb),
 *     abortRequest: (s, r) => libLlm.llmAbortRequest(s, r)
 *   };
 * HAR 库 (agent_core) 不直接 import .so, 由 entry 注入。
 */
export interface LlmNativeBinding {
  createSession(attributes: string): { session: number; error: number };
  destroySession(session: number): number;
  submitRequest(
    session: number,
    request: string,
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

export interface LlmMessage {
  role: string;
  content: string;
}

/**
 * PRODUCTION TODO: 回调 response 的 JSON 格式预留。
 * 当前假设为 {"content":"增量文本","finish_reason":null}。
 * 生产环境如字段名不同, 只改 parseResponseChunk 方法。
 */
export interface ResponseChunk {
  content: string;
  finish_reason: string | null;
}

export interface SessionBackedModelOptions {
  attributes?: string;
  stream?: boolean;
}

const COMPLETE_TIMEOUT_MS = 40000;
const MAX_ATTEMPTS = 2;

/**
 * 将本地 C++ LLM 推理服务适配为无状态的 LocalModel 接口。
 *
 * 核心策略 (prompt diff + messages 转换):
 * - ReAct 的 buildPrompt 每步全量重拼 flat prompt
 * - 适配层 diff 提取增量 (上一轮 response + 新 observation)
 * - 转换为结构化 messages: response -> assistant turn, observation -> user turn
 * - 同一 session 复用, 底层 KV-cache 命中前缀, 只 prefill 增量
 *
 * 生命周期:
 * - 单次 ReAct run 内复用 session (KV-cache 在此生效)
 * - run 结束后调 dispose() 销毁 session
 * - 跨用户消息: 由调用方重新 new SessionBackedModel
 */
export class SessionBackedModel implements LocalModel {
  private binding: LlmNativeBinding;
  private sessionId: number | null = null;
  private messages: LlmMessage[] = [];
  private lastPrompt: string = '';
  private lastResponse: string = '';
  private options: SessionBackedModelOptions;
  private tokenStreamListener: ((token: string) => void) | null = null;
  private disposed = false;

  constructor(binding: LlmNativeBinding, options?: SessionBackedModelOptions) {
    this.binding = binding;
    this.options = options ?? {};
  }

  setTokenStreamListener(listener: ((token: string) => void) | null): void {
    this.tokenStreamListener = listener;
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    if (this.sessionId !== null) {
      try {
        this.binding.destroySession(this.sessionId);
      } catch (error) {
        skillLogWarn('SessionBackedModel: dispose destroySession failed: ' + (error instanceof Error ? error.message : String(error)));
      }
      this.sessionId = null;
    }
  }

  /**
   * 提前创建底层会话（幂等：已存在则跳过）。
   * 协同推理流程：用户首次在输入框输入内容时调用，让底层与协同设备同步建好会话，
   * 这样点击 Send 时 SubmitRequest 可直接复用、无需等待建链。
   * 不修改 messages/lastPrompt/lastResponse —— 它们由 complete() 在首次提交时解析。
   */
  prepareSession(): void {
    if (this.disposed) return;
    if (this.sessionId !== null) return;
    try {
      const result = this.binding.createSession(this.options.attributes ?? '{}');
      if (result.error !== 0) {
        skillLogWarn('SessionBackedModel: prepareSession failed: error=' + result.error);
        return;
      }
      this.sessionId = result.session;
      skillLogInfo('SessionBackedModel: prepareSession ok session=' + this.sessionId);
    } catch (error) {
      skillLogWarn('SessionBackedModel: prepareSession exception: ' + (error instanceof Error ? error.message : String(error)));
    }
  }

  /**
   * 销毁底层会话并清空对话状态，但不置 disposed（可继续创建新会话）。
   * 协同推理流程：一次 Send 结束 / Clear 时调用，复位到“待建会话”状态，
   * 下一轮输入再 prepareSession + 广播触发对端同步。
   */
  closeSession(): void {
    if (this.disposed) return;
    if (this.sessionId !== null) {
      try {
        this.binding.destroySession(this.sessionId);
      } catch (error) {
        skillLogWarn('SessionBackedModel: closeSession destroySession failed: ' + (error instanceof Error ? error.message : String(error)));
      }
      this.sessionId = null;
    }
    this.messages = [];
    this.lastPrompt = '';
    this.lastResponse = '';
    skillLogInfo('SessionBackedModel: closeSession ok');
  }

  async complete(prompt: string, _conversation?: ConversationContext): Promise<string> {
    // conversation 故意忽略: ReAct 的 buildPrompt 已把历史拼进 prompt 文本。
    // 若底层 service 再记历史会造成双重历史、模型混乱。
    let lastError = '';
    for (let attempt = 0; attempt < MAX_ATTEMPTS; attempt++) {
      try {
        return await this.completeOnce(prompt);
      } catch (error) {
        lastError = error instanceof Error ? error.message : String(error);
        if (attempt + 1 >= MAX_ATTEMPTS || !this.isRetryableTransportError(lastError)) {
          throw new Error('LLM request failed: ' + lastError);
        }
        skillLogInfo('SessionBackedModel: retrying (attempt ' + (attempt + 2) + '/' + MAX_ATTEMPTS + ')');
      }
    }
    throw new Error('LLM request failed: ' + lastError);
  }

  private async completeOnce(prompt: string): Promise<string> {
    this.updateMessages(prompt);

    if (this.sessionId === null) {
      const result = this.binding.createSession(this.options.attributes ?? '{}');
      if (result.error !== 0) {
        throw new Error('CreateSession failed: error=' + result.error);
      }
      this.sessionId = result.session;
    }

    const requestJson = JSON.stringify({
      messages: this.messages,
      stream: this.options.stream ?? true
    });

    return new Promise<string>((resolve, reject) => {
      let buffer = '';
      let settled = false;
      let timer: number = -1;

      const finish = (action: () => void): void => {
        if (settled) return;
        settled = true;
        if (timer !== -1) clearTimeout(timer);
        action();
      };

      timer = setTimeout(() => {
        finish(() => reject(new Error('LLM request timed out.')));
      }, COMPLETE_TIMEOUT_MS);

      try {
        const submitResult = this.binding.submitRequest(
          this.sessionId!,
          requestJson,
          (response: string) => {
            const chunk = this.parseResponseChunk(response);
            if (chunk.content.length > 0) {
              buffer += chunk.content;
              this.tokenStreamListener?.(chunk.content);
            }
            if (chunk.finish_reason !== null && chunk.finish_reason !== undefined) {
              finish(() => {
                const text = buffer.trim();
                if (text.length === 0) {
                  reject(new Error('No message content returned.'));
                  return;
                }
                this.lastPrompt = prompt;
                this.lastResponse = text;
                resolve(text);
              });
            }
          }
        );

        if (submitResult.error !== 0) {
          finish(() => reject(new Error('SubmitRequest failed: error=' + submitResult.error)));
        }
      } catch (error) {
        finish(() => reject(error instanceof Error ? error : new Error(String(error))));
      }
    });
  }

  // --- Prompt -> Messages 转换 ---

  private updateMessages(prompt: string): void {
    if (this.messages.length === 0) {
      this.messages = this.parseInitialPrompt(prompt);
    } else {
      const diff = this.diffPrompt(prompt);
      if (diff !== null) {
        this.messages.push({ role: 'assistant', content: diff.assistantText });
        this.messages.push({ role: 'user', content: diff.userText });
      } else {
        skillLogWarn('SessionBackedModel: diff failed, rebuilding session');
        this.rebuildSession();
        this.messages = this.parseInitialPrompt(prompt);
      }
    }
  }

  private parseInitialPrompt(prompt: string): LlmMessage[] {
    const marker = '\nUser task:\n';
    const idx = prompt.indexOf(marker);
    if (idx < 0) {
      return [{ role: 'user', content: prompt }];
    }
    const systemContent = prompt.substring(0, idx + 1).trim();
    const userContent = prompt.substring(idx + marker.length).trim();
    return [
      { role: 'developer', content: systemContent },
      { role: 'user', content: userContent }
    ];
  }

  private diffPrompt(prompt: string): { assistantText: string; userText: string } | null {
    const strippedPrompt = this.stripDatetimeLine(prompt);
    const strippedLast = this.stripDatetimeLine(this.lastPrompt);

    if (!strippedPrompt.startsWith(strippedLast)) {
      return null;
    }

    const suffix = strippedPrompt.substring(strippedLast.length).trim();
    if (suffix.length === 0) {
      return null;
    }

    const lastResp = this.lastResponse.trim();
    if (!suffix.startsWith(lastResp)) {
      return null;
    }
    const userText = suffix.substring(lastResp.length).trim();
    return { assistantText: lastResp, userText: userText };
  }

  private stripDatetimeLine(text: string): string {
    const prefix = 'Current device local datetime: ';
    const startIdx = text.indexOf(prefix);
    if (startIdx < 0) return text;
    const lineEnd = text.indexOf('\n', startIdx);
    if (lineEnd < 0) return text;
    return text.substring(0, startIdx) + text.substring(lineEnd + 1);
  }

  private rebuildSession(): void {
    if (this.sessionId !== null) {
      try {
        this.binding.destroySession(this.sessionId);
      } catch (_error) {
        // ignore
      }
      this.sessionId = null;
    }
    this.messages = [];
    this.lastPrompt = '';
    this.lastResponse = '';
  }

  // --- 响应解析 (PRODUCTION TODO: 可配置) ---

  /**
   * PRODUCTION TODO: 回调 response 格式预留。
   * 当前假设为 JSON: {"content":"增量文本","finish_reason":null}
   * 生产环境如字段名不同, 修改此方法即可。
   */
  private parseResponseChunk(response: string): ResponseChunk {
    try {
      const json = JSON.parse(response) as ResponseChunk;
      return {
        content: json.content ?? '',
        finish_reason: json.finish_reason ?? null
      };
    } catch (_e) {
      // 非 JSON: 当作纯文本 content, 无 finish_reason
      return { content: response, finish_reason: null };
    }
  }

  private isRetryableTransportError(message: string): boolean {
    const lower = message.toLowerCase();
    if (lower.indexOf('http 4') >= 0 || lower.indexOf('http 5') >= 0) {
      return false;
    }
    return lower.indexOf('timeout') >= 0 ||
      lower.indexOf('connection') >= 0 ||
      lower.indexOf('network') >= 0;
  }
}
