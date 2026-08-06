export interface CreateSessionResult {
  session: number;
  error: number;
}

export interface SubmitRequestResult {
  request: number;
  error: number;
}

export declare function llmCreateSession(attributes: string): CreateSessionResult;
export declare function llmDestroySession(session: number): number;
export declare function llmSubmitRequest(
  session: number,
  request: string,
  callback: (response: string) => void
): SubmitRequestResult;
export declare function llmAbortRequest(session: number, request: number): number;
/**
 * 协同推理建链。
 * 底层负责监听端口、向对端建联，app 层不传建联信息，当前固定传 "{}"。
 * 调用即触发本端进入协同模式。
 */
export declare function llmEnableCollaboration(coInfo: string): number;
