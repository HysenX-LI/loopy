import socket from '@ohos.net.socket';
import util from '@ohos.util';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { utf8Bytes } from '@loop/agent-core';

const DOMAIN = 0x0000;
const TAG = 'CollabBroadcaster';

/** 广播地址：发往本网段所有设备 */
const BROADCAST_ADDRESS = '255.255.255.255';

/** 协同广播消息体 — 只带 type，建联由底层 C++ 自行协商 */
interface CollabBroadcastMessage {
  type: 'hello' | 'session_start';
}

/** 收到对端广播时的回调参数 */
export interface CollabRemoteMessage {
  type: 'hello' | 'session_start';
  /** 对端 IP（仅用于日志，不参与建联） */
  remoteIp: string;
}

export type CollabMessageListener = (msg: CollabRemoteMessage) => void;

/**
 * UDP 广播模块：负责设备发现与协同触发信号。
 *
 * 边界：**只发广播信号，不管建联**。
 * 本端和对端的底层 C++ 已实现 TCP 建联（监听端口、向对端连接）。
 * app 层只通过 UDP 把 “hello / session_start” 这类信号广播出去，
 * 通知对端 app 触发相应动作（EnableCollaboration / prepareSession）。
 *
 * 鲁棒性：所有调用 try-catch，失败只 hilog 警告，不抛出。
 */
export class CollaborationBroadcaster {
  private udp: socket.UDPSocket | null = null;
  private broadcastPort: number;
  private started = false;
  private listener: CollabMessageListener | null = null;

  constructor(broadcastPort: number) {
    this.broadcastPort = broadcastPort;
  }

  setMessageListener(listener: CollabMessageListener): void {
    this.listener = listener;
  }

  /** 启动：bind + 监听。幂等。 */
  async start(): Promise<void> {
    if (this.started) return;
    try {
      const udp = socket.makeUDPSocket();
      this.udp = udp;
      await udp.bind({ address: '0.0.0.0', port: this.broadcastPort });
      await udp.setBroadcast(true);
      udp.on('message', (info: socket.SocketMessageInfo) => {
        this.handleMessage(info);
      });
      this.started = true;
      hilog.info(DOMAIN, TAG, `started on udp/${this.broadcastPort}`);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'start failed: %{public}s',
        error instanceof Error ? error.message : String(error));
      this.udp = null;
      this.started = false;
    }
  }

  /** 广播 hello：本机进入协同模式，对端收到后触发本端 EnableCollaboration。 */
  async broadcastHello(): Promise<void> {
    await this.broadcast({ type: 'hello' });
  }

  /** 广播 session_start：本机已创建会话，对端收到后同步创建。 */
  async broadcastSessionStart(): Promise<void> {
    await this.broadcast({ type: 'session_start' });
  }

  private async broadcast(message: CollabBroadcastMessage): Promise<void> {
    if (!this.started || this.udp === null) {
      hilog.warn(DOMAIN, TAG, `broadcast skipped (not started): type=${message.type}`);
      return;
    }
    try {
      const text = JSON.stringify(message);
      const bytes = utf8Bytes(text);
      const data = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength) as ArrayBuffer;
      await this.udp.sendTo({
        address: BROADCAST_ADDRESS,
        port: this.broadcastPort,
        data: data
      });
      hilog.info(DOMAIN, TAG, `broadcast sent: ${text}`);
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'broadcast failed: %{public}s',
        error instanceof Error ? error.message : String(error));
    }
  }

  private handleMessage(info: socket.SocketMessageInfo): void {
    try {
      const text = this.decode(info.message);
      const json = JSON.parse(text) as CollabBroadcastMessage;
      if (json.type !== 'hello' && json.type !== 'session_start') {
        return;
      }
      const remoteIp = info.remoteInfo.address;
      hilog.info(DOMAIN, TAG, `recv from ${remoteIp}: ${text}`);
      if (this.listener !== null) {
        this.listener({
          type: json.type,
          remoteIp: remoteIp
        });
      }
    } catch (error) {
      hilog.warn(DOMAIN, TAG, 'handleMessage failed: %{public}s',
        error instanceof Error ? error.message : String(error));
    }
  }

  /** 停止并释放 socket。 */
  async stop(): Promise<void> {
    if (this.udp !== null) {
      try {
        this.udp.off('message');
        await this.udp.close();
      } catch (error) {
        hilog.warn(DOMAIN, TAG, 'stop failed: %{public}s',
          error instanceof Error ? error.message : String(error));
      }
      this.udp = null;
    }
    this.started = false;
  }

  private decode(buffer: ArrayBuffer): string {
    const decoder = util.TextDecoder.create('utf-8');
    return decoder.decodeToString(new Uint8Array(buffer));
  }
}
