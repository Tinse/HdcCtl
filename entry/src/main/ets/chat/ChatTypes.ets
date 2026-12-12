import { AiMessage } from '../hdc/AiAgent';

export class ChatSession {
  id: string = '';
  title: string = '';
  draft: string = '';
  modelId: string = '';
  createdAt: number = Date.now();
  updatedAt: number = Date.now();
  pinnedAt: number = 0;
  archivedAt: number = 0;
  deletedAt: number = 0;
  state: string = 'idle';
  preview: string = '';
  parentId: string = '';
}

/** Contains only non-secret connection settings. Credentials live in AssetStoreKit. */
export class ChatModel {
  id: string = '';
  name: string = 'DeepSeek';
  baseUrl: string = 'https://api.deepseek.com';
  model: string = 'deepseek-chat';
  vision: boolean = false;
  tools: boolean = true;
  contextChars: number = 48000;
  maxSteps: number = 15;
}

export class ChatTurn {
  id: string = '';
  sessionId: string = '';
  model: ChatModel = new ChatModel();
  state: string = 'running';
  startedAt: number = Date.now();
  endedAt: number = 0;
  detail: string = '';
}

export class ChatExport {
  version: number = 1;
  session: ChatSession = new ChatSession();
  messages: AiMessage[] = [];
}

let serial: number = 0;
export function chatId(prefix: string): string {
  serial++;
  return prefix + '_' + Date.now().toString(36) + '_' + serial.toString(36) + '_' + Math.random().toString(36).slice(2, 8);
}

export function chatStateLabel(state: string): string {
  if (state === 'running') { return '正在处理'; }
  if (state === 'queued') { return '等待发送'; }
  if (state === 'cancelling') { return '正在停止'; }
  if (state === 'cancelled') { return '已停止'; }
  if (state === 'failed') { return '未完成'; }
  if (state === 'interrupted') { return '上次运行已中断'; }
  if (state === 'needs_attention') { return '已达本次限制，可继续'; }
  if (state === 'completed') { return '已回复'; }
  return '就绪';
}
