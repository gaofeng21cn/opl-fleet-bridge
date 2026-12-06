export type HarnessMode = "readwrite" | "readonly";
export type HarnessKind = "codex" | "antigravity" | "dsh" | "claude" | "acp";
export type Fields = Record<string, unknown>;

export interface HarnessDescriptor {
  id: string;
  kind: HarnessKind;
  name: string;
  mode: HarnessMode;
  online: boolean;
  optional?: boolean;
  statusDetail?: string;
  capabilities: string[];
}

export interface TimelineItem extends Fields { id: string; type: string; status?: string }
export interface ConversationTurn extends Fields { id: string; status: string; items: TimelineItem[] }
export interface CanonicalThread extends Fields {
  id: string;
  name: string;
  preview: string;
  cwd: string;
  workspace: string;
  createdAt: number;
  updatedAt: number;
  archived: boolean;
  status: { type: string; activeFlags?: string[] };
  turns: ConversationTurn[];
  harnessId: string;
  harnessKind: HarnessKind;
  harnessName: string;
  readOnly: boolean;
}
export interface PendingRequest { id: string | number; method: string; params: Fields }
export interface OwnerEvent { method: string; params: Fields & { threadId?: string; harnessId?: string }; seq?: number }
export interface ThreadQuery { archived?: boolean; limit?: number; searchTerm?: string; workspace?: string; harnessId?: string; projectKey?: string }
export interface TurnInput {
  threadId?: string;
  forkFromThreadId?: string;
  cwd?: string;
  prompt?: string;
  model?: string;
  reasoningEffort?: string;
  inputs?: Fields[];
}
export interface TurnReceipt { threadId: string; turnId: string; accepted: true }
export interface HandoffSource { threadId: string; title: string; workspace: string; summary: string }

export interface HarnessAdapter {
  readonly descriptor: () => HarnessDescriptor;
  start(): Promise<void>;
  stop(): Promise<void>;
  listThreads(query?: ThreadQuery): Promise<{ data: CanonicalThread[] }>;
  readThread(threadId: string): Promise<CanonicalThread>;
  startTurn?(input: TurnInput): Promise<TurnReceipt>;
  steerTurn?(input: TurnInput & { threadId: string; expectedTurnId: string }): Promise<unknown>;
  interruptTurn?(threadId: string, turnId: string): Promise<unknown>;
  releaseThread?(threadId?: string): Promise<{ released: string[] }>;
  setActiveClientCount?(count: number): void;
  listPendingServerRequests?(): Promise<PendingRequest[]>;
  respondToServerRequest?(id: PendingRequest["id"], result: Fields): Promise<unknown>;
  readModels?(): Promise<unknown>;
  setApprovalMode?(mode: "auto" | "manual"): void;
  probeHealth?(): Promise<Fields>;
  renameThread?(threadId: string, name: string): Promise<unknown>;
  setArchived?(threadId: string, archived: boolean): Promise<unknown>;
  listWorkspace?(threadId: string, path?: string): Promise<unknown>;
  readWorkspaceFile?(threadId: string, path: string): Promise<unknown>;
  downloadWorkspaceFile?(threadId: string, path: string): Promise<import("./workspace.js").WorkspaceDownload>;
  readWorkspaceGit?(threadId: string): Promise<unknown>;
  handoffFromReadOnly?(source: HandoffSource, input?: TurnInput): Promise<{ threadId: string; turnId?: string }>;
  on(event: "event", listener: (value: OwnerEvent) => void): unknown;
}

export class LinkError extends Error {
  constructor(readonly code: string, message: string, readonly httpStatus = 400) { super(message); }
}
export const isRecord = (value: unknown): value is Fields => value !== null && typeof value === "object" && !Array.isArray(value);
export const fields = (value: unknown): Fields => isRecord(value) ? value : {};
export const string = (value: unknown): string => typeof value === "string" ? value : "";
export const array = (value: unknown): unknown[] => Array.isArray(value) ? value : [];
export function required(value: unknown, name: string, max = 200): string {
  if (typeof value !== "string" || !value.trim() || value.length > max || value.includes("\0")) {
    throw new LinkError("invalid_link_request", name + " is invalid");
  }
  return value;
}
export function threadNotFound() {
  return new LinkError("link_thread_not_found", "Conversation is unavailable", 404);
}
