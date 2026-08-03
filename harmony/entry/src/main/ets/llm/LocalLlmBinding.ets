import type { LlmNativeBinding } from '@loop/agent-core';

/**
 * 本地 LLM 原生绑定 wrapper。
 *
 * PRODUCTION TODO: 当 libllm.so 编译好后, 此文件自动加载它。
 * 若 .so 不存在 (开发环境/Preview), 返回 null, 工厂自动回退到网络 LLM 或脚本模式。
 *
 * 生产环境替换 llm.h 后, 如果函数名变化, 修改此文件中的映射即可。
 */
let cachedBinding: LlmNativeBinding | null = null;
let probeAttempted = false;

export async function getLocalLlmBinding(): Promise<LlmNativeBinding | null> {
  if (probeAttempted) return cachedBinding;
  probeAttempted = true;

  try {
    const libLlm = await import('libllm.so');
    cachedBinding = {
      createSession: (attributes: string): { session: number; error: number } => {
        return libLlm.llmCreateSession(attributes);
      },
      destroySession: (session: number): number => {
        return libLlm.llmDestroySession(session);
      },
      submitRequest: (
        session: number,
        request: string,
        callback: (response: string) => void
      ): { request: number; error: number } => {
        return libLlm.llmSubmitRequest(session, request, callback);
      },
      abortRequest: (session: number, request: number): number => {
        return libLlm.llmAbortRequest(session, request);
      },
      enableCollaboration: (coInfo: string): number => {
        return libLlm.llmEnableCollaboration(coInfo);
      }
    };
    return cachedBinding;
  } catch (_error) {
    // libllm.so 不可用 (未编译/Preview 环境), 返回 null
    return null;
  }
}
