import { A2uiComponentDef } from '@loop/agent-core';
import { common } from '@kit.AbilityKit';
import {
  AgentEvent,
  AgentEventKind,
  A2uiAgentRunner,
  clearStoredConversation,
  ConversationContext,
  ConversationRole,
  createA2uiModelInfo,
  createConfiguredLoopToolRegistry,
  createLoopModelInfo,
  createSkillSnapshot,
  loadConversation,
  parseJsonl,
  ReActAgentRunner,
  saveConversation,
  ScriptedA2uiModel,
  SessionBackedModel,
  LlmProvider,
  LoopModelInfo,
  SkillSnapshot,
  ToolRegistry,
  UiRenderHandler
} from '@loop/agent-core';
import { getLocalLlmBinding } from '../llm/LocalLlmBinding';
import { CollaborationController } from '../llm/CollaborationController';
import { A2uiFallbackView } from '../agenui/A2uiFallbackView';
import { hasRenderableRoot, parseComponentsFromJsonl } from '../agenui/A2uiFallbackParser';
import { componentsFromUiEvent } from '../agenui/LoopUiApplier';

const MAX_STEPS = 6;
const WELCOME_TRANSCRIPT = 'Loop is ready. Ask anything — I will show a UI card when helpful.\n';

@Entry
@Component
struct Index {
  @State transcript: string = WELCOME_TRANSCRIPT;
  @State message: string = '';
  @State sending: boolean = false;
  @State modelStatus: string = 'Checking model…';
  @State uiComponents: A2uiComponentDef[] = [];
  @State hasUiPanel: boolean = false;

  private scroller: Scroller = new Scroller();
  private conversation: ConversationContext = new ConversationContext();
  private skillSnapshot: SkillSnapshot | null = null;
  private lastUiTask: string = '';
  private toolRegistryPromise: Promise<ToolRegistry> | null = null;
  private toolRegistryIncludesSkills: boolean = false;
  private collabController: CollaborationController | null = null;

  private getAbilityContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  aboutToAppear(): void {
    const context = this.getAbilityContext();
    this.restoreConversation();
    this.toolRegistryPromise = createConfiguredLoopToolRegistry(context);
    createLoopModelInfo(context).then((info) => {
      this.updateModelStatus(info.mode, info.modelName);
    });
    // 协同推理：进入会话页面即触发 EnableCollaboration + 广播 hello。
    // libllm.so 不可用 / readUseLocalLlm 关闭时 controller 不启用，应用仍可用。
    getLocalLlmBinding().then((binding) => {
      if (binding === null) {
        return;
      }
      LlmProvider.readUseLocalLlm(context).then((useLocal) => {
        if (!useLocal) {
          return;
        }
        const controller = new CollaborationController(binding);
        this.collabController = controller;
        controller.init().catch((_error: Error): void => {});
      });
    });
  }

  aboutToDisappear(): void {
    const tools = this.toolRegistryPromise;
    this.toolRegistryPromise = null;
    this.toolRegistryIncludesSkills = false;
    tools?.then(async (registry: ToolRegistry): Promise<void> => registry.close()).catch((_error: Error): void => {});
    const controller = this.collabController;
    this.collabController = null;
    controller?.dispose().catch((_error: Error): void => {});
  }

  build() {
    Column() {
      Row() {
        Text(this.modelStatus)
          .fontSize(12)
          .fontColor($r('app.color.text_primary'))
          .opacity(0.7)
          .layoutWeight(1)

        Button('Clear')
          .fontSize(12)
          .height(28)
          .backgroundColor(Color.Transparent)
          .fontColor($r('app.color.send_button'))
          .enabled(!this.sending)
          .onClick(() => {
            this.clearConversation();
          })
      }
      .width('100%')
      .margin({ bottom: 8 })

      if (this.hasUiPanel) {
        Column() {
          Text('On-screen UI')
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .width('100%')
            .margin({ bottom: 6 })

          Scroll() {
            A2uiFallbackView({ components: this.uiComponents })
              .width('100%')
          }
          .width('100%')
          .height(220)
        }
        .width('100%')
        .padding(12)
        .margin({ bottom: 8 })
        .borderRadius(12)
        .backgroundColor(Color.White)
        .border({ width: 1, color: $r('app.color.input_stroke') })
      }

      Scroll(this.scroller) {
        Text(this.transcript)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .lineHeight(24)
          .width('100%')
          .textAlign(TextAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .align(Alignment.BottomStart)
      .padding({ left: 4, right: 4, top: 4, bottom: 12 })

      Row() {
        TextInput({ text: this.message, placeholder: 'Message Loop' })
          .layoutWeight(1)
          .height(52)
          .borderRadius(20)
          .backgroundColor(Color.White)
          .border({ width: 1, color: $r('app.color.input_stroke') })
          .padding({ left: 14, right: 14 })
          .enabled(!this.sending)
          .onChange((value: string) => {
            this.message = value;
          })
          .onFocus(() => {
            this.collabController?.onInputFocused();
          })
          .onSubmit(() => {
            this.runAgent();
          })

        Button(this.sending ? '...' : 'Send')
          .width(86)
          .height(52)
          .margin({ left: 8 })
          .backgroundColor($r('app.color.send_button'))
          .fontColor(Color.White)
          .enabled(!this.sending)
          .onClick(() => {
            this.runAgent();
          })
      }
      .width('100%')
      .padding({ top: 10 })
    }
    .width('100%')
    .height('100%')
    .padding(14)
    .backgroundColor($r('app.color.page_background'))
  }

  private async runAgent(): Promise<void> {
    const task = this.message.trim();
    if (task.length === 0 || this.sending) {
      return;
    }

    this.appendUserMessage(task);
    this.message = '';
    this.sending = true;

    let finalAnswer: string | null = null;

    // 协同模式：model 由 controller 长期持有，已提前 prepareSession，run 复用已建会话。
    // Send 结束后由 controller.onSendFinished() 复位会话，不在此 dispose。
    const collab = this.collabController;
    let modelInfo: LoopModelInfo | null = null;
    let skillSnapshot: SkillSnapshot | undefined = undefined;

try {
      const context = this.getAbilityContext();
      const localBinding = await getLocalLlmBinding();
      if (collab !== null) {
        // 协同分支：复用 controller 的 SessionBackedModel
        modelInfo = {
          model: collab.getModel(),
          mode: 'local',
          modelName: 'local-llm-collab'
        };
      } else {
        modelInfo = await createLoopModelInfo(context, undefined, localBinding ?? undefined);
        if (modelInfo.mode === 'llm') {
          skillSnapshot = this.skillSnapshot ?? await createSkillSnapshot(context);
          this.skillSnapshot = skillSnapshot;
          modelInfo = await createLoopModelInfo(context, skillSnapshot, localBinding ?? undefined);
        }
      }
      this.updateModelStatus(modelInfo!.mode, modelInfo!.modelName);

      const uiHandler = await this.buildUiHandler();
      const info = modelInfo!;
      if (info.mode === 'llm' && skillSnapshot !== undefined && !this.toolRegistryIncludesSkills) {
        const oldTools = this.toolRegistryPromise;
        oldTools?.then(async (registry: ToolRegistry): Promise<void> => registry.close()).catch((_error: Error): void => {});
        this.toolRegistryPromise = createConfiguredLoopToolRegistry(context, skillSnapshot);
        this.toolRegistryIncludesSkills = true;
      } else if (info.mode !== 'llm' && this.toolRegistryIncludesSkills) {
        const oldTools = this.toolRegistryPromise;
        oldTools?.then(async (registry: ToolRegistry): Promise<void> => registry.close()).catch((_error: Error): void => {});
        this.toolRegistryPromise = createConfiguredLoopToolRegistry(context);
        this.toolRegistryIncludesSkills = false;
      } else if (this.toolRegistryPromise === null) {
        this.toolRegistryPromise = createConfiguredLoopToolRegistry(context);
        this.toolRegistryIncludesSkills = false;
      }
      const tools = await this.toolRegistryPromise;
      const runner = new ReActAgentRunner(
        info.model,
        tools,
        MAX_STEPS,
        uiHandler,
        skillSnapshot,
        info.mode === 'llm'
      );

      await runner.run(task, (event: AgentEvent) => {
        if (event.kind === AgentEventKind.FINAL) {
          finalAnswer = event.text;
        }
        if (event.kind === AgentEventKind.ACTION && event.text.startsWith('ui(')) {
          this.lastUiTask = this.extractToolInput(event.text);
        }
        if (event.kind === AgentEventKind.ACTION && event.text.startsWith('write_sandbox_file(')) {
          this.skillSnapshot = null;
          this.toolRegistryIncludesSkills = false;
        }
        if (event.kind === AgentEventKind.UI) {
          const uiTask = this.lastUiTask.length > 0 ? this.lastUiTask : task;
          this.applyUiPayload(event.text, uiTask);
        }
        this.addEvent(event);
      }, this.conversation);
    } finally {
      if (collab !== null) {
        // 协同：复位会话，下一轮输入再 prepareSession + 广播
        collab.onSendFinished();
      } else if (modelInfo !== null && modelInfo.model instanceof SessionBackedModel) {
        (modelInfo.model as SessionBackedModel).dispose();
      }
      if (finalAnswer !== null) {
        this.conversation.addUser(task);
        this.conversation.addAssistant(finalAnswer);
        saveConversation(this.getAbilityContext(), this.conversation);
      }
      this.sending = false;
    }
  }

  private async buildUiHandler(): Promise<UiRenderHandler> {
    const a2uiInfo = await createA2uiModelInfo(this.getAbilityContext());
    const a2uiRunner = new A2uiAgentRunner(a2uiInfo.model);
    const scripted = new ScriptedA2uiModel();

    return async (description: string): Promise<string[]> => {
      const lines: string[] = [];
      const surfaceId = await a2uiRunner.run(
        description,
        (line: string) => {
          lines.push(line);
        },
        (_message: string) => {
          // errors surface as observation via empty lines + fallback below
        }
      );

      if (surfaceId !== null && hasRenderableRoot(parseComponentsFromJsonl(lines))) {
        return lines;
      }

      const fallbackRaw = await scripted.generate(description, surfaceId ?? 'loop_ui', undefined);
      return parseJsonl(fallbackRaw);
    };
  }

  private extractToolInput(actionText: string): string {
    const open = actionText.indexOf('(');
    const close = actionText.lastIndexOf(')');
    if (open >= 0 && close > open) {
      return actionText.substring(open + 1, close);
    }
    return actionText;
  }

  private applyUiPayload(jsonlPayload: string, fallbackTask: string): void {
    this.uiComponents = componentsFromUiEvent(jsonlPayload, fallbackTask);
    this.hasUiPanel = this.uiComponents.length > 0;
  }

  private updateModelStatus(mode: 'llm' | 'scripted' | 'local', modelName: string): void {
    if (mode === 'llm') {
      this.modelStatus = `LLM: ${modelName}`;
    } else if (mode === 'local') {
      this.modelStatus = `Local LLM: ${modelName}`;
    } else {
      this.modelStatus = 'Offline demo (no API key — add entry/.../rawfile/llm_config.json)';
    }
  }

  private restoreConversation(): void {
    this.conversation = loadConversation(this.getAbilityContext());
    this.transcript = this.buildTranscriptFromConversation(this.conversation);
  }

  private buildTranscriptFromConversation(conversation: ConversationContext): string {
    const turns = conversation.toChatMessages();
    if (turns.length === 0) {
      return WELCOME_TRANSCRIPT;
    }

    let transcript = WELCOME_TRANSCRIPT.trim();
    for (const turn of turns) {
      const speaker = turn.role === ConversationRole.USER ? 'You' : 'Loop';
      transcript += `\n\n${speaker}\n${turn.content}`;
    }
    return `${transcript}\n`;
  }

  private clearConversation(): void {
    this.conversation.clear();
    clearStoredConversation(this.getAbilityContext());
    this.transcript = WELCOME_TRANSCRIPT;
    this.uiComponents = [];
    this.hasUiPanel = false;
    this.lastUiTask = '';
    // 协同：复位会话，下一轮输入再 prepareSession + 广播
    this.collabController?.onClear();
  }

  private addEvent(event: AgentEvent): void {
    switch (event.kind) {
      case AgentEventKind.THOUGHT:
        this.appendLine('Loop', event.text);
        break;
      case AgentEventKind.SKILL:
        this.appendLine('Skill', event.text === 'none' ? 'none (continue with tools)' : event.text);
        break;
      case AgentEventKind.ACTION:
        this.appendLine('Tool', event.text);
        break;
      case AgentEventKind.OBSERVATION:
        this.appendLine('Observation', event.text);
        break;
      case AgentEventKind.UI:
        this.appendLine('UI', 'Updated on-screen panel above.');
        break;
      case AgentEventKind.FINAL:
        this.appendLine('Loop', event.text);
        break;
      case AgentEventKind.ERROR:
      default:
        this.appendLine('Error', event.text);
        break;
    }
  }

  private appendUserMessage(message: string): void {
    this.appendLine('You', message);
  }

  private appendLine(speaker: string, text: string): void {
    const prefix = this.transcript.trim().length === 0 ? '' : '\n\n';
    this.transcript += `${prefix}${speaker}\n${text}`;
    this.scroller.scrollEdge(Edge.Bottom);
  }
}
